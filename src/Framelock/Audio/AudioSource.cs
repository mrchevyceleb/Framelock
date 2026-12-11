using System.Diagnostics;
using Framelock.Core;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace Framelock.Audio;

public enum AudioSourceKind { DeviceLoopback, ProcessLoopback, Microphone }

public sealed record AudioSourceSpec(AudioSourceKind Kind, string? DeviceId, uint ProcessId, bool ExcludeProcess, bool VoiceProcessing, string Label, string? DeviceName = null);

/// <summary>
/// One WASAPI capture stream placed on the pipeline timeline. Packet positions come from WASAPI's QPC timestamps with
/// continuous-write smoothing and sub-millisecond drift correction, so long recordings stay in sync with the video.
/// </summary>
public sealed class AudioSource : IDisposable
{
    private static readonly long Freq = Stopwatch.Frequency;
    private readonly WasapiRecorder _recorder;
    private readonly SampleConverter _converter;
    private readonly long _t0Ticks;
    private readonly long _t0Hns;
    private float[] _conv = new float[8192];
    private bool _hasPos;
    private long _pos;
    private double _errAvg;
    private float _lastL, _lastR;
    private volatile bool _disposing;
    private readonly TaskCompletionSource<Exception?> _started = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public AudioSourceSpec Spec { get; }
    public TimelineBuffer Buffer { get; } = new();
    public string? DeviceId { get; }
    public string DeviceName { get; }
    public volatile bool Failed;
    public string? FailReason { get; private set; }
    /// <summary>Extra delay in samples (mic sync offset). Can change live.</summary>
    public volatile int OffsetSamples;

    private AudioSource(AudioSourceSpec spec, WasapiRecorder rec, long t0Ticks)
    {
        Spec = spec;
        _recorder = rec;
        _t0Ticks = t0Ticks;
        _t0Hns = (long)((Int128)t0Ticks * 10_000_000 / Freq);
        _converter = new SampleConverter(rec.WaveFormat);
        DeviceId = rec.DeviceId;
        DeviceName = rec.DeviceFriendlyName ?? spec.Label;
        rec.DataAvailable += OnData;
        rec.RecordingStopped += (_, e) =>
        {
            if (!_disposing)
            {
                Failed = true;
                FailReason = e.Exception?.Message ?? "Device disconnected";
                _started.TrySetResult(e.Exception ?? new InvalidOperationException(FailReason));
                Log.Warn($"Audio source '{spec.Label}' stopped: {FailReason}");
            }
        };
        Buffer.SkipTo(NowSamples() - 4800);
    }

    public static async Task<AudioSource> CreateAsync(AudioSourceSpec spec, long t0Ticks)
    {
        var format = WaveFormat.CreateIeeeFloatWaveFormat(48000, 2);
        if (spec.Kind == AudioSourceKind.Microphone) return await OpenMicrophoneAsync(spec, format, t0Ticks);

        WasapiRecorder rec;
        if (spec.Kind == AudioSourceKind.ProcessLoopback)
        {
            var mode = spec.ExcludeProcess ? ProcessLoopbackMode.ExcludeTargetProcessTree : ProcessLoopbackMode.IncludeTargetProcessTree;
            try { rec = await new WasapiRecorderBuilder().WithProcessLoopback(spec.ProcessId, mode).WithFormat(format).WithSharedMode().BuildAsync(); }
            catch (Exception ex)
            {
                Log.Debug($"Float process loopback failed ({ex.Message}); retrying with 16-bit PCM");
                rec = await new WasapiRecorderBuilder().WithProcessLoopback(spec.ProcessId, mode).WithFormat(new WaveFormat(48000, 16, 2)).WithSharedMode().BuildAsync();
            }
        }
        else
        {
            using var en = new MMDeviceEnumerator();
            var dev = spec.DeviceId != null ? en.GetDevice(spec.DeviceId) : en.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            rec = new WasapiRecorderBuilder().WithDevice(dev).WithLoopbackCapture().WithSharedMode().WithFormat(format).Build();
        }
        return StartSource(spec, rec, t0Ticks);
    }

    private static AudioSource StartSource(AudioSourceSpec spec, WasapiRecorder rec, long t0Ticks)
    {
        AudioSource? src = null;
        try { src = new AudioSource(spec, rec, t0Ticks); rec.StartRecording(); }
        catch { if (src != null) src.Dispose(); else rec.Dispose(); throw; }
        Log.Info($"Audio source started: {spec.Label} [{src.DeviceName}] {rec.WaveFormat}");
        return src;
    }

    /// <summary>Opens the saved mic, falling back to the same mic by name, then the default mic, then any active mic.</summary>
    private static async Task<AudioSource> OpenMicrophoneAsync(AudioSourceSpec spec, WaveFormat format, long t0Ticks)
    {
        var ordered = new List<string>();
        using (var en = new MMDeviceEnumerator())
        {
            var byId = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            using (var endpoints = en.EnumerateAudioEndPoints(DataFlow.Capture, DeviceState.Active))
                foreach (var d in endpoints) using (d) byId[d.ID] = d.FriendlyName;
            if (byId.Count == 0) throw new InvalidOperationException("No active microphone found. Connect a mic or turn off Microphone in Audio.");
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            void Push(string? id) { if (id != null && byId.ContainsKey(id) && seen.Add(id)) ordered.Add(id); }
            if (!string.IsNullOrEmpty(spec.DeviceId))
            {
                Push(spec.DeviceId);
                var name = spec.DeviceName;
                if (string.IsNullOrEmpty(name)) { try { using var old = en.GetDevice(spec.DeviceId); name = old.FriendlyName; } catch { } }
                if (!string.IsNullOrEmpty(name)) Push(byId.FirstOrDefault(kv => string.Equals(kv.Value, name, StringComparison.OrdinalIgnoreCase)).Key);
            }
            var role = spec.VoiceProcessing ? Role.Communications : Role.Console;
            if (en.TryGetDefaultAudioEndpoint(DataFlow.Capture, role, out var def)) using (def) Push(def.ID);
            if (role != Role.Console && en.TryGetDefaultAudioEndpoint(DataFlow.Capture, Role.Console, out var cdef)) using (cdef) Push(cdef.ID);
            foreach (var id in byId.Keys) Push(id);
        }
        Exception? last = null;
        foreach (var id in ordered)
        {
            try
            {
                AudioSource src;
                using (var en = new MMDeviceEnumerator())
                using (var dev = en.GetDevice(id))
                {
                    var b = new WasapiRecorderBuilder().WithDevice(dev).WithSharedMode().WithFormat(format);
                    src = StartSource(spec, (spec.VoiceProcessing ? b.WithCommunicationsMode() : b).Build(), t0Ticks);
                }
                var err = await Task.WhenAny(src._started.Task, Task.Delay(1500)) == src._started.Task ? await src._started.Task : new TimeoutException("Microphone produced no audio packets.");
                if (err != null) { src.Dispose(); throw err; }
                if (spec.DeviceId != null && !string.Equals(id, spec.DeviceId, StringComparison.OrdinalIgnoreCase))
                    Log.Info($"Microphone fallback: saved device unavailable, switched to [{src.DeviceName}]");
                return src;
            }
            catch (Exception ex) { last = ex; }
        }
        if (last is UnauthorizedAccessException or System.Runtime.InteropServices.COMException { HResult: unchecked((int)0x80070005) })
            throw new InvalidOperationException("Microphone access is blocked. Enable microphone access for desktop apps in Windows Settings → Privacy & security → Microphone.", last);
        throw last!;
    }

    private long NowSamples() => (long)((Int128)(Stopwatch.GetTimestamp() - _t0Ticks) * 48000 / Freq);

    private void OnData(ReadOnlySpan<byte> buffer, AudioClientBufferFlags flags, long devicePosition, long qpcPosition)
    {
        _started.TrySetResult(null);
        try
        {
            bool silent = (flags & AudioClientBufferFlags.Silent) != 0;
            int frames = _converter.Convert(buffer, silent, ref _conv);
            if (frames <= 0) return;

            // Where does this packet belong? WASAPI stamps the first frame's capture time (100 ns QPC units).
            long now = NowSamples();
            long arrival = now - frames;
            long measured = qpcPosition > 0 ? (qpcPosition - _t0Hns) * 48 / 10_000 : arrival;
            if (Math.Abs(measured - arrival) > 24_000) measured = arrival; // bogus timestamp: trust arrival time

            if (!_hasPos || (flags & AudioClientBufferFlags.DataDiscontinuity) != 0)
            {
                _pos = measured;
                _hasPos = true;
                _errAvg = 0;
            }
            else
            {
                long err = measured - _pos;
                if (Math.Abs(err) > 2400) // >50 ms: stream restarted / loopback resumed after silence
                {
                    _pos = measured;
                    _errAvg = 0;
                }
                else
                {
                    // Clock drift: nudge by single samples (inaudible) to track the QPC timeline.
                    _errAvg = _errAvg * 0.97 + err * 0.03;
                    if (_errAvg > 48)
                    {
                        Span<float> dup = stackalloc float[] { _lastL, _lastR };
                        Buffer.Write(_pos + OffsetSamples, dup);
                        _pos++;
                        _errAvg -= 1;
                    }
                    else if (_errAvg < -48)
                    {
                        _pos--;
                        _errAvg += 1;
                    }
                }
            }

            var span = new ReadOnlySpan<float>(_conv, 0, frames * 2);
            Buffer.Write(_pos + OffsetSamples, span);
            _pos += frames;
            _lastL = _conv[frames * 2 - 2];
            _lastR = _conv[frames * 2 - 1];
        }
        catch (Exception ex)
        {
            Log.Error($"Audio capture callback ({Spec.Label})", ex);
        }
    }

    public void Dispose()
    {
        _disposing = true;
        try { _recorder.StopRecording(); } catch { }
        try { _recorder.Dispose(); } catch { }
    }
}

public sealed record AudioDevice(string Id, string Name, bool IsDefault)
{
    public override string ToString() => IsDefault ? $"{Name} (default)" : Name;
}

public static class AudioDevices
{
    public static List<AudioDevice> Get(DataFlow flow)
    {
        var list = new List<AudioDevice>();
        try
        {
            using var en = new MMDeviceEnumerator();
            string? def = null;
            if (en.TryGetDefaultAudioEndpoint(flow, flow == DataFlow.Render ? Role.Multimedia : Role.Console, out var d)) def = d.ID;
            foreach (var dev in en.EnumerateAudioEndPoints(flow, DeviceState.Active))
                list.Add(new AudioDevice(dev.ID, dev.FriendlyName, dev.ID == def));
        }
        catch (Exception ex) { Log.Warn("Audio device enumeration failed: " + ex.Message); }
        return list.OrderByDescending(x => x.IsDefault).ThenBy(x => x.Name).ToList();
    }
}
