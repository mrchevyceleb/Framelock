using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Framelock.Audio;
using Framelock.Capture;
using Framelock.Core;
using Framelock.Encoding;
using Framelock.Graphics;
using Vortice.Mathematics;

namespace Framelock.Engine;

/// <summary>Everything that needs a pipeline rebuild when it changes.</summary>
public sealed record PipelineConfig(IntPtr Monitor, long AdapterLuid, int Width, int Height, int Fps, bool SeparateAudioTracks, int AudioBitrateKbps)
{
    public override string ToString() => $"{Width}x{Height}@{Fps}";
}

public sealed record PipelineStats(double OutputFps, double CaptureFps, long Frames, long Lagged, long EncoderDropped, double VideoMbps,
                                   int SourceWidth, int SourceHeight, bool Hdr, bool Encoding, string? EncoderLabel)
{
    /// <summary>Average / worst time the video thread spent on one frame (capture + compose + encode submit).</summary>
    public double WorkMsAvg { get; init; }
    public double WorkMsMax { get; init; }
    public string? BackendName { get; init; }
}

/// <summary>
/// The real-time core. A dedicated MMCSS thread paced by a high-resolution timer produces exactly <c>Fps</c> frames per second:
/// capture → GPU composite (scale + HDR tone-map + overlays) → NV12 → hardware encoder, plus a throttled preview.
/// Constant frame rate output: frame N has pts N, so audio (placed on the same QPC timeline) stays locked to it.
/// </summary>
public sealed class CapturePipeline : IDisposable
{
    private static readonly long Freq = Stopwatch.Frequency;

    public PipelineConfig Config { get; }
    public D3DContext D3D { get; }
    public PacketHub Hub { get; } = new();
    public AudioEngine Audio { get; }
    public long T0 { get; }
    public int Fps => Config.Fps;

    private readonly AppSettings _settings;
    private readonly Compositor _comp;
    private readonly WebcamTexture _webcamTexture;
    public volatile WebcamCapture? Webcam;
    public volatile bool WebcamOnly;
    private readonly Thread _thread;
    private readonly ConcurrentQueue<Action> _commands = new();
    private readonly object _encLock = new();
    private Task? _encOpen;
    private volatile bool _stop, _loopDone;

    private sealed record TargetRequest(CaptureTarget? Target, bool PreferDxgi, int Generation);
    private IScreenSource? _source;
    private CaptureTarget? _target;
    private bool _sourcePreferDxgi;
    private int _appliedGeneration;
    private volatile TargetRequest? _requestedTarget;
    private volatile bool _targetDirty;
    private bool _dxgiFailedForTarget;
    private int _sourceGeneration;
    private int _deviceLostRaised;
    private long _lastProbeTicks;
    private long _lastDeviceCheckTicks;
    private readonly byte[] _probeWork = new byte[Compositor.SourceProbeWidth * Compositor.SourceProbeHeight * 4];
    private readonly object _signalLock = new();
    private CaptureSignalSnapshot _latestSignal = new(0, "WGC", false, false, default);

    private VideoEncoder? _encoder;
    private StreamInfo? _videoStream;
    private readonly List<StreamInfo> _audioStreams = new();
    private readonly List<AudioEncoder> _audioEncoders = new();
    private volatile int _forceKey;
    private long _frameIndex;

    // preview (triple-swap under a tiny lock)
    private byte[] _previewWork, _previewShared, _previewUi;
    private bool _previewFresh;
    private readonly object _previewLock = new();
    public volatile bool PreviewEnabled = true;
    public int PreviewWidth => _comp.PreviewWidth;
    public int PreviewHeight => _comp.PreviewHeight;

    /// <summary>Null until the controller pushes the first snapshot, so the animator's first look is the real overlay list.</summary>
    public volatile OverlayState[]? Overlays;
    /// <summary>Timeline µs that interval overlays count from (recording start).</summary>
    public long OverlayClockOriginUs;

    private string? _bgText;
    private Color4 _bg = new(0, 0, 0, 1);

    // stats
    private long _statWorkTicks, _statWorkMax, _statLoops;
    private long _lagged, _stoppedEncoderDropped, _statFrames, _statCaptured, _lastStatTicks, _lastStatBytes, _consecutiveErrors;
    private PipelineStats _stats = new(0, 0, 0, 0, 0, 0, 0, 0, false, false, null);
    public PipelineStats Stats => _stats;
    public long Lagged => Interlocked.Read(ref _lagged);
    public long EncoderDropped => Interlocked.Read(ref _stoppedEncoderDropped) + (_encoder?.FramesDropped ?? 0);

    public event Action<string>? SourceLost;
    public event Action<string>? EncoderFailed;
    public event Action<int>? DeviceLost;
    public event Action<Exception>? Fatal;
    /// <summary>Raised on the video thread when the last webcam overlay finishes leaving, so the camera can stop.</summary>
    public event Action? WebcamOverlayExited;

    public int SourceGeneration => Volatile.Read(ref _sourceGeneration);
    public CaptureSignalSnapshot LatestSignal { get { lock (_signalLock) return _latestSignal; } }

    public IReadOnlyList<StreamInfo> Streams => _videoStream == null ? _audioStreams : new[] { _videoStream }.Concat(_audioStreams).ToList();
    public bool EncoderRunning => _encoder != null;
    /// <summary>Whether frames are being composed, which is what advances overlay animations.</summary>
    public bool IsRendering => PreviewEnabled || _encoder != null;
    /// <summary>A webcam overlay with a live frame is on screen or still animating out.</summary>
    public bool WebcamOverlayActive => _webcamOverlayActive;
    private volatile bool _webcamOverlayActive;
    public string? EncoderLabel => _encoder?.Info.Label;
    public long CurrentFrame => Interlocked.Read(ref _frameIndex);
    public long FrameTimeUs(long frame) => frame * 1_000_000L / Config.Fps;
    public long NowUs => FrameTimeUs(CurrentFrame);

    public CapturePipeline(PipelineConfig config, AppSettings settings)
    {
        Config = config;
        _settings = settings;

        var adapter = D3DContext.FindAdapterByLuid(config.AdapterLuid) ?? D3DContext.FindAdapterForMonitor(config.Monitor) ?? D3DContext.FindBestAdapter();
        D3D = D3DContext.Create(adapter);
        try
        {
            _comp = new Compositor(D3D, config.Width, config.Height);
            _webcamTexture = new WebcamTexture(D3D);
            int pBytes = _comp.PreviewWidth * _comp.PreviewHeight * 4;
            _previewWork = new byte[pBytes];
            _previewShared = new byte[pBytes];
            _previewUi = new byte[pBytes];

            T0 = Stopwatch.GetTimestamp();
            _audioEncoders.Add(new AudioEncoder(1, config.SeparateAudioTracks ? "Mix (game + mic)" : "Audio", config.AudioBitrateKbps, Hub.Publish));
            if (config.SeparateAudioTracks)
            {
                _audioEncoders.Add(new AudioEncoder(2, "Desktop audio", config.AudioBitrateKbps, Hub.Publish));
                _audioEncoders.Add(new AudioEncoder(3, "Microphone", config.AudioBitrateKbps, Hub.Publish));
            }
            unsafe
            {
                foreach (var ae in _audioEncoders)
                    _audioStreams.Add(new StreamInfo(ae.Track, ae.Name, ae.Context, new FFmpeg.AutoGen.AVRational { num = 48000, den = 1 }));
            }
            Audio = new AudioEngine(T0, settings, _audioEncoders[0], _audioEncoders.ElementAtOrDefault(1), _audioEncoders.ElementAtOrDefault(2));
        }
        catch
        {
            _comp?.Dispose();
            D3D.Dispose();
            throw;
        }

        _thread = new Thread(VideoLoop) { Name = "Framelock video", IsBackground = true, Priority = ThreadPriority.Highest };
        _thread.Start();
        Log.Info($"Pipeline started {config} on {D3D.AdapterName}");
    }

    // ------------------------------------------------------------------ control (any thread)

    public void SetTarget(CaptureTarget? target, bool preferDxgi = false)
    {
        int gen = Interlocked.Increment(ref _sourceGeneration);
        _requestedTarget = new TargetRequest(target, preferDxgi, gen);
        _targetDirty = true;
    }

    /// <summary>Recreates the active capture source in-place on the video thread (used to clear wedged WGC sessions).</summary>
    public Task RecycleCaptureAsync()
    {
        int gen = Interlocked.Increment(ref _sourceGeneration);
        return RunOnVideoThread(() =>
        {
            var t = _target;
            if (t == null || _deviceLostRaised != 0) return;
            Log.Warn($"Recycling {_source?.BackendName ?? "capture"} source for {t.Name}");
            _source?.Dispose();
            _source = null;
            _comp.ResetSourceProbe();
            _appliedGeneration = gen;
            try
            {
                _source = OpenSource(t, _sourcePreferDxgi);
                PublishSignal(gen, _source.BackendName, _source.HasFrame, _dxgiFailedForTarget, default);
            }
            catch (Exception ex)
            {
                Log.Error($"Capture recycle failed for {t.Name}", ex);
                PublishSignal(gen, _sourcePreferDxgi ? "DXGI" : "WGC", false, _dxgiFailedForTarget, default);
                if (!CheckDeviceRemoved()) SourceLost?.Invoke($"Can't capture {t.Name}: {ex.Message}");
            }
        });
    }

    /// <summary>Switches a monitor/region target to DXGI Desktop Duplication on the video thread.</summary>
    public Task SwitchToDxgiAsync()
    {
        int gen = Interlocked.Increment(ref _sourceGeneration);
        return RunOnVideoThread(() =>
        {
            var t = _target;
            if (t == null || t.Kind != CaptureTargetKind.Monitor || _deviceLostRaised != 0)
            {
                _appliedGeneration = gen;
                return;
            }
            _source?.Dispose();
            _source = null;
            _comp.ResetSourceProbe();
            _appliedGeneration = gen;
            try
            {
                _source = new DxgiDuplicationSource(D3D, t);
                _sourcePreferDxgi = true;
                _dxgiFailedForTarget = false;
                Log.Warn($"Switched capture of {t.Name} to DXGI Desktop Duplication fallback");
                PublishSignal(gen, _source.BackendName, _source.HasFrame, false, default);
            }
            catch (Exception ex)
            {
                Log.Warn($"DXGI Desktop Duplication unavailable for {t.Name}: {ex.Message}");
                _dxgiFailedForTarget = true;
                if (!CheckDeviceRemoved())
                {
                    try { _source = new WgcSource(D3D, t); }
                    catch (Exception wex) { Log.Warn($"WGC restore after DXGI failure failed: {wex.Message}"); }
                }
                PublishSignal(gen, _source?.BackendName ?? "WGC", _source?.HasFrame ?? false, true, default);
            }
        });
    }

    private IScreenSource OpenSource(CaptureTarget t, bool preferDxgi)
    {
        if (preferDxgi && t.Kind == CaptureTargetKind.Monitor)
        {
            try { return new DxgiDuplicationSource(D3D, t); }
            catch (Exception ex)
            {
                Log.Warn($"Preferred DXGI capture unavailable for {t.Name} ({ex.Message}); trying WGC");
                _dxgiFailedForTarget = true;
            }
        }
        return new WgcSource(D3D, t);
    }

    private void PublishSignal(int gen, string backend, bool hasFrame, bool dxgiFailed, FrameSignalSample sample)
    {
        lock (_signalLock)
            _latestSignal = new CaptureSignalSnapshot(gen, backend, hasFrame, dxgiFailed, sample);
    }

    private bool CheckDeviceRemoved()
    {
        if (_deviceLostRaised != 0) return true;
        var reason = D3D.Device.DeviceRemovedReason;
        if (reason.Success) return false;
        if (Interlocked.Exchange(ref _deviceLostRaised, 1) == 0)
        {
            Log.Warn($"D3D11 device removed/reset detected (HRESULT 0x{reason.Code:X8})");
            DeviceLost?.Invoke(reason.Code);
        }
        return true;
    }

    /// <summary>Forces a keyframe on the next frame and returns the timeline time (µs) cuts should use.</summary>
    public long RequestKeyframe()
    {
        long t = NowUs;
        _forceKey = 1;
        return t;
    }

    private Task RunOnVideoThread(Action a, Action? onStopped = null)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int done = 0;
        void Finish(Action work)
        {
            if (Interlocked.Exchange(ref done, 1) != 0) return;
            try { work(); tcs.TrySetResult(); }
            catch (Exception ex) { tcs.TrySetException(ex); }
        }
        if (_stop) { Finish(() => onStopped?.Invoke()); return tcs.Task; }
        _commands.Enqueue(() => Finish(_stop ? () => onStopped?.Invoke() : a));
        if (_loopDone) Finish(() => onStopped?.Invoke());
        return tcs.Task;
    }

    /// <summary>Starts the video encoder (off the video thread, so capture doesn't hitch) if it isn't running.</summary>
    public Task EnsureEncoderAsync(EncoderInfo info, VideoEncoderSettings settings)
    {
        Task openTask;
        lock (_encLock)
        {
            if (_stop || _encoder != null) return Task.CompletedTask;
            var prev = _encOpen;
            openTask = Task.Run(async () =>
            {
                if (prev != null) { try { await prev.ConfigureAwait(false); } catch { } }
                if (_stop || _encoder != null) return;
                var enc = new VideoEncoder(info, D3D, Config.Width, Config.Height, Config.Fps, settings, _comp.Nv12Supported, Hub.Publish);
                if (_stop) { enc.Dispose(); return; }
                StreamInfo si;
                unsafe { si = new StreamInfo(0, "Video", enc.Context, new FFmpeg.AutoGen.AVRational { num = Config.Fps, den = 1 }); }
                await RunOnVideoThread(() =>
                {
                    if (_stop || _encoder != null) { enc.Dispose(); si.Dispose(); return; }
                    _videoStream?.Dispose();
                    _videoStream = si;
                    _encoder = enc;
                    _forceKey = 1;
                }, onStopped: () => { enc.Dispose(); si.Dispose(); }).ConfigureAwait(false);
            });
            _encOpen = openTask;
        }
        return openTask;
    }

    /// <summary>Flushes and closes the video encoder (nothing is recording or buffering anymore).</summary>
    public Task StopEncoderAsync() => RunOnVideoThread(() =>
    {
        var enc = _encoder;
        if (enc == null) return;
        try { enc.Flush(); } catch (Exception ex) { Log.Warn("Encoder flush: " + ex.Message); }
        Interlocked.Add(ref _stoppedEncoderDropped, enc.FramesDropped);
        _encoder = null;
        enc.Dispose();
    });

    public Task<string> TakeScreenshotAsync(string path)
    {
        var tcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        _commands.Enqueue(() =>
        {
            try
            {
                var px = _comp.ReadCompositeFull();
                int w = _comp.Width, h = _comp.Height;
                Task.Run(() =>
                {
                    try
                    {
                        for (int i = 3; i < px.Length; i += 4) px[i] = 255;
                        var bmp = BitmapSource.Create(w, h, 96, 96, PixelFormats.Bgra32, null, px, w * 4);
                        var encoder = new PngBitmapEncoder();
                        encoder.Frames.Add(BitmapFrame.Create(bmp));
                        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                        using (var fs = File.Create(path)) encoder.Save(fs);
                        tcs.TrySetResult(path);
                    }
                    catch (Exception ex) { tcs.TrySetException(ex); }
                });
            }
            catch (Exception ex) { tcs.TrySetException(ex); }
        });
        return tcs.Task;
    }

    /// <summary>Latest preview frame (BGRA, PreviewWidth×PreviewHeight) or null when nothing new since the last call.</summary>
    public byte[]? TakePreview()
    {
        lock (_previewLock)
        {
            if (!_previewFresh) return null;
            (_previewShared, _previewUi) = (_previewUi, _previewShared);
            _previewFresh = false;
            return _previewUi;
        }
    }

    // ------------------------------------------------------------------ video thread

    private void VideoLoop()
    {
        Native.timeBeginPeriod(1);
        uint taskIndex = 0;
        var mmcss = Native.AvSetMmThreadCharacteristics("Games", ref taskIndex);
        using var timer = new HighResTimer();
        long frameTicks = Freq / Config.Fps;
        long n = 0;
        _lastStatTicks = Stopwatch.GetTimestamp();
        try
        {
            while (!_stop)
            {
                long target = T0 + (long)((Int128)n * Freq / Config.Fps);
                timer.WaitUntil(target);
                long behind = Stopwatch.GetTimestamp() - target;
                if (behind > frameTicks * 2)
                {
                    // Fell behind (GPU saturated / system stall): skip the missed slots instead of bursting. Don't fill them with
                    // repeated frames either - under GPU contention the extra encodes deepen the stall (measured: 119 → 12 fps).
                    // Timestamps stay exact, so the previous frame just shows longer and A/V sync is unaffected.
                    long skip = behind / frameTicks;
                    n += skip;
                    Interlocked.Add(ref _lagged, skip);
                }
                Interlocked.Exchange(ref _frameIndex, n);

                while (_commands.TryDequeue(out var cmd)) cmd();
                try
                {
                    long w0 = Stopwatch.GetTimestamp();
                    RenderFrame(n);
                    long w = Stopwatch.GetTimestamp() - w0;
                    _statWorkTicks += w;
                    if (w > _statWorkMax) _statWorkMax = w;
                    _consecutiveErrors = 0;
                }
                catch (Exception ex)
                {
                    Log.Error($"Frame {n} failed", ex);
                    if (CheckDeviceRemoved()) break;
                    if (++_consecutiveErrors > 30) { Fatal?.Invoke(ex); break; }
                }
                n++;
                _statLoops++;
                UpdateStats();
            }
        }
        finally
        {
            _loopDone = true;
            if (mmcss != IntPtr.Zero) Native.AvRevertMmThreadCharacteristics(mmcss);
            Native.timeEndPeriod(1);
            while (_commands.TryDequeue(out var cmd)) { try { cmd(); } catch { } }
        }
    }

    private void RenderFrame(long n)
    {
        if (_deviceLostRaised != 0) return;

        long nowTicks = Stopwatch.GetTimestamp();
        if (nowTicks - _lastDeviceCheckTicks >= Freq / 2)
        {
            _lastDeviceCheckTicks = nowTicks;
            if (CheckDeviceRemoved()) return;
        }

        if (_targetDirty)
        {
            _targetDirty = false;
            var req = _requestedTarget;
            var t = req?.Target;
            bool preferDxgi = req?.PreferDxgi ?? false;
            int gen = req?.Generation ?? Volatile.Read(ref _sourceGeneration);
            if (t != _target || (t != null && preferDxgi != _sourcePreferDxgi))
            {
                _source?.Dispose();
                _source = null;
                _target = t;
                _sourcePreferDxgi = preferDxgi;
                _dxgiFailedForTarget = false;
                _comp.ResetSourceProbe();
                _appliedGeneration = gen;
                if (t != null)
                {
                    try { _source = OpenSource(t, preferDxgi); }
                    catch (Exception ex)
                    {
                        Log.Error($"Could not start capture of {t.Name}", ex);
                        if (!CheckDeviceRemoved())
                            SourceLost?.Invoke($"Can't capture {t.Name}: {ex.Message}");
                    }
                }
                PublishSignal(gen, _source?.BackendName ?? (preferDxgi ? "DXGI" : "WGC"), _source?.HasFrame ?? false, _dxgiFailedForTarget, default);
            }
            else
            {
                _appliedGeneration = gen;
                PublishSignal(gen, _source?.BackendName ?? (preferDxgi ? "DXGI" : "WGC"), _source?.HasFrame ?? false, _dxgiFailedForTarget, default);
            }
        }

        var src = _source;
        if (src != null)
        {
            if (src.Update()) _statCaptured++;
            if (src.NeedsDeviceReset)
            {
                src.Dispose();
                _source = null;
                src = null;
                if (!CheckDeviceRemoved() && Interlocked.Exchange(ref _deviceLostRaised, 1) == 0)
                {
                    Log.Warn("Capture backend requested D3D11 device reset");
                    DeviceLost?.Invoke(Vortice.DXGI.ResultCode.DeviceReset.Code);
                }
                return;
            }
            if (src.IsClosed)
            {
                Log.Info($"Capture target closed: {src.Target.Name}");
                SourceLost?.Invoke($"{src.Target.Name} was closed");
                src.Dispose();
                _source = null;
                _target = null;
                src = null;
            }
        }

        // Probe the raw captured source (before overlays) every 250ms, even when preview is off or capture bar is open.
        if (!WebcamOnly && src != null && nowTicks - _lastProbeTicks >= Freq / 4)
        {
            _lastProbeTicks = nowTicks;
            int gen = _appliedGeneration;
            if (src.HasFrame && src.Srv != null)
            {
                if (_comp.ProbeSourceFrame(src.Srv, src.Width, src.Height, src.Hdr, src.HdrScale, _probeWork))
                {
                    // DXGI renders the hardware cursor separately as an overlay, so its raw desktop texture has no cursor baked in.
                    bool cursorBakedIn = src is WgcSource && src.Target.Cursor;
                    var sample = CaptureHealthMonitor.ClassifyFrameGrid(
                        _probeWork, Compositor.SourceProbeWidth, Compositor.SourceProbeHeight, src.Width, src.Height, cursorBakedIn);
                    PublishSignal(gen, src.BackendName, true, _dxgiFailedForTarget, sample);
                }
                else
                {
                    // First probe slot is in flight; keep HasFrame updated without fabricating a black sample.
                    lock (_signalLock)
                    {
                        if (_latestSignal.Generation != gen || !_latestSignal.HasFrame)
                            _latestSignal = new CaptureSignalSnapshot(gen, src.BackendName, true, _dxgiFailedForTarget, default);
                    }
                }
            }
            else
            {
                PublishSignal(gen, src.BackendName, false, _dxgiFailedForTarget, default);
            }
        }

        bool needEncode = _encoder != null;
        int previewEvery = Math.Max(1, (int)Math.Round(Config.Fps / 30.0));
        bool needPreview = PreviewEnabled && n % previewEvery == 0;
        if (!needEncode && !needPreview) return;
        if (_webcamTexture.Update(Webcam) && WebcamOnly) _statCaptured++;

        // ---- compose ----
        var bgText = _settings.BackgroundColor;
        if (bgText != _bgText)
        {
            _bgText = bgText;
            var c = OverlayRenderer.ParseColor(bgText, System.Windows.Media.Colors.Black);
            _bg = new Color4(c.R / 255f, c.G / 255f, c.B / 255f, 1f);
        }
        int sw = WebcamOnly ? _webcamTexture.Width : src?.Width ?? 0;
        int sh = WebcamOnly ? _webcamTexture.Height : src?.Height ?? 0;
        var layout = SourceLayout.Compute(sw, sh, Config.Width, Config.Height, _settings.ScaleMode);
        if (WebcamOnly && _settings.WebcamMirror) layout = layout with { U0 = layout.U1, U1 = layout.U0 };
        _comp.Compose(WebcamOnly ? _webcamTexture.Srv : src?.HasFrame == true ? src.Srv : null, sw, sh,
            !WebcamOnly && (src?.Hdr ?? false), src?.HdrScale ?? 1f, layout, _settings.ScaleFilter, _bg, BuildOverlayDraws(n, src, layout));

        // ---- encode ----
        var enc = _encoder;
        if (enc != null)
        {
            bool key = Interlocked.Exchange(ref _forceKey, 0) == 1;
            try
            {
                if (_comp.Nv12Supported)
                {
                    _comp.ConvertToNv12();
                    enc.Encode(_comp.Nv12Texture!, n, key);
                }
                else enc.Encode(_comp.CompositeTexture, n, key);
            }
            catch (Exception ex) { OnEncodeError(enc, ex); }
        }

        // ---- preview ----
        if (needPreview && _comp.RenderPreview(_previewWork))
        {
            lock (_previewLock)
            {
                (_previewWork, _previewShared) = (_previewShared, _previewWork);
                _previewFresh = true;
            }
        }
        _statFrames++;
    }

    private void OnEncodeError(VideoEncoder enc, Exception ex)
    {
        Log.Error("Video encoder failed", ex);
        Interlocked.Add(ref _stoppedEncoderDropped, enc.FramesDropped);
        _encoder = null;
        try { enc.Dispose(); } catch { }
        EncoderFailed?.Invoke(ex.Message);
    }

    private readonly List<OverlayDraw> _draws = new();
    private readonly OverlayAnimator _overlayAnimator = new();

    private List<OverlayDraw> BuildOverlayDraws(long n, IScreenSource? src, in SourceLayout layout)
    {
        _draws.Clear();
        if (!WebcamOnly && src != null && src.TryGetCursorDraw(layout, out var cursorDraw))
            _draws.Add(cursorDraw);
        if (Overlays is not { } list) return _draws;
        long frameUs = FrameTimeUs(n);
        // Every overlay steps, drawable or not. Webcam overlays wait for the first camera frame before they animate.
        _overlayAnimator.Advance(list, frameUs / 1e6, (frameUs - OverlayClockOriginUs) / 1e6, _webcamTexture.Srv != null);
        bool webcamActive = _overlayAnimator.HasActiveWebcamOverlay;
        bool wasWebcamActive = _webcamOverlayActive;
        _webcamOverlayActive = webcamActive;
        if (wasWebcamActive && !webcamActive) WebcamOverlayExited?.Invoke();
        foreach (var o in list)
        {
            bool camera = o.Kind == OverlayKind.Webcam;
            if (camera ? _webcamTexture.Srv == null : o.Bitmap == null) continue;
            var state = camera && _webcamTexture.Width > 0 ? o with { AspectRatio = (double)_webcamTexture.Height / _webcamTexture.Width } : o;
            if (!_overlayAnimator.TryGetTransform(state, Config.Width, Config.Height, out var t) || t.Opacity <= 0.001 || t.W < 1 || t.H < 1) continue;
            _draws.Add(new OverlayDraw(o.Bitmap, (float)t.X, (float)t.Y, (float)t.W, (float)t.H, (float)t.Opacity)
            {
                Texture = camera ? _webcamTexture.Srv : null,
                TextureWidth = _webcamTexture.Width, TextureHeight = _webcamTexture.Height,
                Mirror = camera && _settings.WebcamMirror,
                BlurPxX = t.BlurPxX, BlurPxY = t.BlurPxY, ZoomBlur = t.ZoomBlur,
            });
        }
        return _draws;
    }

    private void UpdateStats()
    {
        long now = Stopwatch.GetTimestamp();
        double dt = (double)(now - _lastStatTicks) / Freq;
        if (dt < 1.0) return;
        var enc = _encoder;
        long bytes = enc?.BytesOut ?? 0;
        double mbps = enc != null && bytes >= _lastStatBytes ? (bytes - _lastStatBytes) * 8 / dt / 1e6 : 0;
        _lastStatBytes = bytes;
        _stats = new PipelineStats(_statFrames / dt, _statCaptured / dt, CurrentFrame, _lagged, enc?.FramesDropped ?? 0, mbps,
            WebcamOnly ? _webcamTexture.Width : _source?.Width ?? 0, WebcamOnly ? _webcamTexture.Height : _source?.Height ?? 0,
            !WebcamOnly && (_source?.Hdr ?? false), enc != null, enc?.Info.Label)
        {
            WorkMsAvg = _statLoops > 0 ? _statWorkTicks * 1000.0 / Freq / _statLoops : 0,
            WorkMsMax = _statWorkMax * 1000.0 / Freq,
            BackendName = WebcamOnly ? "Webcam" : _source?.BackendName,
        };
        _statWorkTicks = _statWorkMax = _statLoops = 0;
        _statFrames = 0;
        _statCaptured = 0;
        _lastStatTicks = now;
    }

    // ------------------------------------------------------------------ shutdown

    public void Dispose()
    {
        Task? pendingEnc;
        lock (_encLock)
        {
            if (_stop) return;
            _stop = true;
            pendingEnc = _encOpen;
        }
        _thread.Join(3000);
        // Wait for any in-flight VideoEncoder build so it never touches D3D after D3D.Dispose().
        bool encIdle = true;
        if (pendingEnc != null)
        {
            try { encIdle = pendingEnc.Wait(5000); }
            catch { encIdle = true; }
            if (!encIdle) Log.Warn("Encoder startup didn't finish in time; leaving D3D device allocated");
        }
        try { Audio.Stop(); } catch (Exception ex) { Log.Warn("Audio stop: " + ex.Message); }
        if (_encoder != null)
        {
            try { _encoder.Flush(); } catch (Exception ex) { Log.Warn("Encoder flush: " + ex.Message); }
            Interlocked.Add(ref _stoppedEncoderDropped, _encoder.FramesDropped);
        }
        Hub.EndOfStream();
        _encoder?.Dispose();
        _encoder = null;
        Audio.Dispose();
        foreach (var a in _audioEncoders) a.Dispose();
        _source?.Dispose();
        _webcamTexture.Dispose();
        _comp.Dispose();
        if (encIdle) D3D.Dispose();
        Log.Info("Pipeline stopped");
    }

    /// <summary>Stream infos stay valid after Dispose (owned copies) until the pipeline object is collected; release explicitly.</summary>
    public void ReleaseStreamInfos()
    {
        _videoStream?.Dispose();
        foreach (var s in _audioStreams) s.Dispose();
    }
}
