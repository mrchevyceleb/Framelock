namespace Framelock.Engine;

/// <summary>Result of downsampling and inspecting the captured source texture before overlays are composited.</summary>
public readonly record struct FrameSignalSample(
    bool HasSample,
    bool IsBlack,
    int LitCells,
    int TotalCells,
    byte MaxChannel);

/// <summary>Snapshot published by <see cref="CapturePipeline"/> on each probe interval for health monitoring.</summary>
public readonly record struct CaptureSignalSnapshot(
    int Generation,
    string BackendName,
    bool HasFrame,
    bool DxgiFailedForTarget,
    FrameSignalSample Sample);

public enum CaptureRecoveryAction
{
    None,
    RecycleWgc,
    FallbackToDxgi,
}

public sealed record CaptureWarningEvent(string Title, string Message);

public readonly record struct CaptureHealthInput(
    double DtSeconds,
    bool IsRecording,
    bool IsPaused,
    bool IsWindowTarget,
    bool IsWindowMinimized,
    bool HasFrame,
    string BackendName,
    bool CanFallbackToDxgi,
    bool DwmOrGpuResetSeen,
    bool DwmRestarted,
    FrameSignalSample Sample);

public readonly record struct CaptureHealthState(
    string BadgeText,
    string BadgeTooltip,
    CaptureRecoveryAction Recovery,
    CaptureWarningEvent? Warning)
{
    public static CaptureHealthState None => new("", "", CaptureRecoveryAction.None, null);
}

/// <summary>
/// Watches the captured source signal (before overlays) for a wedged black-screen or stalled capture feed.
/// Coordinates automatic recovery (WGC recycle, then DXGI Desktop Duplication fallback for monitor/region targets)
/// and surfaces a loud HUD/preview/toast alert with one-click relaunch if in-process recovery cannot restore video.
/// Pure logic, deterministic self-checks via <c>--capturecheck</c> and <c>--selftest</c>.
/// </summary>
public sealed class CaptureHealthMonitor
{
    public const int ProbeWidth = 32;
    public const int ProbeHeight = 18;
    public const byte LitChannelThreshold = 4;       // pure wedged black is 0; dark UI (#08090B) is >= 11
    public const int MaxCursorPx = 96;               // covers 100%-300% DPI mouse cursors
    public const double StepSeconds = 2.0;           // dwell per recovery/alert phase once a fault is suspected
    public const double InitialBlackSeconds = 4.0;   // dwell before recycling when starting on black without a reset

    private double _phaseSeconds;
    private bool _triedRecycle;
    private bool _triedDxgi;
    private bool _warned;
    private bool _everSawVideo;
    private string _activeBadge = "";
    private string _activeTooltip = "";

    public bool HasActiveAlert => _activeBadge.Length > 0;

    public void Reset()
    {
        _phaseSeconds = 0;
        _triedRecycle = false;
        _triedDxgi = false;
        _warned = false;
        _everSawVideo = false;
        _activeBadge = "";
        _activeTooltip = "";
    }

    /// <summary>
    /// Classifies a downsampled <c>width x height</c> BGRA source grid (captured before overlays).
    /// Treats a solid-black frame with only a single cursor-sized lit patch as black when <paramref name="cursorEnabled"/> is true,
    /// matching the Windows.Graphics.Capture wedged-DWM failure mode (solid black + live mouse cursor).
    /// </summary>
    public static FrameSignalSample ClassifyFrameGrid(ReadOnlySpan<byte> bgra, int width, int height, int srcWidth, int srcHeight, bool cursorEnabled)
    {
        int total = width * height;
        if (width <= 0 || height <= 0 || bgra.Length < total * 4)
            return default;

        int litCount = 0;
        int minX = width, maxX = -1, minY = height, maxY = -1;
        byte maxCh = 0;

        for (int y = 0; y < height; y++)
        {
            int row = y * width * 4;
            for (int x = 0; x < width; x++)
            {
                int o = row + x * 4;
                byte b = bgra[o], g = bgra[o + 1], r = bgra[o + 2];
                byte peak = Math.Max(r, Math.Max(g, b));
                if (peak > maxCh) maxCh = peak;
                if (peak >= LitChannelThreshold)
                {
                    litCount++;
                    if (x < minX) minX = x;
                    if (x > maxX) maxX = x;
                    if (y < minY) minY = y;
                    if (y > maxY) maxY = y;
                }
            }
        }

        if (litCount == 0)
            return new FrameSignalSample(true, true, 0, total, maxCh);

        bool isBlack = false;
        if (cursorEnabled && srcWidth > 0 && srcHeight > 0)
        {
            // Scale the cursor bounding box proportionally to the cropped source size (capped at half the frame so
            // full-width bars or tiny crops filled with real content don't classify as a cursor).
            int maxSpanX = Math.Clamp((int)Math.Ceiling((double)MaxCursorPx * width / srcWidth) + 1, 2, Math.Max(2, width / 2));
            int maxSpanY = Math.Clamp((int)Math.Ceiling((double)MaxCursorPx * height / srcHeight) + 1, 2, Math.Max(2, height / 2));
            int spanX = maxX - minX + 1;
            int spanY = maxY - minY + 1;
            if (spanX <= maxSpanX && spanY <= maxSpanY)
                isBlack = true;
        }

        return new FrameSignalSample(true, isBlack, litCount, total, maxCh);
    }

    public CaptureHealthState Update(in CaptureHealthInput i)
    {
        bool onWgc = string.Equals(i.BackendName, "WGC", StringComparison.OrdinalIgnoreCase);

        // A DWM restart invalidates per-process WGC state even before frames go visibly black: recycle WGC immediately.
        if (i.DwmRestarted && onWgc)
        {
            _triedRecycle = true;
            _phaseSeconds = 0;
            return CurrentState(CaptureRecoveryAction.RecycleWgc, null);
        }

        // Hold timers while paused or while a captured window is minimized (Windows stops painting minimized windows).
        if (i.IsPaused || (i.IsWindowTarget && i.IsWindowMinimized))
            return CurrentState(CaptureRecoveryAction.None, null);

        // Healthy frame: clear timers, recovery phase, and any active warning immediately.
        if (i.HasFrame && i.Sample.HasSample && !i.Sample.IsBlack)
        {
            _everSawVideo = true;
            _phaseSeconds = 0;
            _triedRecycle = false;
            _triedDxgi = false;
            _warned = false;
            _activeBadge = "";
            _activeTooltip = "";
            return CaptureHealthState.None;
        }

        bool noFrames = !i.HasFrame;
        bool blackFrame = i.HasFrame && i.Sample.HasSample && i.Sample.IsBlack;
        if (!noFrames && !blackFrame)
            return CurrentState(CaptureRecoveryAction.None, null);

        // Once healthy video has already been captured and no DWM/GPU reset occurred, black frames with live delivery
        // are valid black content (title cards, cutscenes, dark loading screens). Never tear down a healthy session.
        if (blackFrame && _everSawVideo && !i.DwmOrGpuResetSeen)
        {
            _phaseSeconds = 0;
            return CurrentState(CaptureRecoveryAction.None, null);
        }

        _phaseSeconds += Math.Clamp(i.DtSeconds, 0, 1.0);

        // Step 1: recycle WGC once. Wait longer before recycling if starting on black without a graphics reset.
        double recycleWait = blackFrame && !i.DwmOrGpuResetSeen ? InitialBlackSeconds : StepSeconds;
        if (onWgc && !_triedRecycle && _phaseSeconds >= recycleWait)
        {
            _triedRecycle = true;
            _phaseSeconds = 0;
            return CurrentState(CaptureRecoveryAction.RecycleWgc, null);
        }

        // Step 2: for monitor/region targets where WGC stayed black or stalled, switch to DXGI Desktop Duplication.
        if (onWgc && _triedRecycle && !_triedDxgi && !i.IsWindowTarget && i.CanFallbackToDxgi && _phaseSeconds >= StepSeconds)
        {
            _triedDxgi = true;
            _phaseSeconds = 0;
            return CurrentState(CaptureRecoveryAction.FallbackToDxgi, null);
        }

        // Step 3: recovery exhausted. If DXGI opened cleanly with no graphics reset and also reads solid black
        // directly from the GPU scanout, the display is genuinely showing black — stay quiet instead of false-alerting.
        if (blackFrame && !onWgc && !i.DwmOrGpuResetSeen)
            return CurrentState(CaptureRecoveryAction.None, null);

        bool recoveryExhausted = !onWgc || (_triedRecycle && (_triedDxgi || i.IsWindowTarget || !i.CanFallbackToDxgi));
        if (recoveryExhausted && _phaseSeconds >= StepSeconds)
        {
            _activeBadge = blackFrame ? "BLACK SCREEN" : "NO VIDEO";
            _activeTooltip = BuildTooltip(blackFrame, i.IsWindowTarget, i.DwmOrGpuResetSeen, i.BackendName);
            CaptureWarningEvent? warn = null;
            if (!_warned)
            {
                _warned = true;
                warn = BuildWarning(blackFrame, i.IsRecording, i.IsWindowTarget, i.DwmOrGpuResetSeen, _everSawVideo);
            }
            return CurrentState(CaptureRecoveryAction.None, warn);
        }

        return CurrentState(CaptureRecoveryAction.None, null);
    }

    private CaptureHealthState CurrentState(CaptureRecoveryAction recovery, CaptureWarningEvent? warn) =>
        new(_activeBadge, _activeTooltip, recovery, warn);

    private static string BuildTooltip(bool blackFrame, bool isWindow, bool dwmOrGpuReset, string backend)
    {
        if (blackFrame)
        {
            var cause = dwmOrGpuReset
                ? "Windows capture appears stuck after a graphics or DWM reset."
                : isWindow
                    ? "Windows is sending solid black frames for this window."
                    : $"Capture ({backend}) is sending solid black frames.";
            return cause + " Click to relaunch Framelock.";
        }
        return $"No video frames are arriving from {backend}. Click to relaunch Framelock.";
    }

    private static CaptureWarningEvent BuildWarning(bool blackFrame, bool isRecording, bool isWindow, bool dwmOrGpuReset, bool everSawVideo)
    {
        string title = blackFrame
            ? (isRecording ? "Recording a black screen" : "Black screen detected")
            : (isRecording ? "No video frames arriving" : "Capture feed stalled");
        string reason = dwmOrGpuReset
            ? "Windows capture stopped updating after a graphics driver or DWM reset and couldn't recover in-place."
            : isWindow
                ? "Windows is sending black frames for this window (some protected apps or a wedged graphics session block window capture)."
                : everSawVideo
                    ? "Video frames stopped arriving and automatic recovery couldn't restore the picture."
                    : "Capture is only receiving black frames even after automatic recovery.";
        string action = isRecording
            ? " Click Relaunch Framelock to finish this file cleanly and restart with a fresh capture session."
            : " Click Relaunch Framelock to start a fresh capture session.";
        return new CaptureWarningEvent(title, reason + action);
    }

    // ================================================================== deterministic self-checks

    public static int RunSelfChecks(Action<string> say)
    {
        var fails = new List<string>();
        void Check(string name, bool ok, string detail)
        {
            if (ok) say($"PASS {name}: {detail}");
            else { fails.Add($"{name}: {detail}"); say($"FAIL {name}: {detail}"); }
        }

        static byte[] MakeGrid(byte b = 0, byte g = 0, byte r = 0)
        {
            var buf = new byte[ProbeWidth * ProbeHeight * 4];
            for (int i = 0; i < buf.Length; i += 4) { buf[i] = b; buf[i + 1] = g; buf[i + 2] = r; buf[i + 3] = 255; }
            return buf;
        }
        static void PaintRect(byte[] buf, int x0, int y0, int w, int h, byte b, byte g, byte r)
        {
            for (int y = y0; y < Math.Min(ProbeHeight, y0 + h); y++)
                for (int x = x0; x < Math.Min(ProbeWidth, x0 + w); x++)
                {
                    int o = (y * ProbeWidth + x) * 4;
                    buf[o] = b; buf[o + 1] = g; buf[o + 2] = r; buf[o + 3] = 255;
                }
        }

        // 1. Solid black + cursor on Matt's 1968x906 region, and 64px cursor inside a small 256x256 crop (8x5 cells)
        var gRegion = MakeGrid();
        PaintRect(gRegion, 14, 8, 2, 2, 255, 255, 255);
        var sRegion = ClassifyFrameGrid(gRegion, ProbeWidth, ProbeHeight, 1968, 906, cursorEnabled: true);
        var gSmall = MakeGrid();
        PaintRect(gSmall, 10, 6, 8, 5, 255, 255, 255);
        var sSmall = ClassifyFrameGrid(gSmall, ProbeWidth, ProbeHeight, 256, 256, cursorEnabled: true);
        var sNoCursor = ClassifyFrameGrid(gRegion, ProbeWidth, ProbeHeight, 1968, 906, cursorEnabled: false);
        Check("cursor-classifier", sRegion.IsBlack && sSmall.IsBlack && !sNoCursor.IsBlack,
            $"region={sRegion.IsBlack} small256={sSmall.IsBlack} cursorOff={sNoCursor.IsBlack}");

        // 2. Non-black scenes: dark UI (#0C0C0C), OLED + thin status bar, two separated elements
        var sDark = ClassifyFrameGrid(MakeGrid(12, 12, 12), ProbeWidth, ProbeHeight, 1920, 1080, cursorEnabled: true);
        var gBar = MakeGrid();
        PaintRect(gBar, 0, ProbeHeight - 1, ProbeWidth, 1, 34, 34, 34);
        var sBar = ClassifyFrameGrid(gBar, ProbeWidth, ProbeHeight, 256, 256, cursorEnabled: true);
        var gTwo = MakeGrid();
        PaintRect(gTwo, 1, 1, 1, 1, 200, 200, 200);
        PaintRect(gTwo, ProbeWidth - 2, ProbeHeight - 2, 1, 1, 200, 200, 200);
        var sTwo = ClassifyFrameGrid(gTwo, ProbeWidth, ProbeHeight, 1920, 1080, cursorEnabled: true);
        Check("non-black-scenes", !sDark.IsBlack && !sBar.IsBlack && !sTwo.IsBlack,
            $"dark={sDark.IsBlack} bar={sBar.IsBlack} two={sTwo.IsBlack}");

        var blackSample = new FrameSignalSample(true, true, 2, ProbeWidth * ProbeHeight, 255);
        var litSample = new FrameSignalSample(true, false, 420, ProbeWidth * ProbeHeight, 220);

        static CaptureHealthState Step(CaptureHealthMonitor m, double secs, Func<CaptureHealthInput> make, List<CaptureRecoveryAction>? acts = null, List<CaptureWarningEvent>? warns = null)
        {
            CaptureHealthState last = CaptureHealthState.None;
            int n = (int)Math.Round(secs / 0.25);
            for (int k = 0; k < n; k++)
            {
                last = m.Update(make());
                if (last.Recovery != CaptureRecoveryAction.None) acts?.Add(last.Recovery);
                if (last.Warning != null) warns?.Add(last.Warning);
            }
            return last;
        }

        // 3. Healthy recording hits a 10s black title card/cutscene (no reset) -> zero recycle, zero fallback, zero alert
        var mTitle = new CaptureHealthMonitor();
        var aTitle = new List<CaptureRecoveryAction>();
        var wTitle = new List<CaptureWarningEvent>();
        Step(mTitle, 1.0, () => new(0.25, true, false, false, false, true, "WGC", true, false, false, litSample), aTitle, wTitle);
        var rTitle = Step(mTitle, 10.0, () => new(0.25, true, false, false, false, true, "WGC", true, false, false, blackSample), aTitle, wTitle);
        Check("valid-black-content-quiet", aTitle.Count == 0 && wTitle.Count == 0 && rTitle.BadgeText == "",
            $"acts={aTitle.Count} warns={wTitle.Count} badge='{rTitle.BadgeText}'");

        // 4. Wedged WGC from start -> RecycleWgc at 4s -> FallbackToDxgi at 6s -> DXGI lit clears cleanly
        var mRec = new CaptureHealthMonitor();
        var aRec = new List<CaptureRecoveryAction>();
        var wRec = new List<CaptureWarningEvent>();
        Step(mRec, 4.0, () => new(0.25, true, false, false, false, true, "WGC", true, false, false, blackSample), aRec, wRec);
        bool recycled = aRec.SequenceEqual(new[] { CaptureRecoveryAction.RecycleWgc });
        Step(mRec, 2.0, () => new(0.25, true, false, false, false, true, "WGC", true, false, false, blackSample), aRec, wRec);
        bool fellBack = aRec.SequenceEqual(new[] { CaptureRecoveryAction.RecycleWgc, CaptureRecoveryAction.FallbackToDxgi });
        var rRec = Step(mRec, 0.5, () => new(0.25, true, false, false, false, true, "DXGI", false, false, false, litSample), aRec, wRec);
        Check("wedged-wgc-recovers-via-dxgi", recycled && fellBack && wRec.Count == 0 && rRec.BadgeText == "",
            $"recycled={recycled} fellBack={fellBack} warns={wRec.Count} badge='{rRec.BadgeText}'");

        // 5. Starting on a legitimate black display with no reset -> DXGI confirms black -> stays quiet (no false Relaunch)
        var mLegit = new CaptureHealthMonitor();
        var aLegit = new List<CaptureRecoveryAction>();
        var wLegit = new List<CaptureWarningEvent>();
        Step(mLegit, 6.0, () => new(0.25, true, false, false, false, true, "WGC", true, false, false, blackSample), aLegit, wLegit);
        var rLegit = Step(mLegit, 6.0, () => new(0.25, true, false, false, false, true, "DXGI", false, false, false, blackSample), aLegit, wLegit);
        Check("dxgi-confirmed-black-quiet", wLegit.Count == 0 && rLegit.BadgeText == "",
            $"warns={wLegit.Count} badge='{rLegit.BadgeText}'");

        // 6. DWM restart routes through monitor -> immediate RecycleWgc -> FallbackToDxgi -> BLACK SCREEN + Relaunch if still black
        var mDwm = new CaptureHealthMonitor();
        var aDwm = new List<CaptureRecoveryAction>();
        var wDwm = new List<CaptureWarningEvent>();
        Step(mDwm, 1.0, () => new(0.25, true, false, false, false, true, "WGC", true, false, false, litSample), aDwm, wDwm);
        var rPulse = mDwm.Update(new(0.25, true, false, false, false, true, "WGC", true, true, true, blackSample));
        if (rPulse.Recovery != CaptureRecoveryAction.None) aDwm.Add(rPulse.Recovery);
        Step(mDwm, 2.0, () => new(0.25, true, false, false, false, true, "WGC", true, true, false, blackSample), aDwm, wDwm);
        var rDwm = Step(mDwm, 2.25, () => new(0.25, true, false, false, false, true, "DXGI", false, true, false, blackSample), aDwm, wDwm);
        Check("dwm-restart-escalation", aDwm.SequenceEqual(new[] { CaptureRecoveryAction.RecycleWgc, CaptureRecoveryAction.FallbackToDxgi })
            && rDwm.BadgeText == "BLACK SCREEN" && wDwm.Count == 1,
            $"acts=[{string.Join(",", aDwm)}] badge='{rDwm.BadgeText}' warns={wDwm.Count}");

        // 7. Window black from start (DXGI unavailable) -> RecycleWgc -> BLACK SCREEN -> clears when video resumes
        var mWin = new CaptureHealthMonitor();
        var aWin = new List<CaptureRecoveryAction>();
        var wWin = new List<CaptureWarningEvent>();
        var rWin = Step(mWin, 6.25, () => new(0.25, true, false, true, false, true, "WGC", false, false, false, blackSample), aWin, wWin);
        var rClear = Step(mWin, 0.25, () => new(0.25, true, false, true, false, true, "WGC", false, false, false, litSample));
        Check("window-black-and-clear", aWin.SequenceEqual(new[] { CaptureRecoveryAction.RecycleWgc })
            && rWin.BadgeText == "BLACK SCREEN" && wWin.Count == 1 && rClear.BadgeText == "",
            $"acts=[{string.Join(",", aWin)}] badge='{rWin.BadgeText}' cleared='{rClear.BadgeText}'");

        // 8. Paused or minimized window holds timers quietly
        var mHold = new CaptureHealthMonitor();
        var aHold = new List<CaptureRecoveryAction>();
        var wHold = new List<CaptureWarningEvent>();
        var rPause = Step(mHold, 10, () => new(0.25, true, true, false, false, true, "WGC", true, true, false, blackSample), aHold, wHold);
        var rMin = Step(mHold, 10, () => new(0.25, true, false, true, true, false, "WGC", false, true, false, default), aHold, wHold);
        Check("paused-and-minimized-quiet", aHold.Count == 0 && wHold.Count == 0 && rPause.BadgeText == "" && rMin.BadgeText == "",
            $"acts={aHold.Count} warns={wHold.Count}");

        // 9. Zero frames (e.g. DXGI AccessLost after display disconnect even after prior video) -> NO VIDEO alert
        var mDrop = new CaptureHealthMonitor();
        var aDrop = new List<CaptureRecoveryAction>();
        var wDrop = new List<CaptureWarningEvent>();
        Step(mDrop, 1.0, () => new(0.25, true, false, false, false, true, "DXGI", false, false, false, litSample), aDrop, wDrop);
        var rDrop = Step(mDrop, 2.25, () => new(0.25, true, false, false, false, false, "DXGI", false, false, false, default), aDrop, wDrop);
        Check("no-frames-raises-no-video", rDrop.BadgeText == "NO VIDEO" && wDrop.Count == 1,
            $"badge='{rDrop.BadgeText}' warns={wDrop.Count}");

        say($"CaptureHealthMonitor checks: {9 - fails.Count}/9 passed");
        return fails.Count == 0 ? 0 : 1;
    }
}
