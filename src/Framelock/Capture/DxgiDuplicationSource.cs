using System.Runtime.InteropServices;
using Framelock.Core;
using Framelock.Graphics;
using SharpGen.Runtime;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace Framelock.Capture;

/// <summary>
/// DXGI Desktop Duplication fallback for monitor and region capture. Runs completely independent of
/// Windows.Graphics.Capture's per-process WinRT session state, so it recovers live pixels even when
/// WGC wedges on solid black frames after a DWM crash or GPU driver reset.
/// </summary>
public sealed class DxgiDuplicationSource : IScreenSource
{
    private const uint ShapeMonochrome = 1;
    private const uint ShapeColor = 2;
    private const uint ShapeMaskedColor = 4;

    private readonly D3DContext _d3d;
    private readonly IDXGIOutput1 _output1;
    private readonly IDXGIOutput5? _output5;
    private IDXGIOutputDuplication? _dup;
    private long _nextReacquireTick;
    private bool _loggedDefer;

    private ID3D11Texture2D? _tex;
    private ID3D11ShaderResourceView? _srv;
    private Format _texFormat;
    private Native.RECT _lastBox;

    // Hardware cursor state (DXGI delivers the hardware pointer separately from the desktop surface).
    private byte[] _shapeRaw = Array.Empty<byte>();
    private ID3D11Texture2D? _cursorTex;
    private ID3D11ShaderResourceView? _cursorSrv;
    private int _cursorW, _cursorH;
    private int _cursorX, _cursorY;
    private bool _cursorVisible;

    public CaptureTarget Target { get; }
    public string BackendName => "DXGI";
    public bool Hdr { get; private set; }
    public float HdrScale { get; }
    public int Width { get; private set; }
    public int Height { get; private set; }
    public ID3D11ShaderResourceView? Srv => _srv;
    public bool HasFrame => _srv != null;
    public bool IsClosed { get; private set; }
    public bool NeedsDeviceReset { get; private set; }
    public long FramesReceived { get; private set; }

    public DxgiDuplicationSource(D3DContext d3d, CaptureTarget target)
    {
        if (target.Kind != CaptureTargetKind.Monitor)
            throw new InvalidOperationException("DXGI Desktop Duplication only supports display and region targets.");

        _d3d = d3d;
        Target = target;
        Hdr = target.Hdr;
        HdrScale = (float)(80.0 / Math.Clamp(target.SdrWhiteNits <= 0 ? 80 : target.SdrWhiteNits, 80, 1000));

        _output1 = FindOutput(d3d.Adapter, target.Handle);
        _output5 = _output1.QueryInterfaceOrNull<IDXGIOutput5>();
        try
        {
            _dup = CreateDuplication();
        }
        catch
        {
            _output5?.Dispose();
            _output1.Dispose();
            throw;
        }
        Log.Info($"Capture started (DXGI): {target.Name} ({(Hdr ? "HDR FP16" : "SDR BGRA")})");
    }

    private static IDXGIOutput1 FindOutput(IDXGIAdapter1 adapter, IntPtr hmon)
    {
        for (uint i = 0; adapter.EnumOutputs(i, out var output).Success; i++)
        {
            using (output)
            {
                if (output.Description.Monitor == hmon)
                    return output.QueryInterface<IDXGIOutput1>();
            }
        }
        throw new InvalidOperationException("Monitor is not attached to the active capture GPU.");
    }

    private IDXGIOutputDuplication CreateDuplication()
    {
        if (Target.Hdr && _output5 != null)
        {
            try
            {
                var dup = _output5.DuplicateOutput1(_d3d.Device, new[] { Format.R16G16B16A16_Float, Format.B8G8R8A8_UNorm });
                Hdr = true;
                return dup;
            }
            catch (Exception ex)
            {
                Log.Debug("DXGI HDR DuplicateOutput1 failed; retrying SDR: " + ex.Message);
            }
        }
        Hdr = false;
        return _output1.DuplicateOutput(_d3d.Device);
    }

    public bool Update()
    {
        if (IsClosed) return false;
        if (_dup == null)
        {
            TryReacquire();
            return false;
        }

        var hr = _dup.AcquireNextFrame(0, out var info, out var resource);
        if (hr == Vortice.DXGI.ResultCode.WaitTimeout) return false;

        if (hr == Vortice.DXGI.ResultCode.DeviceRemoved || hr == Vortice.DXGI.ResultCode.DeviceReset)
        {
            Log.Warn($"DXGI AcquireNextFrame reported device reset (0x{hr.Code:X8})");
            NeedsDeviceReset = true;
            IsClosed = true;
            return false;
        }
        if (hr == Vortice.DXGI.ResultCode.AccessLost || hr == Vortice.DXGI.ResultCode.AccessDenied)
        {
            ResetDuplication($"AcquireNextFrame returned 0x{hr.Code:X8}");
            return false;
        }
        if (hr.Failure)
        {
            Log.Warn($"DXGI AcquireNextFrame failed (0x{hr.Code:X8})");
            ResetDuplication($"AcquireNextFrame failed 0x{hr.Code:X8}");
            return false;
        }

        _loggedDefer = false;
        bool changed = false;
        try
        {
            if (info.LastMouseUpdateTime != 0)
            {
                _cursorVisible = info.PointerPosition.Visible;
                _cursorX = info.PointerPosition.Position.X;
                _cursorY = info.PointerPosition.Position.Y;
                if (info.PointerShapeBufferSize > 0)
                    UpdatePointerShape(info.PointerShapeBufferSize);
            }

            // Copy the initial desktop surface on the first frame even if nothing repainted yet; after that,
            // only copy when LastPresentTime != 0 so pointer-only updates don't re-copy an unchanged desktop.
            if ((info.LastPresentTime != 0 || !HasFrame) && resource != null)
            {
                using (resource)
                using (var frameTex = resource.QueryInterface<ID3D11Texture2D>())
                {
                    var desc = frameTex.Description;
                    int cw = (int)desc.Width, ch = (int)desc.Height;
                    var box = ComputeBox(cw, ch);
                    if (box.Width >= 2 && box.Height >= 2)
                    {
                        EnsureTexture(box.Width, box.Height, desc.Format);
                        _d3d.Context.CopySubresourceRegion(_tex!, 0, 0, 0, 0, frameTex, 0,
                            new Vortice.Mathematics.Box(box.Left, box.Top, 0, box.Right, box.Bottom, 1));
                        _lastBox = box;
                        FramesReceived++;
                        changed = true;
                    }
                }
            }
            else resource?.Dispose();
        }
        catch (SharpGenException ex) when (ex.ResultCode == Vortice.DXGI.ResultCode.DeviceRemoved || ex.ResultCode == Vortice.DXGI.ResultCode.DeviceReset)
        {
            Log.Warn($"DXGI frame copy hit device reset (0x{ex.ResultCode.Code:X8})");
            NeedsDeviceReset = true;
            IsClosed = true;
        }
        catch (Exception ex)
        {
            Log.Warn("DXGI frame copy failed: " + ex.Message);
        }
        finally
        {
            try { _dup?.ReleaseFrame(); } catch { }
        }
        return changed;
    }

    private void ResetDuplication(string reason)
    {
        try { _dup?.Dispose(); } catch { }
        _dup = null;
        // Drop the last frame so a persistent display disconnect doesn't keep probing a frozen bright texture.
        _srv?.Dispose();
        _srv = null;
        _tex?.Dispose();
        _tex = null;
        Width = 0;
        Height = 0;
        _nextReacquireTick = Environment.TickCount64 + 250;
        Log.Warn($"DXGI duplication interrupted ({reason}); will reacquire");
        if (_d3d.Device.DeviceRemovedReason.Failure)
        {
            NeedsDeviceReset = true;
            IsClosed = true;
        }
    }

    private void TryReacquire()
    {
        long now = Environment.TickCount64;
        if (now < _nextReacquireTick) return;
        _nextReacquireTick = now + 250;
        if (_d3d.Device.DeviceRemovedReason.Failure)
        {
            NeedsDeviceReset = true;
            IsClosed = true;
            return;
        }
        try
        {
            _dup = CreateDuplication();
            _loggedDefer = false;
            Log.Info($"DXGI duplication reacquired for {Target.Name}");
        }
        catch (SharpGenException ex) when (ex.ResultCode == Vortice.DXGI.ResultCode.DeviceRemoved || ex.ResultCode == Vortice.DXGI.ResultCode.DeviceReset)
        {
            NeedsDeviceReset = true;
            IsClosed = true;
        }
        catch (Exception ex)
        {
            if (!_loggedDefer) { _loggedDefer = true; Log.Debug("DXGI reacquire deferred: " + ex.Message); }
        }
    }

    private Native.RECT ComputeBox(int cw, int ch)
    {
        var r = Target.Crop ?? new Native.RECT(0, 0, cw, ch);
        int l = Math.Clamp(r.Left, 0, cw), t = Math.Clamp(r.Top, 0, ch);
        int rr = Math.Clamp(r.Right, l, cw), b = Math.Clamp(r.Bottom, t, ch);
        return new Native.RECT(l, t, rr, b);
    }

    private void EnsureTexture(int w, int h, Format format)
    {
        if (_tex != null && Width == w && Height == h && _texFormat == format) return;
        _srv?.Dispose();
        _tex?.Dispose();
        _tex = _d3d.Device.CreateTexture2D(new Texture2DDescription(format, (uint)w, (uint)h, 1, 1,
            BindFlags.ShaderResource, ResourceUsage.Default, CpuAccessFlags.None, 1, 0, ResourceOptionFlags.None));
        _srv = _d3d.Device.CreateShaderResourceView(_tex, null);
        _texFormat = format;
        Hdr = format == Format.R16G16B16A16_Float;
        Width = w;
        Height = h;
    }

    private unsafe void UpdatePointerShape(uint requiredBytes)
    {
        if (_dup == null || requiredBytes == 0 || requiredBytes > 4 * 1024 * 1024) return;
        if (_shapeRaw.Length < requiredBytes) _shapeRaw = new byte[requiredBytes];
        Result hr;
        OutduplPointerShapeInfo shapeInfo;
        fixed (byte* p = _shapeRaw)
            hr = _dup.GetFramePointerShape((uint)_shapeRaw.Length, (nint)p, out _, out shapeInfo);
        if (hr.Failure || shapeInfo.Width == 0 || shapeInfo.Height == 0) return;

        int w = (int)shapeInfo.Width;
        int h = shapeInfo.Type == ShapeMonochrome ? (int)shapeInfo.Height / 2 : (int)shapeInfo.Height;
        int pitch = (int)shapeInfo.Pitch;
        if (w <= 0 || h <= 0 || pitch <= 0) return;

        var premul = ConvertPointerToPremulBgra(_shapeRaw, shapeInfo.Type, w, h, pitch);
        UploadCursorTexture(premul, w, h);
    }

    internal static byte[] ConvertPointerToPremulBgra(byte[] raw, uint shapeType, int w, int h, int pitch)
    {
        var dst = new byte[w * h * 4];
        if (shapeType == ShapeMonochrome)
        {
            int xorOffset = h * pitch;
            for (int y = 0; y < h; y++)
            {
                for (int x = 0; x < w; x++)
                {
                    byte mask = (byte)(0x80 >> (x & 7));
                    int byteIdx = y * pitch + (x >> 3);
                    bool andBit = byteIdx < raw.Length && (raw[byteIdx] & mask) != 0;
                    bool xorBit = xorOffset + byteIdx < raw.Length && (raw[xorOffset + byteIdx] & mask) != 0;
                    int o = (y * w + x) * 4;
                    if (!andBit && !xorBit) { dst[o + 3] = 255; } // opaque black
                    else if (!andBit && xorBit) { dst[o] = dst[o + 1] = dst[o + 2] = dst[o + 3] = 255; } // opaque white
                    else if (andBit && xorBit) { dst[o] = dst[o + 1] = dst[o + 2] = 235; dst[o + 3] = 255; } // visible invert approximation
                }
            }
        }
        else if (shapeType == ShapeColor)
        {
            for (int y = 0; y < h; y++)
            {
                int row = y * pitch;
                for (int x = 0; x < w; x++)
                {
                    int s = row + x * 4;
                    if (s + 3 >= raw.Length) break;
                    byte a = raw[s + 3];
                    int o = (y * w + x) * 4;
                    dst[o] = (byte)(raw[s] * a / 255);
                    dst[o + 1] = (byte)(raw[s + 1] * a / 255);
                    dst[o + 2] = (byte)(raw[s + 2] * a / 255);
                    dst[o + 3] = a;
                }
            }
        }
        else if (shapeType == ShapeMaskedColor)
        {
            for (int y = 0; y < h; y++)
            {
                int row = y * pitch;
                for (int x = 0; x < w; x++)
                {
                    int s = row + x * 4;
                    if (s + 3 >= raw.Length) break;
                    byte b = raw[s], g = raw[s + 1], r = raw[s + 2], m = raw[s + 3];
                    int o = (y * w + x) * 4;
                    if (m == 0) { dst[o] = b; dst[o + 1] = g; dst[o + 2] = r; dst[o + 3] = 255; }
                    else if ((b | g | r) != 0) { dst[o] = b; dst[o + 1] = g; dst[o + 2] = r; dst[o + 3] = 255; }
                }
            }
        }
        return dst;
    }

    private unsafe void UploadCursorTexture(byte[] premulBgra, int w, int h)
    {
        if (_cursorTex == null || _cursorW != w || _cursorH != h)
        {
            _cursorSrv?.Dispose();
            _cursorTex?.Dispose();
            _cursorTex = _d3d.Device.CreateTexture2D(new Texture2DDescription(Format.B8G8R8A8_UNorm, (uint)w, (uint)h, 1, 1,
                BindFlags.ShaderResource, ResourceUsage.Default, CpuAccessFlags.None, 1, 0, ResourceOptionFlags.None));
            _cursorSrv = _d3d.Device.CreateShaderResourceView(_cursorTex, null);
            _cursorW = w;
            _cursorH = h;
        }
        fixed (byte* p = premulBgra)
            _d3d.Context.UpdateSubresource(_cursorTex, 0, null, (nint)p, (uint)(w * 4), 0);
    }

    /// <summary>Builds a clipped hardware-cursor overlay draw in output coordinates when DXGI supplies a separate pointer.</summary>
    public bool TryGetCursorDraw(in SourceLayout layout, out OverlayDraw draw)
    {
        draw = default;
        if (!Target.Cursor || !_cursorVisible || _cursorSrv == null || _cursorW <= 0 || _cursorH <= 0 || Width <= 0 || Height <= 0)
            return false;

        // Cursor position relative to the cropped source texture, then clipped to the visible source UV window.
        float sx0 = _cursorX - _lastBox.Left;
        float sy0 = _cursorY - _lastBox.Top;
        float sx1 = sx0 + _cursorW;
        float sy1 = sy0 + _cursorH;

        float visX0 = layout.U0 * Width, visY0 = layout.V0 * Height;
        float visX1 = layout.U1 * Width, visY1 = layout.V1 * Height;
        float cx0 = MathF.Max(sx0, visX0), cy0 = MathF.Max(sy0, visY0);
        float cx1 = MathF.Min(sx1, visX1), cy1 = MathF.Min(sy1, visY1);
        if (cx1 <= cx0 || cy1 <= cy0) return false;

        float visW = visX1 - visX0, visH = visY1 - visY0;
        if (visW <= 0 || visH <= 0) return false;

        float u0 = (cx0 - sx0) / _cursorW;
        float v0 = (cy0 - sy0) / _cursorH;
        float u1 = (cx1 - sx0) / _cursorW;
        float v1 = (cy1 - sy0) / _cursorH;
        float dx = layout.DstX + (cx0 - visX0) / visW * layout.DstW;
        float dy = layout.DstY + (cy0 - visY0) / visH * layout.DstH;
        float dw = (cx1 - cx0) / visW * layout.DstW;
        float dh = (cy1 - cy0) / visH * layout.DstH;

        draw = new OverlayDraw(null, dx, dy, dw, dh, 1f)
        {
            Texture = _cursorSrv,
            TextureWidth = _cursorW,
            TextureHeight = _cursorH,
            HasUvCrop = true,
            U0 = u0,
            V0 = v0,
            U1 = u1,
            V1 = v1,
        };
        return true;
    }

    public void Dispose()
    {
        try { _dup?.Dispose(); } catch { }
        try { _output5?.Dispose(); } catch { }
        try { _output1.Dispose(); } catch { }
        _cursorSrv?.Dispose();
        _cursorTex?.Dispose();
        _srv?.Dispose();
        _tex?.Dispose();
    }
}
