using Framelock.Graphics;
using Vortice.Direct3D11;

namespace Framelock.Capture;

/// <summary>Common contract for screen capture backends (Windows.Graphics.Capture and DXGI Desktop Duplication).</summary>
public interface IScreenSource : IDisposable
{
    CaptureTarget Target { get; }
    string BackendName { get; }
    bool Hdr { get; }
    float HdrScale { get; }
    int Width { get; }
    int Height { get; }
    ID3D11ShaderResourceView? Srv { get; }
    bool HasFrame { get; }
    bool IsClosed { get; }
    bool NeedsDeviceReset { get; }
    long FramesReceived { get; }
    bool Update();
    bool TryGetCursorDraw(in SourceLayout layout, out OverlayDraw draw) { draw = default; return false; }
}
