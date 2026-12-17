using System.Windows.Interop;
using System.Windows.Threading;
using Framelock.Core;
using Framelock.Engine;

namespace Framelock.Ui;

public enum CaptureBarMode { Area, Window, Screen }

/// <param name="RegionRect">Area: monitor-relative physical pixels. Window: unused (default). Screen: the whole monitor.</param>
/// <param name="ExactSize">The area is exactly a preset size (1080p, 1440p): the video should be that size too, 1:1.</param>
public sealed record CaptureBarResult(SourceKind SourceKind, string DisplayId, Native.RECT RegionRect, bool ExactSize, WindowInfo? Window);

/// <summary>A shape lock for the area box. Exact sizes also fix its pixel size.</summary>
internal sealed record CaptureAspect(string Label, double? Ratio, int ExactW = 0, int ExactH = 0);

/// <summary>
/// The record hotkey's capture bar: a live, see-through overlay on every monitor plus a floating bar with the mode,
/// mic, system audio, frame rate and Record. Area mode is ready to drag at once. Holds the current pick.
/// </summary>
public sealed class CaptureBarSession
{
    private static CaptureBarSession? _active;
    public static bool IsOpen => _active != null;
    public static void CancelActive() => _active?.Finish(null);
    public static void FocusActive() => _active?.FocusHost();

    private readonly TaskCompletionSource<CaptureBarResult?> _tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly RecorderController _rec;
    private readonly AppSettings _s;
    private readonly DispatcherTimer _timer;
    private CaptureBarOverlay? _barHost; // the overlay showing the bar
    private float _micLevel, _desktopLevel; // smoothed meters
    private bool _finished;

    internal readonly List<CaptureBarOverlay> Overlays = new();
    internal readonly CaptureBarControl Bar = new();
    internal readonly List<CaptureAspect> Aspects = new();
    internal List<WindowInfo> TopWindows { get; }
    internal CaptureAspect Aspect { get; private set; }
    internal CaptureBarMode Mode { get; private set; } = CaptureBarMode.Area;

    // The pick. Area: Owner + AreaRect (monitor-relative px). Window: PickedWindow (+ the monitor it was clicked on). Screen: Owner.
    internal CaptureBarOverlay? Owner { get; private set; }
    internal Native.RECT? AreaRect { get; private set; }
    internal WindowInfo? PickedWindow { get; private set; }

    private CaptureBarSession(RecorderController rec, AppSettings s, IReadOnlyList<DisplayInfo> displays)
    {
        _rec = rec;
        _s = s;
        TopWindows = WindowInfo.GetCapturable(false);
        Aspects.AddRange(new CaptureAspect[] { new("Free", null), new("16:9", 16 / 9.0), new("9:16", 9 / 16.0) });
        foreach (var (label, w, h) in new[] { ("1080p", 1920, 1080), ("1440p", 2560, 1440) })
            if (displays.Any(d => w <= d.Width && h <= d.Height)) Aspects.Add(new CaptureAspect(label, (double)w / h, w, h));
        Aspect = Aspects[0];
        _timer = new DispatcherTimer(DispatcherPriority.Render) { Interval = TimeSpan.FromMilliseconds(1000.0 / 30) };
        _timer.Tick += (_, _) => PushAudio();
    }

    /// <summary>Shows the capture bar and returns the pick, or null when it was cancelled.</summary>
    public static Task<CaptureBarResult?> PickAsync(RecorderController rec)
    {
        if (_active != null) return Task.FromResult<CaptureBarResult?>(null);
        var displays = DisplayInfo.GetAll();
        var session = new CaptureBarSession(rec, rec.Settings, displays);
        _active = session;
        try { session.Open(displays); }
        catch (Exception ex)
        {
            Log.Error("Capture bar failed to open", ex);
            session.Finish(null);
        }
        return session._tcs.Task;
    }

    private void Open(IReadOnlyList<DisplayInfo> displays)
    {
        foreach (var d in displays) Overlays.Add(new CaptureBarOverlay(this, d));
        if (Overlays.Count == 0) { Finish(null); return; }
        WireBar();
        Bar.SetAspects(Aspects.Select(a => a.Label).ToList(), 0, LastArea() != null);
        Native.GetCursorPos(out var cp);
        var host = Overlays.FirstOrDefault(o => o.Contains(cp)) ?? Overlays[0];
        BringBarTo(host, cp.X);
        PushAudio();
        UpdateSelection();
        foreach (var o in Overlays) o.Show();
        _timer.Start();
        FocusHost();
        Dispatcher.CurrentDispatcher.BeginInvoke(DispatcherPriority.Input, FocusHost);
    }

    private void FocusHost()
    {
        if (_barHost is not { } host) return;
        var hwnd = new WindowInteropHelper(host).Handle;
        if (hwnd != IntPtr.Zero) Native.SetForegroundWindow(hwnd);
        host.Activate();
        host.Focus();
    }

    private void WireBar()
    {
        Bar.ModeChanged += SetMode;
        Bar.AspectChosen += SetAspect;
        Bar.LastAreaClicked += RestoreLastArea;
        // The 30 fps audio feed shows each change on the next frame.
        Bar.MicToggleClicked += () => { if (!_s.MicEnabled) _rec.SetMicEnabled(true); else _rec.SetMicMuted(!_s.MicMuted, announce: false); };
        Bar.MicDeviceChosen += _rec.SelectMicDevice;
        Bar.MicOffClicked += () => _rec.SetMicEnabled(false);
        Bar.DesktopToggleClicked += () => { if (!_s.DesktopAudioEnabled) _rec.SetDesktopEnabled(true); else _s.DesktopMuted = !_s.DesktopMuted; };
        Bar.FpsClicked += () => _s.Fps = _s.Fps switch { 60 => 120, 120 => 30, _ => 60 };
        Bar.RecordClicked += Confirm;
        Bar.CloseClicked += () => Finish(null);
    }

    // ------------------------------------------------------------------ picks

    internal void SetMode(CaptureBarMode mode)
    {
        if (Mode == mode) return;
        Mode = mode;
        PickedWindow = null;
        AreaRect = null;
        Owner = mode == CaptureBarMode.Screen ? _barHost : null; // full screen is ready at once: the monitor the bar is on
        Bar.SetMode(mode);
        foreach (var o in Overlays) o.OnModeChanged();
        UpdateSelection();
    }

    internal void SelectArea(CaptureBarOverlay owner, Native.RECT rect) { Owner = owner; AreaRect = rect; UpdateSelection(); }
    internal void SelectWindow(CaptureBarOverlay clickedOn, WindowInfo window) { Owner = clickedOn; PickedWindow = window; UpdateSelection(); }
    internal void SelectScreen(CaptureBarOverlay screen) { Owner = screen; UpdateSelection(); }

    internal void ClearPick()
    {
        if (Mode == CaptureBarMode.Screen) return;
        Owner = null;
        AreaRect = null;
        PickedWindow = null;
        UpdateSelection();
    }

    private void SetAspect(int index)
    {
        if (index < 0 || index >= Aspects.Count || Aspects[index] == Aspect) return;
        var a = Aspect = Aspects[index];
        if (a.ExactW > 0)
        {
            // Exact pixels: centred on the current box, or under the bar on ultrawides.
            var host = Owner is { } o && o.Fits(a) ? o : _barHost is { } b && b.Fits(a) ? b : Overlays.FirstOrDefault(x => x.Fits(a));
            if (host == null) return;
            var (cx, cy) = host == Owner && AreaRect is { } r ? (r.Left + r.Width / 2.0, r.Top + r.Height / 2.0) : (host.DefaultCenterX, host.Display.Height / 2.0);
            SelectArea(host, host.ExactAt(cx, cy, a));
            BringBarTo(host);
            host.Activate();
        }
        else if (a.Ratio is double ratio && Owner is { } owner && AreaRect is { } s) SelectArea(owner, owner.Reshape(s, ratio));
        else foreach (var o in Overlays) o.Redraw();
    }

    /// <summary>The region saved from the last area recording, when its monitor is still there and it still fits.</summary>
    private (CaptureBarOverlay Overlay, Native.RECT Rect)? LastArea()
    {
        var o = Overlays.FirstOrDefault(x => string.Equals(x.Display.DeviceName, _s.RegionDisplayId, StringComparison.OrdinalIgnoreCase));
        var r = new Native.RECT(_s.RegionX, _s.RegionY, _s.RegionX + _s.RegionWidth, _s.RegionY + _s.RegionHeight);
        if (o == null || r.Left < 0 || r.Top < 0 || r.Width < 16 || r.Height < 16 || r.Right > o.Display.Width || r.Bottom > o.Display.Height) return null;
        return (o, r);
    }

    private void RestoreLastArea()
    {
        if (LastArea() is not { } last) return;
        SetMode(CaptureBarMode.Area);
        // Keep an exact preset when the saved box is one; otherwise free shape, so the box can be resized.
        int exact = Aspects.FindIndex(a => a.ExactW == last.Rect.Width && a.ExactH == last.Rect.Height);
        Aspect = Aspects[Math.Max(0, exact)];
        Bar.SetAspectIndex(Math.Max(0, exact));
        SelectArea(last.Overlay, last.Rect);
        BringBarTo(last.Overlay);
        last.Overlay.Activate();
    }

    /// <summary>Moves the bar to the monitor the user is working on, so Record stays close.</summary>
    internal void BringBarTo(CaptureBarOverlay host, int? cursorX = null)
    {
        if (_barHost == host) return;
        _barHost?.UnmountBar(Bar);
        _barHost = host;
        host.MountBar(Bar, cursorX ?? host.Display.Bounds.Left + host.Display.Width / 2);
    }

    internal bool CanRecord => Mode switch
    {
        CaptureBarMode.Area => Owner != null && AreaRect is { Width: >= 16, Height: >= 16 },
        CaptureBarMode.Window => PickedWindow != null,
        _ => Owner != null,
    };

    private void UpdateSelection()
    {
        string? summary = Mode switch
        {
            CaptureBarMode.Area when AreaRect is { } r => $"{r.Width & ~1} x {r.Height & ~1} area",
            CaptureBarMode.Window when PickedWindow is { } w => $"\"{w.Title}\"",
            CaptureBarMode.Screen when Owner is { } o => $"Display {o.Display.Index}",
            _ => null,
        };
        Bar.SetSelectionState(CanRecord, summary);
        foreach (var o in Overlays) o.Redraw();
    }
    // ------------------------------------------------------------------ finish

    internal void Confirm()
    {
        if (!CanRecord) return;
        CaptureBarResult? result = null;
        switch (Mode)
        {
            case CaptureBarMode.Area when Owner is { } o && AreaRect is { } s:
            {
                int w = s.Width & ~1, h = s.Height & ~1; // even sizes keep every encoder happy
                result = new(SourceKind.Region, o.Display.DeviceName, new Native.RECT(s.Left, s.Top, s.Left + w, s.Top + h), Aspect.ExactW == w && Aspect.ExactH == h, null);
                break;
            }
            case CaptureBarMode.Window when PickedWindow is { } win:
                if (!Native.IsWindow(win.Handle)) { ClearPick(); return; } // closed while the bar was open
                result = new(SourceKind.Window, "", default, false, win);
                break;
            case CaptureBarMode.Screen when Owner is { } screen:
                result = new(SourceKind.Display, screen.Display.DeviceName, new Native.RECT(0, 0, screen.Display.Width, screen.Display.Height), false, null);
                break;
        }
        if (result != null) Finish(result);
    }

    internal void Finish(CaptureBarResult? result)
    {
        if (_finished) return;
        _finished = true;
        _timer.Stop();
        if (_active == this) _active = null;
        // Close first: the caller starts recording the moment the task completes.
        foreach (var o in Overlays.ToArray()) o.CloseQuietly();
        _tcs.TrySetResult(result);
    }

    // ------------------------------------------------------------------ live audio

    private void PushAudio()
    {
        var a = _rec.Pipeline?.Audio;
        float mic = a?.MicLevel ?? 0, desktop = a?.DesktopLevel ?? 0;
        // Fast attack, smooth release (same feel as the main window meters).
        _micLevel = mic >= _micLevel ? mic : _micLevel * 0.85f + mic * 0.15f;
        _desktopLevel = desktop >= _desktopLevel ? desktop : _desktopLevel * 0.85f + desktop * 0.15f;
        string micName = a is { IsMicCapturing: true } ? a.MicStatus : _s.MicDeviceName ?? "System default";
        Bar.UpdateAudio(new CaptureBarAudioState(
            _s.MicEnabled, _s.MicMuted, _s.MicEnabled && a?.MicUnavailable == true, micName, _s.MicDeviceId, _micLevel,
            _s.DesktopAudioEnabled, _s.DesktopMuted, _s.DesktopAudioEnabled && a?.DesktopUnavailable == true, _desktopLevel,
            _s.Fps, _rec.OutputInfo));
    }
}
