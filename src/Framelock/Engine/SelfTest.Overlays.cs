using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Framelock.Core;
using Framelock.Graphics;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.Mathematics;

namespace Framelock.Engine;

public static partial class SelfTest
{
    /// <summary>
    /// Dev aid for <c>--animshot=folder</c>: runs the overlay animation checks and the GPU motion blur check, saving the
    /// three blur frames as PNGs so real GPU output can be inspected without opening a window. Returns 0 when all pass.
    /// </summary>
    public static int DumpAnimationSamples(string folder)
    {
        try
        {
            Directory.CreateDirectory(folder);
            OverlayAnimator.RunSelfChecks();
            Log.Info("[animshot] overlay animation checks passed; " + VerifyOverlayMotionBlurGpu(folder));
            return 0;
        }
        catch (Exception ex)
        {
            Log.Error("animshot failed", ex);
            return 1;
        }
    }

    /// <summary>
    /// Composes a 160x80 card on a real D3D11 device at rest, with a horizontal streak and with a zoom streak, reads the
    /// frames back and checks the streaks feather past the resting edges while far pixels stay black. Throws on failure.
    /// </summary>
    private static string VerifyOverlayMotionBlurGpu(string? dumpFolder = null)
    {
        const int W = 640, H = 360, CardX = 240, CardY = 140, CardW = 160, CardH = 80, MidY = CardY + CardH / 2;
        // The primary monitor's GPU, like the recorder: on a machine without a GPU that is the basic display adapter.
        using var d3d = D3DContext.CreateForMonitor(DisplayInfo.GetAll().First(d => d.IsPrimary).Handle);
        using var comp = new Compositor(d3d, W, H);
        var card = SyntheticCard(CardW, CardH);
        var layout = SourceLayout.Compute(0, 0, W, H, ScaleMode.Fit);

        byte[] Render(string name, OverlayDraw draw)
        {
            comp.Compose(null, 0, 0, false, 1f, layout, ScaleFilter.Auto, new Color4(0, 0, 0, 1), new[] { draw });
            var px = comp.ReadCompositeFull();
            if (dumpFolder != null) SavePng(Path.Combine(dumpFolder, name + ".png"), px, W, H);
            return px;
        }
        // Brightest of B, G and R at (x, y).
        static int Lum(byte[] px, int x, int y) { int i = (y * W + x) * 4; return Math.Max(px[i], Math.Max(px[i + 1], px[i + 2])); }
        static void Expect(bool pass, string what) { if (!pass) throw new InvalidOperationException("GPU motion blur check failed: " + what); }

        var still = new OverlayDraw(card, CardX, CardY, CardW, CardH, 1f);
        var rest = Render("rest", still);
        Expect(Lum(rest, CardX + 40, MidY) > 200, "the card is bright at rest");
        Expect(Lum(rest, CardX + CardW + 12, MidY) == 0, "nothing draws past the card at rest");

        var streak = Render("directional-blur", still with { BlurPxX = 64f });
        int right12 = Lum(streak, CardX + CardW + 12, MidY), right28 = Lum(streak, CardX + CardW + 28, MidY);
        int left12 = Lum(streak, CardX - 13, MidY);
        Expect(right12 > 0 && left12 > 0, $"the streak reaches 12 px past both edges (right {right12}, left {left12})");
        Expect(right12 > right28, $"the streak fades out with distance ({right12} at 12 px, {right28} at 28 px)");
        Expect(Lum(streak, CardX + CardW + 60, MidY) == 0 && Lum(streak, CardX - 61, MidY) == 0, "pixels far from the streak stay black");

        var zoom = Render("zoom-blur", still with { ZoomBlur = 0.24f });
        int zr = Lum(zoom, CardX + CardW + 4, MidY), zb = Lum(zoom, CardX + CardW / 2, CardY + CardH + 4);
        Expect(zr > 0 && zb > 0, $"the zoom streak reaches past the right and bottom edges ({zr}, {zb})");
        Expect(Lum(zoom, CardX + CardW / 2, MidY) > 200, "the card centre stays bright under zoom blur");
        Expect(Lum(zoom, CardX + CardW + 40, MidY) == 0 && Lum(zoom, CardX + CardW / 2, CardY + CardH + 40) == 0, "pixels far from the zoom streak stay black");

        return $"GPU motion blur verified on {d3d.AdapterName}: streak {right12}/{right28} right, {left12} left; zoom {zr}/{zb}";
    }

    /// <summary>
    /// Runs the 32x18 GPU source probe shader on real D3D11 textures matching four key cases: solid black, solid black
    /// with a bright 32x32 cursor (the wedged-DWM signature), dark-mode UI, and normal content. Throws on failure.
    /// </summary>
    public static string VerifySourceProbeGpu()
    {
        const int W = 1920, H = 1080;
        using var d3d = D3DContext.CreateForMonitor(DisplayInfo.GetAll().First(d => d.IsPrimary).Handle);
        using var comp = new Compositor(d3d, 640, 360);
        var probe = new byte[Compositor.SourceProbeWidth * Compositor.SourceProbeHeight * 4];

        FrameSignalSample ProbeTexture(byte[] bgra, bool cursorBakedIn)
        {
            var desc = new Texture2DDescription(Format.B8G8R8A8_UNorm, W, H, 1, 1,
                BindFlags.ShaderResource, ResourceUsage.Immutable, CpuAccessFlags.None, 1, 0, ResourceOptionFlags.None);
            ID3D11Texture2D tex;
            unsafe
            {
                fixed (byte* p = bgra)
                    tex = d3d.Device.CreateTexture2D(desc, new SubresourceData((nint)p, (uint)(W * 4)));
            }
            using (tex)
            using (var srv = d3d.Device.CreateShaderResourceView(tex, null))
            {
                if (!comp.ProbeSourceFrame(srv, W, H, false, 1f, probe, wait: true))
                    throw new InvalidOperationException("GPU source probe readback returned false");
                return CaptureHealthMonitor.ClassifyFrameGrid(
                    probe, Compositor.SourceProbeWidth, Compositor.SourceProbeHeight, W, H, cursorBakedIn);
            }
        }

        static void Expect(bool pass, string what) { if (!pass) throw new InvalidOperationException("GPU source probe check failed: " + what); }

        // 1. Solid black 1080p source
        var black = new byte[W * H * 4];
        for (int i = 3; i < black.Length; i += 4) black[i] = 255;
        var sBlack = ProbeTexture(black, cursorBakedIn: true);
        Expect(sBlack.IsBlack && sBlack.LitCells == 0, $"solid black must classify as black (got lit={sBlack.LitCells}, max={sBlack.MaxChannel})");

        // 2. Solid black + bright 32x32 cursor at (800, 500) -> exact wedged-WGC signature
        var cursorOnly = (byte[])black.Clone();
        for (int y = 500; y < 532; y++)
            for (int x = 800; x < 832; x++)
            {
                int i = (y * W + x) * 4;
                cursorOnly[i] = cursorOnly[i + 1] = cursorOnly[i + 2] = 255;
            }
        var sCursor = ProbeTexture(cursorOnly, cursorBakedIn: true);
        Expect(sCursor.IsBlack, $"solid black + 32x32 cursor must still classify as black (got lit={sCursor.LitCells}, max={sCursor.MaxChannel})");

        // 3. Dark-mode app UI (#181A20 background across the screen)
        var darkUi = new byte[W * H * 4];
        for (int i = 0; i < darkUi.Length; i += 4)
        {
            darkUi[i] = 0x20; darkUi[i + 1] = 0x1A; darkUi[i + 2] = 0x18; darkUi[i + 3] = 255;
        }
        var sDarkUi = ProbeTexture(darkUi, cursorBakedIn: true);
        Expect(!sDarkUi.IsBlack && sDarkUi.LitCells == Compositor.SourceProbeWidth * Compositor.SourceProbeHeight,
            $"dark-mode UI must NOT classify as black (got isBlack={sDarkUi.IsBlack}, lit={sDarkUi.LitCells})");

        // 4. Normal desktop frame with a bright window strip
        var normal = (byte[])black.Clone();
        for (int y = 120; y < 780; y++)
            for (int x = 200; x < 1400; x++)
            {
                int i = (y * W + x) * 4;
                normal[i] = 180; normal[i + 1] = 140; normal[i + 2] = 90;
            }
        var sNormal = ProbeTexture(normal, cursorBakedIn: true);
        Expect(!sNormal.IsBlack && sNormal.LitCells > 20, $"normal window content must NOT classify as black (got lit={sNormal.LitCells})");

        return $"GPU source probe verified on {d3d.AdapterName}: black lit={sBlack.LitCells}, black+cursor lit={sCursor.LitCells} (black={sCursor.IsBlack}), darkUi lit={sDarkUi.LitCells}, normal lit={sNormal.LitCells}";
    }

    /// <summary>An opaque cyan card with a 4 px white border, premultiplied BGRA.</summary>
    private static OverlayBitmap SyntheticCard(int w, int h)
    {
        var px = new byte[w * h * 4];
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                bool border = x < 4 || y < 4 || x >= w - 4 || y >= h - 4;
                int i = (y * w + x) * 4;
                px[i] = 255;                       // B
                px[i + 1] = 255;                   // G
                px[i + 2] = (byte)(border ? 255 : 0); // R
                px[i + 3] = 255;                   // A
            }
        return new OverlayBitmap { Width = w, Height = h, Pixels = px };
    }

    private static void SavePng(string file, byte[] bgra, int w, int h)
    {
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(BitmapSource.Create(w, h, 96, 96, PixelFormats.Bgr32, null, bgra, w * 4)));
        using var fs = File.Create(file);
        enc.Save(fs);
    }
}
