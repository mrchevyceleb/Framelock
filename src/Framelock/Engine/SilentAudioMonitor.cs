using Framelock.Audio;

namespace Framelock.Engine;

/// <summary>One recorder tick of audio state. Peaks cover the time since the previous tick.</summary>
public readonly record struct AudioMonitorInput(
    double DtSeconds,
    bool IsPaused,
    bool DesktopEnabled, bool DesktopMuted, bool DesktopCapturing,
    bool MicEnabled, bool MicMuted, bool MicPushToTalk, bool MicUnavailable, bool MicVoiceProcessing,
    string MicName, string MicMuteHotkey, string PushToTalkKey,
    AudioWindowPeaks Peaks);

/// <summary>A one-time warning, raised on the tick a threshold is crossed.</summary>
public sealed record AudioWarningEvent(string Title, string Message, bool OfferUnmuteMic);

/// <summary>What the HUD shows. <see cref="Warning"/> is set only on the tick that should raise a notification.</summary>
public readonly record struct AudioAlertState(string BadgeText, string BadgeTooltip, bool IsSevere, bool CanUnmuteMic, AudioWarningEvent? Warning)
{
    public static AudioAlertState None => new("", "", true, false, null);
}

/// <summary>
/// Catches recordings that are quietly losing their sound: every source off or muted, nothing audible since the start,
/// or a mic sending digital silence (hardware mute switch or Windows mute). Pure logic, no WPF and no audio devices.
/// </summary>
public sealed class SilentAudioMonitor
{
    public const float AudibleThreshold = 0.0018f;          // about -55 dBFS
    public const float HardwareSilenceThreshold = 0.00002f; // about -94 dBFS: below the noise floor of any live mic
    public const double AllDisabledWarnSeconds = 2.0;
    public const double NoAudioWarnSeconds = 6.0;
    public const double HardwareSilentMicWarnSeconds = 6.0;

    private bool _everHeardMixAudio, _wasMicMuted;
    private double _allOffSeconds, _noAudioSeconds, _hwSilentMicSeconds;
    private bool _warnedAllOff, _warnedNoAudio, _warnedHwSilentMic;

    public void Reset()
    {
        _everHeardMixAudio = _wasMicMuted = false;
        _allOffSeconds = _noAudioSeconds = _hwSilentMicSeconds = 0;
        _warnedAllOff = _warnedNoAudio = _warnedHwSilentMic = false;
    }

    public AudioAlertState Update(in AudioMonitorInput i)
    {
        bool desktopActive = i.DesktopEnabled && !i.DesktopMuted && i.DesktopCapturing;
        bool micUnavailable = i.MicEnabled && i.MicUnavailable;
        bool micActive = i.MicEnabled && !i.MicMuted && !i.MicUnavailable;
        bool micMuted = i.MicEnabled && i.MicMuted;
        bool allOff = !desktopActive && !micActive;
        // Unmuting gives a fresh 6 s silence window, even when desktop audio is on and quiet.
        if (_wasMicMuted && !micMuted && !_everHeardMixAudio) { _noAudioSeconds = 0; _warnedNoAudio = false; }
        _wasMicMuted = micMuted;
        // Push-to-talk and voice processing both send true silence by design, so they can't reveal a muted mic.
        bool watchMicSignal = i.MicEnabled && !i.MicMuted && !i.MicPushToTalk && !i.MicUnavailable && !i.MicVoiceProcessing;
        string mic = string.IsNullOrWhiteSpace(i.MicName) ? "your microphone" : i.MicName;
        AudioWarningEvent? warning = null;

        if (!i.IsPaused)
        {
            double dt = Math.Max(0, i.DtSeconds);

            // Case 1: nothing can make a sound. Skip when mic is unavailable (NO MIC and MicFailed already cover it).
            if (allOff)
            {
                _noAudioSeconds = 0;
                _warnedNoAudio = false;
                if (micUnavailable) { _allOffSeconds = 0; _warnedAllOff = false; }
                else
                {
                    _allOffSeconds += dt;
                    if (_allOffSeconds >= AllDisabledWarnSeconds && !_warnedAllOff)
                    {
                        _warnedAllOff = true;
                        string why = !i.DesktopEnabled ? "Your microphone is muted and system audio is off. Unmute to record sound."
                            : i.DesktopMuted ? "Your microphone and system audio are both muted. Unmute to record sound."
                            : "Your microphone is muted and system audio is unavailable. Unmute to record sound.";
                        warning = micMuted
                            ? new AudioWarningEvent("Recording has no audio", why, true)
                            : new AudioWarningEvent("Recording has no audio", "Both microphone and system audio are turned off or muted. This recording currently has no sound.", false);
                    }
                }
            }
            else
            {
                _allOffSeconds = 0;
                _warnedAllOff = false;

                // Case 2: nothing audible since the recording started (only while at least one source can make sound).
                if (!_everHeardMixAudio)
                {
                    if (Math.Max(i.Peaks.DesktopPeak, i.Peaks.MicPeak) >= AudibleThreshold) { _everHeardMixAudio = true; _noAudioSeconds = 0; }
                    else
                    {
                        _noAudioSeconds += dt;
                        if (_noAudioSeconds >= NoAudioWarnSeconds && !_warnedNoAudio)
                        {
                            _warnedNoAudio = true;
                            warning = NoAudioWarning(i, mic, desktopActive);
                        }
                    }
                }
            }

            // Case 3: the mic delivers digital silence (hardware mute switch, Windows mute, dead input).
            if (watchMicSignal)
            {
                if (i.Peaks.MicRawPeak >= HardwareSilenceThreshold) { _hwSilentMicSeconds = 0; _warnedHwSilentMic = false; }
                else
                {
                    _hwSilentMicSeconds += dt;
                    // Only toast MIC SILENT once Case 2 (NO AUDIO) isn't already covering the exact same silence.
                    bool noAudioActive = !_everHeardMixAudio && _noAudioSeconds >= NoAudioWarnSeconds;
                    if (_hwSilentMicSeconds >= HardwareSilentMicWarnSeconds && !_warnedHwSilentMic && warning == null && !noAudioActive)
                    {
                        _warnedHwSilentMic = true;
                        warning = new AudioWarningEvent("Microphone is silent",
                            $"No signal is coming from {mic}. Check the mute button on your mic or Windows sound settings.", false);
                    }
                }
            }
            else { _hwSilentMicSeconds = 0; _warnedHwSilentMic = false; }
        }

        // Badge, most serious first. Paused ticks keep the timers, so the badge holds while mute changes still show live.
        if (i.MicEnabled && i.MicUnavailable)
            return new("NO MIC", "Microphone unavailable: your voice is not being recorded. Click to open Audio settings.", true, false, warning);
        if (allOff)
        {
            string tip = micMuted
                ? (!i.DesktopEnabled ? "Your mic is muted and system audio is off. Click to unmute."
                    : i.DesktopMuted ? "Your mic and system audio are both muted. Click to unmute."
                    : "Your mic is muted and system audio is unavailable. Click to unmute.")
                : "Microphone and system audio are off or muted. Click to open Audio settings.";
            return new("NO AUDIO", tip, true, micMuted, warning);
        }
        if (!_everHeardMixAudio && _noAudioSeconds >= NoAudioWarnSeconds)
            return new("NO AUDIO", micMuted ? "No sound since recording started and your mic is muted. Click to unmute."
                : "No sound detected since recording started. Click to open Audio settings.", true, micMuted, warning);
        if (watchMicSignal && _hwSilentMicSeconds >= HardwareSilentMicWarnSeconds)
            return new("MIC SILENT", $"No signal from {mic}. Check its mute button or Windows sound settings. Click to open Audio settings.", true, false, warning);
        if (micMuted)
        {
            string hk = HasHotkey(i.MicMuteHotkey) ? $" ({i.MicMuteHotkey})" : "";
            return new("MIC MUTED", $"Microphone is muted. Click to unmute{hk}.", false, true, warning);
        }
        return AudioAlertState.None with { Warning = warning };
    }

    private static bool HasHotkey(string? text) => !string.IsNullOrWhiteSpace(text) && !string.Equals(text, "None", StringComparison.OrdinalIgnoreCase);

    private static AudioWarningEvent NoAudioWarning(in AudioMonitorInput i, string mic, bool desktopActive)
    {
        const string title = "No audio coming through";
        if (i.MicEnabled && i.MicMuted)
        {
            string how = HasHotkey(i.MicMuteHotkey) ? $"Click Unmute or press {i.MicMuteHotkey}." : "Click Unmute to record your voice.";
            return new(title, $"No system audio is playing and your microphone is muted. {how}", true);
        }
        if (i.MicEnabled && i.MicUnavailable)
            return new(title, "No system audio is playing and your microphone is unavailable.", false);
        if (i.MicEnabled && i.MicPushToTalk)
        {
            string ptt = HasHotkey(i.PushToTalkKey) ? $" ({i.PushToTalkKey})" : "";
            return new(title, $"No audio detected yet. Push-to-talk{ptt} is on and system audio is silent.", false);
        }
        if (i.MicEnabled)
            return new(title, desktopActive
                ? $"No sound detected from {mic} or system audio. Check your mic mute switch or input device."
                : $"No sound detected from {mic}. Check your mic mute switch or input device.", false);
        return new(title, "No system audio detected. Check your playback device or audio source.", false);
    }

    // ------------------------------------------------------------------ self checks (--audiocheck and --selftest)

    /// <summary>Replays fourteen recording scenarios tick by tick. Returns 0 when all pass, 1 otherwise.</summary>
    public static int RunSelfChecks(Action<string> say)
    {
        const float Loud = 0.2f, RoomNoise = 0.0004f, Zero = 0f;
        var healthy = new AudioMonitorInput(0.25, false, true, false, true, true, false, false, false, false,
            "Test Mic", "Ctrl+Alt+F7", "CapsLock", new AudioWindowPeaks(Loud, Loud, Loud));
        static AudioWindowPeaks P(float desktop, float mic, float raw) => new(desktop, mic, raw);
        int failures = 0;

        void Check(string name, bool pass, string detail)
        {
            say($"{(pass ? "PASS" : "FAIL")} {name}: {detail}");
            if (!pass) failures++;
        }

        // Runs one phase and returns every warning raised plus the last state.
        static (List<AudioWarningEvent> Warnings, AudioAlertState Last, double FirstAt) Run(SilentAudioMonitor m, AudioMonitorInput input, double seconds)
        {
            var warnings = new List<AudioWarningEvent>();
            var last = AudioAlertState.None;
            double first = -1;
            for (double t = 0; t < seconds - 1e-9; t += input.DtSeconds)
            {
                last = m.Update(input);
                if (last.Warning is { } w) { warnings.Add(w); if (first < 0) first = t + input.DtSeconds; }
            }
            return (warnings, last, first);
        }

        string Show(AudioAlertState s, List<AudioWarningEvent> w) =>
            $"badge '{s.BadgeText}' severe={s.IsSevere} unmute={s.CanUnmuteMic}, warnings [{string.Join("; ", w.Select(x => x.Title))}]";

        // 1. Healthy recording: sound on both tracks, no badge and no warning.
        var m = new SilentAudioMonitor();
        var r = Run(m, healthy, 30);
        Check("1 healthy", r.Warnings.Count == 0 && r.Last.BadgeText == "", Show(r.Last, r.Warnings));

        // 2. Mic and system audio both off: NO AUDIO at once, one warning at 2 s.
        m = new();
        r = Run(m, healthy with { DesktopEnabled = false, MicEnabled = false, Peaks = P(Zero, Zero, Zero) }, 10);
        Check("2 all off", r.Warnings.Count == 1 && r.Warnings[0].Title == "Recording has no audio" && Math.Abs(r.FirstAt - 2.0) < 0.01
                           && r.Last.BadgeText == "NO AUDIO" && r.Last.IsSevere && !r.Last.CanUnmuteMic, Show(r.Last, r.Warnings) + $" at {r.FirstAt:F2}s");

        // 3. Mic muted in Framelock and system audio off: warning offers Unmute.
        m = new();
        r = Run(m, healthy with { DesktopEnabled = false, MicMuted = true, Peaks = P(Zero, Zero, RoomNoise) }, 10);
        Check("3 muted, desktop off", r.Warnings.Count == 1 && r.Warnings[0].OfferUnmuteMic && r.Last.CanUnmuteMic && r.Last.BadgeText == "NO AUDIO", Show(r.Last, r.Warnings));

        // 4. Live mic in a quiet room, no system sound: NO AUDIO at 6 s, not MIC SILENT. Pausing first must not count.
        m = new();
        var quiet = healthy with { Peaks = P(Zero, RoomNoise, RoomNoise) };
        var paused = Run(m, quiet with { IsPaused = true }, 10);
        r = Run(m, quiet, 10);
        Check("4 silent start", paused.Warnings.Count == 0 && r.Warnings.Count == 1 && r.Warnings[0].Title == "No audio coming through"
                                && Math.Abs(r.FirstAt - 6.0) < 0.01 && r.Last.BadgeText == "NO AUDIO", Show(r.Last, r.Warnings) + $" at {r.FirstAt:F2}s");

        // 5. Sound arrives after the warning: the badge clears on the next tick.
        r = Run(m, healthy, 0.25);
        Check("5 sound clears", r.Last.BadgeText == "" && r.Warnings.Count == 0, Show(r.Last, r.Warnings));

        // 6. Hardware-muted mic while a game plays: MIC SILENT at 6 s.
        m = new();
        r = Run(m, healthy with { Peaks = P(Loud, Zero, Zero) }, 10);
        Check("6 hardware mute at start", r.Warnings.Count == 1 && r.Warnings[0].Title == "Microphone is silent" && r.Last.BadgeText == "MIC SILENT"
                                          && Math.Abs(r.FirstAt - 6.0) < 0.01, Show(r.Last, r.Warnings) + $" at {r.FirstAt:F2}s");

        // 7. Talking, then the mute button gets bumped, fixed, and bumped again: two warnings, the badge clears in between.
        m = new();
        Run(m, healthy, 5);
        var bump1 = Run(m, healthy with { Peaks = P(Loud, Zero, Zero) }, 8);
        var fixedUp = Run(m, healthy, 2);
        var bump2 = Run(m, healthy with { Peaks = P(Loud, Zero, Zero) }, 8);
        Check("7 hardware mute mid-recording", bump1.Warnings.Count == 1 && fixedUp.Last.BadgeText == "" && bump2.Warnings.Count == 1
                                               && bump2.Last.BadgeText == "MIC SILENT", $"{bump1.Warnings.Count} + {bump2.Warnings.Count} warnings, between '{fixedUp.Last.BadgeText}'");

        // 8. Mic muted in Framelock with system audio playing: amber MIC MUTED, no notification.
        m = new();
        r = Run(m, healthy with { MicMuted = true, Peaks = P(Loud, Zero, RoomNoise) }, 20);
        Check("8 mic muted, desktop live", r.Warnings.Count == 0 && r.Last.BadgeText == "MIC MUTED" && !r.Last.IsSevere && r.Last.CanUnmuteMic, Show(r.Last, r.Warnings));

        // 9. Mic unavailable: NO MIC outranks everything.
        m = new();
        r = Run(m, healthy with { MicUnavailable = true, Peaks = P(Loud, Zero, Zero) }, 10);
        Check("9 mic unavailable", r.Last.BadgeText == "NO MIC" && r.Last.IsSevere && r.Warnings.Count == 0, Show(r.Last, r.Warnings));

        // 10. A long pause in talking after sound was heard: room noise keeps the mic proven live, so no alarms.
        m = new();
        Run(m, healthy, 3);
        r = Run(m, healthy with { Peaks = P(Zero, RoomNoise * 0.5f, RoomNoise) }, 60);
        Check("10 quiet stretch", r.Warnings.Count == 0 && r.Last.BadgeText == "", Show(r.Last, r.Warnings));

        // 11. Unmuting after all-off gives a fresh 6 s window instead of firing NO AUDIO right away.
        m = new();
        var off = Run(m, healthy with { DesktopEnabled = false, MicMuted = true, Peaks = P(Zero, Zero, RoomNoise) }, 7);
        var grace = Run(m, healthy with { DesktopEnabled = false, MicMuted = false, Peaks = P(Zero, RoomNoise, RoomNoise) }, 5);
        var late = Run(m, healthy with { DesktopEnabled = false, MicMuted = false, Peaks = P(Zero, RoomNoise, RoomNoise) }, 2);
        Check("11 unmute fresh grace", off.Warnings.Count == 1 && grace.Warnings.Count == 0 && grace.Last.BadgeText == ""
            && late.Warnings.Count == 1 && late.Warnings[0].Title == "No audio coming through",
            $"off={off.Warnings.Count} grace={grace.Warnings.Count}('{grace.Last.BadgeText}') late={late.Warnings.Count}");

        // 12. Silent desktop + hardware-muted mic: NO AUDIO at 6 s, then desktop sound arrives -> MIC SILENT toast fires.
        m = new();
        var bothSilent = Run(m, healthy with { Peaks = P(Zero, Zero, Zero) }, 8);
        var desktopStarts = Run(m, healthy with { Peaks = P(Loud, Zero, Zero) }, 1);
        Check("12 silent desktop then hw-muted mic", bothSilent.Warnings.Count == 1 && bothSilent.Warnings[0].Title == "No audio coming through"
            && desktopStarts.Warnings.Count == 1 && desktopStarts.Warnings[0].Title == "Microphone is silent"
            && desktopStarts.Last.BadgeText == "MIC SILENT",
            $"both={bothSilent.Warnings.Count} desktopStarts={desktopStarts.Warnings.Count}('{desktopStarts.Last.BadgeText}')");

        // 13. Unmuting while desktop is capturing and silent resets the 6 s silence grace window.
        m = new();
        Run(m, healthy with { MicMuted = true, Peaks = P(Zero, Zero, RoomNoise) }, 5.5);
        var unmutedGrace = Run(m, healthy with { MicMuted = false, Peaks = P(Zero, RoomNoise, RoomNoise) }, 5.0);
        var unmutedLate = Run(m, healthy with { MicMuted = false, Peaks = P(Zero, RoomNoise, RoomNoise) }, 2.0);
        Check("13 unmute grace with silent desktop", unmutedGrace.Warnings.Count == 0 && unmutedGrace.Last.BadgeText == ""
            && unmutedLate.Warnings.Count == 1 && unmutedLate.Warnings[0].Title == "No audio coming through",
            $"grace={unmutedGrace.Warnings.Count}('{unmutedGrace.Last.BadgeText}') late={unmutedLate.Warnings.Count}");

        // 14. Mic unavailable while desktop audio is off: NO MIC badge, no misleading "turned off or muted" toast.
        m = new();
        r = Run(m, healthy with { DesktopEnabled = false, MicMuted = true, MicUnavailable = true, Peaks = P(Zero, Zero, Zero) }, 10);
        Check("14 mic unavailable, desktop off", r.Last.BadgeText == "NO MIC" && !r.Last.CanUnmuteMic && r.Warnings.Count == 0, Show(r.Last, r.Warnings));

        say(failures == 0 ? "Audio warning checks passed" : $"Audio warning checks: {failures} failed");
        return failures == 0 ? 0 : 1;
    }
}
