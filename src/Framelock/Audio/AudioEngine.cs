using System.Diagnostics;
using System.Windows.Input;
using Framelock.Core;
using Framelock.Encoding;

namespace Framelock.Audio;

/// <summary>Loudest sample per source since the last read: after gain, gate and mute, plus the raw mic before any of them.</summary>
public readonly record struct AudioWindowPeaks(float DesktopPeak, float MicPeak, float MicRawPeak);

/// <summary>
/// Mixes desktop + microphone on the pipeline timeline into 1024-sample blocks, ~120 ms behind real time so late WASAPI
/// packets still land in place. Feeds the AAC encoders: track 1 = mix, and optionally 2 = desktop only, 3 = mic only.
/// Volumes, mute, noise gate and push-to-talk apply live.
/// </summary>
public sealed class AudioEngine : IDisposable
{
    private const int Block = 1024;
    private const int MarginSamples = 48000 * 120 / 1000;
    private static readonly long Freq = Stopwatch.Frequency;

    private readonly long _t0;
    private readonly AppSettings _settings;
    private readonly AudioEncoder _mixEncoder;
    private readonly AudioEncoder? _desktopEncoder, _micEncoder;
    private readonly Thread _thread;
    private volatile bool _stop;

    private AudioSource? _desktop, _mic;
    private AudioSourceSpec? _desktopSpec, _micSpec, _desktopTarget, _micTarget;
    private bool _desktopApplying, _micApplying;
    private readonly object _srcLock = new();
    private long _nextRetry;
    private int _applyVersion;
    private Task _applyTask = Task.CompletedTask;
    private string? _droppedMic;

    private long _pos;
    private readonly float[] _d = new float[Block * 2], _m = new float[Block * 2], _mix = new float[Block * 2];
    private float _desktopGain = 1, _micGain = 1, _gateGain = 1;
    private int _gateHold;
    private string? _pttKeyText;
    private int _pttVk;
    private readonly object _peakLock = new();
    private float _winDesktopPeak, _winMicPeak, _winMicRawPeak;

    /// <summary>Post-gain peak levels 0..1 with a short decay, for UI meters.</summary>
    public float DesktopLevel { get; private set; }
    public float MicLevel { get; private set; }
    public bool MicGateOpen { get; private set; } = true;
    public bool PushToTalkActive { get; private set; }
    public string DesktopStatus { get; private set; } = "Off";
    public string MicStatus { get; private set; } = "Off";
    public string? MicError { get; private set; }
    public bool IsMicCapturing { get { lock (_srcLock) return _mic is { Failed: false }; } }
    public bool MicUnavailable { get { lock (_srcLock) return _micSpec != null && (_mic == null || _mic.Failed); } }
    public bool IsDesktopCapturing { get { lock (_srcLock) return _desktop is { Failed: false }; } }
    public bool DesktopUnavailable { get { lock (_srcLock) return _desktopSpec != null && (_desktop == null || _desktop.Failed); } }
    public long PositionSamples => Interlocked.Read(ref _pos);

    public event Action<string, string, string?>? MicResolved;
    public event Action<string>? MicFailed;

    public AudioEngine(long t0Ticks, AppSettings settings, AudioEncoder mix, AudioEncoder? desktop, AudioEncoder? mic)
    {
        _t0 = t0Ticks;
        _settings = settings;
        _mixEncoder = mix;
        _desktopEncoder = desktop;
        _micEncoder = mic;
        _pos = NowSamples() - MarginSamples;
        _thread = new Thread(Run) { Name = "Framelock audio mixer", IsBackground = true, Priority = ThreadPriority.Highest };
        _thread.Start();
    }

    private long NowSamples() => (long)((Int128)(Stopwatch.GetTimestamp() - _t0) * 48000 / Freq);

    /// <summary>Switches the capture sources (null = off). Unchanged or already-opening specs keep their stream.</summary>
    public void Apply(AudioSourceSpec? desktop, AudioSourceSpec? mic)
    {
        (bool needDesktop, bool needMic, int version, TaskCompletionSource done)? job;
        lock (_srcLock) job = BeginApplyLocked(desktop, mic);
        if (job is { } j) _ = Task.Run(() => ApplyAsync(desktop, mic, j.needDesktop, j.needMic, j.version, j.done));
    }

    private (bool needDesktop, bool needMic, int version, TaskCompletionSource done)? BeginApplyLocked(AudioSourceSpec? desktop, AudioSourceSpec? mic)
    {
        if (_stop) return null;
        bool sameDesktop = desktop == _desktopTarget && (desktop == null || _desktop is { Failed: false } || _desktopApplying);
        bool sameMic = mic == _micTarget && (mic == null || _mic is { Failed: false } || _micApplying);
        if (sameDesktop && sameMic) return null;
        _desktopTarget = desktop;
        _micTarget = mic;
        bool needDesktop = desktop != _desktopSpec || (desktop != null && (_desktop == null || _desktop.Failed));
        bool needMic = mic != _micSpec || (mic != null && (_mic == null || _mic.Failed));
        _desktopApplying = needDesktop;
        _micApplying = needMic;
        int version = Interlocked.Increment(ref _applyVersion);
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Volatile.Write(ref _applyTask, done.Task);
        return (needDesktop, needMic, version, done);
    }

    /// <summary>Waits for any pending audio switch and returns whether the microphone is capturing.</summary>
    public async Task<bool> EnsureMicReadyAsync()
    {
        Task t;
        do { t = Volatile.Read(ref _applyTask); await t; } while (!ReferenceEquals(t, Volatile.Read(ref _applyTask)));
        return IsMicCapturing;
    }

    private async Task ApplyAsync(AudioSourceSpec? desktop, AudioSourceSpec? mic, bool needDesktop, bool needMic, int version, TaskCompletionSource done)
    {
        try
        {
            if (needDesktop)
            {
                var (created, _) = desktop == null ? (null, null) : await TryCreate(desktop);
                AudioSource? old = null;
                bool stale;
                lock (_srcLock)
                {
                    stale = _stop || version != _applyVersion;
                    if (!stale)
                    {
                        old = _desktop;
                        _desktop = created;
                        _desktopSpec = desktop;
                        _desktopApplying = false;
                        DesktopStatus = desktop == null ? "Off" : created == null ? "Unavailable" : created.DeviceName;
                    }
                }
                if (stale) { created?.Dispose(); return; }
                old?.Dispose();
            }
            if (!needMic || _stop || Volatile.Read(ref _applyVersion) != version) return;
            var (micSrc, error) = mic == null ? (null, null) : await TryCreate(mic);
            var resolved = mic != null && micSrc != null && mic.DeviceId != null ? mic with { DeviceId = micSrc.DeviceId, DeviceName = micSrc.DeviceName } : mic;
            AudioSource? oldMic = null;
            bool micStale;
            (string Id, string Name, string? DroppedFrom)? resolvedEvent = null;
            string? failedEvent = null;
            lock (_srcLock)
            {
                micStale = _stop || version != _applyVersion;
                if (!micStale)
                {
                    oldMic = _mic;
                    _mic = micSrc;
                    _micSpec = resolved;
                    _micTarget = resolved;
                    _micApplying = false;
                    if (oldMic is { Failed: true }) _droppedMic = oldMic.DeviceName;
                    if (mic == null) { MicStatus = "Off"; MicError = _droppedMic = null; }
                    else if (micSrc != null)
                    {
                        MicStatus = micSrc.DeviceName;
                        MicError = null;
                        var droppedFrom = _droppedMic; _droppedMic = null;
                        bool changed = mic.DeviceId != null && micSrc.DeviceId != null && (!string.Equals(micSrc.DeviceId, mic.DeviceId, StringComparison.Ordinal) || micSrc.DeviceName != mic.DeviceName);
                        if (changed || droppedFrom != null) resolvedEvent = (micSrc.DeviceId ?? "", micSrc.DeviceName, droppedFrom);
                    }
                    else
                    {
                        MicStatus = "Mic unavailable";
                        var msg = error ?? "Microphone unavailable.";
                        if (MicError != msg) { MicError = msg; failedEvent = msg; }
                    }
                }
            }
            if (micStale) { micSrc?.Dispose(); return; }
            oldMic?.Dispose();
            if (resolvedEvent is { } ev) MicResolved?.Invoke(ev.Id, ev.Name, ev.DroppedFrom);
            if (failedEvent != null) MicFailed?.Invoke(failedEvent);
        }
        finally
        {
            lock (_srcLock)
            {
                if (version == _applyVersion) { _desktopApplying = false; _micApplying = false; }
            }
            done.TrySetResult();
        }
    }

    private async Task<(AudioSource? Source, string? Error)> TryCreate(AudioSourceSpec spec)
    {
        try { return (await AudioSource.CreateAsync(spec, _t0), null); }
        catch (Exception ex)
        {
            if (spec.Kind != AudioSourceKind.Microphone || MicError != ex.Message)
                Log.Warn($"Audio source '{spec.Label}' failed to start: {ex.Message}");
            // Game-audio-only capture can fail (old Windows / protected app): fall back to the whole desktop.
            if (spec.Kind == AudioSourceKind.ProcessLoopback)
            {
                try { return (await AudioSource.CreateAsync(spec with { Kind = AudioSourceKind.DeviceLoopback, DeviceId = null, Label = "Desktop audio (fallback)" }, _t0), null); }
                catch (Exception ex2) { Log.Warn("Desktop audio fallback failed: " + ex2.Message); return (null, ex2.Message); }
            }
            return (null, ex.Message);
        }
    }

    private void Run()
    {
        uint taskIndex = 0;
        var mmcss = Native.AvSetMmThreadCharacteristics("Pro Audio", ref taskIndex);
        try
        {
            while (!_stop)
            {
                long limit = NowSamples() - MarginSamples;
                if (limit - _pos > 48000 * 3)
                {
                    Log.Warn($"Audio mixer fell {(limit - _pos) / 48.0:F0} ms behind; skipping ahead");
                    _pos = limit - Block;
                }
                while (!_stop && _pos + Block <= limit)
                {
                    MixBlock();
                    Interlocked.Add(ref _pos, Block);
                }
                RetryFailedSources();
                Thread.Sleep(4);
            }
        }
        catch (Exception ex) { Log.Error("Audio mixer crashed", ex); }
        finally { if (mmcss != IntPtr.Zero) Native.AvRevertMmThreadCharacteristics(mmcss); }
    }

    private void RetryFailedSources()
    {
        AudioSourceSpec? d = null, m = null;
        (bool needDesktop, bool needMic, int version, TaskCompletionSource done)? job = null;
        lock (_srcLock)
        {
            if (_stop || _desktopApplying || _micApplying || !Volatile.Read(ref _applyTask).IsCompleted) return;
            bool urgent = _mic is { Failed: true };
            if (!urgent && Environment.TickCount64 < _nextRetry) return;
            _nextRetry = Environment.TickCount64 + 3000;
            bool desktopBad = _desktopSpec != null && (_desktop == null || _desktop.Failed);
            bool micBad = _micSpec != null && (_mic == null || _mic.Failed);
            if (!desktopBad && !micBad) return;
            d = _desktopSpec; m = _micSpec;
            job = BeginApplyLocked(d, m);
        }
        if (job is { } j) _ = Task.Run(() => ApplyAsync(d, m, j.needDesktop, j.needMic, j.version, j.done));
    }

    private void MixBlock()
    {
        AudioSource? desktop, mic;
        lock (_srcLock) { desktop = _desktop; mic = _mic; }
        var s = _settings;

        if (desktop != null) desktop.Buffer.Read(_pos, _d); else Array.Clear(_d);
        if (mic != null)
        {
            mic.OffsetSamples = s.MicSyncOffsetMs * 48;
            mic.Buffer.Read(_pos, _m);
        }
        else Array.Clear(_m);
        // Before gain, gate and mute: a hardware mute switch delivers digital silence here.
        float micRawPeak = mic != null ? Peak(_m) : 0f;

        // ---- desktop gain (ramped) ----
        float dTarget = s.DesktopAudioEnabled && !s.DesktopMuted ? (float)s.DesktopVolume : 0f;
        float dPeak = ApplyGain(_d, ref _desktopGain, dTarget, 0.002f);

        // ---- mic: gate / push-to-talk / mute ----
        bool pttOk = true;
        if (s.MicPushToTalk)
        {
            if (_pttKeyText != s.PushToTalkKey)
            {
                _pttKeyText = s.PushToTalkKey;
                try { _pttVk = KeyInterop.VirtualKeyFromKey(Hotkey.ParseKey(s.PushToTalkKey)); } catch { _pttVk = 0x14; }
            }
            pttOk = _pttVk != 0 && (Native.GetAsyncKeyState(_pttVk) & 0x8000) != 0;
        }
        PushToTalkActive = s.MicPushToTalk && pttOk;

        if (s.MicNoiseGate)
        {
            double sum = 0;
            for (int i = 0; i < _m.Length; i++) sum += _m[i] * _m[i];
            double db = 10 * Math.Log10(sum / _m.Length + 1e-12);
            if (db > s.MicGateDb) _gateHold = 10; // ~210 ms hold
            else if (_gateHold > 0) _gateHold--;
            MicGateOpen = _gateHold > 0;
        }
        else MicGateOpen = true;

        float mTarget = s.MicEnabled && !s.MicMuted && pttOk ? (float)s.MicVolume : 0f;
        // Gate: fast attack, slower release.
        float gateTarget = MicGateOpen ? 1f : 0f;
        for (int i = 0; i < Block; i++)
        {
            _gateGain += (gateTarget - _gateGain) * (gateTarget > _gateGain ? 0.02f : 0.0015f);
            _m[2 * i] *= _gateGain;
            _m[2 * i + 1] *= _gateGain;
        }
        float mPeak = ApplyGain(_m, ref _micGain, mTarget, 0.003f);

        DesktopLevel = Math.Max(dPeak, DesktopLevel * 0.85f);
        MicLevel = Math.Max(mPeak, MicLevel * 0.85f);
        lock (_peakLock)
        {
            _winDesktopPeak = Math.Max(_winDesktopPeak, dPeak);
            _winMicPeak = Math.Max(_winMicPeak, mPeak);
            _winMicRawPeak = Math.Max(_winMicRawPeak, micRawPeak);
        }

        for (int i = 0; i < _mix.Length; i++) _mix[i] = SoftClip(_d[i] + _m[i]);
        _mixEncoder.Encode(_mix, _pos);
        if (_desktopEncoder != null)
        {
            for (int i = 0; i < _d.Length; i++) _d[i] = SoftClip(_d[i]);
            _desktopEncoder.Encode(_d, _pos);
        }
        if (_micEncoder != null)
        {
            for (int i = 0; i < _m.Length; i++) _m[i] = SoftClip(_m[i]);
            _micEncoder.Encode(_m, _pos);
        }
    }

    /// <summary>Returns the peaks since the previous call and starts a new window.</summary>
    public AudioWindowPeaks TakeWindowPeaks()
    {
        lock (_peakLock)
        {
            var peaks = new AudioWindowPeaks(_winDesktopPeak, _winMicPeak, _winMicRawPeak);
            _winDesktopPeak = _winMicPeak = _winMicRawPeak = 0;
            return peaks;
        }
    }

    private static float Peak(float[] buf)
    {
        float peak = 0;
        foreach (var v in buf) peak = Math.Max(peak, Math.Abs(v));
        return peak;
    }

    private static float ApplyGain(float[] buf, ref float gain, float target, float rate)
    {
        float peak = 0;
        for (int i = 0; i < Block; i++)
        {
            gain += (target - gain) * rate;
            float l = buf[2 * i] * gain, r = buf[2 * i + 1] * gain;
            buf[2 * i] = l;
            buf[2 * i + 1] = r;
            float a = Math.Max(Math.Abs(l), Math.Abs(r));
            if (a > peak) peak = a;
        }
        return peak;
    }

    internal static float SoftClip(float x)
    {
        const float t = 0.9f;
        float a = Math.Abs(x);
        if (a <= t) return x;
        float y = t + (1 - t) * MathF.Tanh((a - t) / (1 - t));
        return x < 0 ? -y : y;
    }

    /// <summary>Stops mixing and flushes the AAC encoders.</summary>
    public void Stop()
    {
        if (_stop) return;
        _stop = true;
        _thread.Join(2000);
        _mixEncoder.Flush();
        _desktopEncoder?.Flush();
        _micEncoder?.Flush();
    }

    public void Dispose()
    {
        Stop();
        AudioSource? oldDesktop, oldMic;
        lock (_srcLock)
        {
            Interlocked.Increment(ref _applyVersion);
            oldDesktop = _desktop;
            oldMic = _mic;
            _desktop = _mic = null;
            _desktopApplying = _micApplying = false;
        }
        oldDesktop?.Dispose();
        oldMic?.Dispose();
    }
}
