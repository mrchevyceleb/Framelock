using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Threading;
using Framelock.Capture;
using Framelock.Core;
using Framelock.Encoding;
using Framelock.Engine;
using Framelock.Graphics;
using Velopack;

namespace Framelock;

public partial class App : Application
{
    private const string MutexName = "Framelock.SingleInstance.v1";
    private const string ActivateEventName = "Framelock.Activate.v1";
    private Mutex? _mutex;
    private EventWaitHandle? _activate;
    private bool _exiting;

    public static SettingsStore Store { get; private set; } = null!;
    public static RecorderController Recorder { get; private set; } = null!;
    public static UpdateService Updates { get; private set; } = null!;

    [STAThread]
    public static void Main()
    {
        // Hooks must run before WPF and the single-instance check. Apply pending updates only
        // after acquiring our mutex below, so launching a second copy cannot stop a recording.
        VelopackApp.Build().SetAutoApplyOnStartup(false).Run();
        var app = new App();
        app.InitializeComponent();
        app.Run();
    }

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        Paths.Ensure();
        Log.Init();
        DispatcherUnhandledException += (_, ex) =>
        {
            Log.Error("UI exception", ex.Exception);
            ex.Handled = true;
            ShowError(ex.Exception.Message);
        };
        AppDomain.CurrentDomain.UnhandledException += (_, ex) => Log.Error("Fatal exception", ex.ExceptionObject as Exception);
        TaskScheduler.UnobservedTaskException += (_, ex) => { Log.Error("Unobserved task exception", ex.Exception); ex.SetObserved(); };

        if (e.Args.Contains("--selftest"))
        {
            int code = await SelfTest.RunAsync(e.Args);
            Log.Shutdown();
            Shutdown(code);
            return;
        }
        if (e.Args.FirstOrDefault(a => a.StartsWith("--regionshot=")) is { } rs)
        {
            // Dev aid: the region picker's toolbar as a PNG (for a 4K video), without the full-screen picker. Runs beside a live instance.
            int rc = 0;
            try { Ui.RegionSelectorWindow.RenderToolbar(rs["--regionshot=".Length..], (3840, 2160)); }
            catch (Exception ex) { Log.Error("regionshot failed", ex); rc = 1; }
            Log.Shutdown();
            Shutdown(rc);
            return;
        }

        if (e.Args.FirstOrDefault(a => a.StartsWith("--animshot=")) is { } an)
        {
            // Dev aid: overlay animation checks plus the GPU motion blur frames as PNGs, all off-screen. Runs beside a live instance.
            int rc = SelfTest.DumpAnimationSamples(an["--animshot=".Length..]);
            Log.Shutdown();
            Shutdown(rc);
            return;
        }

        if (e.Args.Contains("--audiocheck"))
        {
            // Dev aid: replays the silent-recording warning scenarios. Report: logs/audiocheck.txt. Runs beside a live instance.
            var lines = new List<string>();
            int rc = SilentAudioMonitor.RunSelfChecks(line => { lines.Add(line); Log.Info("[audiocheck] " + line); });
            File.WriteAllLines(Path.Combine(Paths.Logs, "audiocheck.txt"), lines);
            Log.Shutdown();
            Shutdown(rc);
            return;
        }
        if (e.Args.Contains("--capturecheck"))
        {
            // Dev aid: replays black-screen detection, recovery escalation and real GPU probe checks. Report: logs/capturecheck.txt. Runs beside a live instance.
            var lines = new List<string>();
            void Say(string line) { lines.Add(line); Log.Info("[capturecheck] " + line); }
            int rc = CaptureHealthMonitor.RunSelfChecks(Say);
            try { Say(SelfTest.VerifySourceProbeGpu()); }
            catch (Exception ex) { Say("FAIL GPU source probe: " + ex.Message); Log.Error("capturecheck GPU probe failed", ex); rc = 1; }
            File.WriteAllLines(Path.Combine(Paths.Logs, "capturecheck.txt"), lines);
            Log.Shutdown();
            Shutdown(rc);
            return;
        }
        if (e.Args.FirstOrDefault(a => a.StartsWith("--capturebarshot=")) is { } cb)
        {
            // Dev aid: the capture bar in four states and the HUD warning badges as PNGs, rendered off-screen. Runs beside a live instance.
            int rc = 0;
            try
            {
                var dir = cb["--capturebarshot=".Length..];
                Ui.CaptureBarControl.RenderPreviews(dir);
                Ui.HudWindow.RenderHudPreview(Path.Combine(dir, "hud-mic-muted.png"), "MIC MUTED", false);
                Ui.HudWindow.RenderHudPreview(Path.Combine(dir, "hud-mic-silent.png"), "MIC SILENT", true);
                Ui.HudWindow.RenderHudPreview(Path.Combine(dir, "hud-no-audio.png"), "NO AUDIO", true);
                Ui.HudWindow.RenderHudPreview(Path.Combine(dir, "hud-black-screen.png"), "BLACK SCREEN", true);
            }
            catch (Exception ex) { Log.Error("capturebarshot failed", ex); rc = 1; }
            Log.Shutdown();
            Shutdown(rc);
            return;
        }

        if (e.Args.FirstOrDefault(a => a.StartsWith("--remixcheck=")) is { } rm)
        {
            // Dev aid: headless Fix audio check on a copy of a recording. Runs beside a live instance.
            int rc = SelfTest.RemixCheck(rm["--remixcheck=".Length..]);
            Log.Shutdown();
            Shutdown(rc);
            return;
        }

        if (e.Args.FirstOrDefault(a => a.StartsWith("--gpuload=")) is { } gl)
        {
            // Dev aid: saturate the GPU like a demanding game (off-screen) while a selftest records.
            var parts = gl["--gpuload=".Length..].Split(',');
            int rc = 1;
            try { rc = GpuLoad.Run(double.Parse(parts[0]), parts.Length > 1 ? int.Parse(parts[1]) : 2400, parts.Length > 2 ? int.Parse(parts[2]) : 64); }
            catch (Exception ex) { Log.Error("gpuload failed", ex); }
            Log.Shutdown();
            Shutdown(rc);
            return;
        }

        _mutex = new Mutex(true, MutexName, out bool first);
        if (!first)
        {
            bool acquired = false;
            if (e.Args.Contains("--relaunch"))
            {
                try { acquired = _mutex.WaitOne(5000); }
                catch (AbandonedMutexException) { acquired = true; }
            }
            if (!acquired)
            {
                try { EventWaitHandle.OpenExisting(ActivateEventName).Set(); } catch { }
                Shutdown();
                return;
            }
        }
        Updates = new UpdateService();
        Updates.ApplyPendingAtStartup(e.Args, MutexName);
        _activate = new EventWaitHandle(false, EventResetMode.AutoReset, ActivateEventName);
        new Thread(() =>
        {
            while (_activate.WaitOne())
                Dispatcher.BeginInvoke(() => (MainWindow as Ui.MainWindow)?.BringToFront());
        }) { IsBackground = true, Name = "Activate listener" }.Start();

        if (!WgcSource.IsSupported)
        {
            MessageBox.Show("Screen capture isn't supported on this version of Windows (needs Windows 10 2004 or newer).", "Framelock", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
            return;
        }

        try { FFmpegSetup.Init(); }
        catch (Exception ex)
        {
            Log.Error("FFmpeg failed to load", ex);
            MessageBox.Show($"The FFmpeg libraries couldn't be loaded from\n{Paths.FFmpegFolder}\n\n{ex.Message}", "Framelock", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
            return;
        }

        Store = new SettingsStore();
        foreach (var o in Store.Settings.Overlays) OverlayRenderer.Refresh(o);
        _ = EncoderCatalog.ProbeAsync();
        WgcSource.RequestBorderlessAccess();
        Recorder = new RecorderController(Store, Dispatcher);

        var win = new Ui.MainWindow();
        MainWindow = win;
        if (e.Args.Contains("--minimized") || e.Args.Contains("--tray")) win.StartHidden();
        else win.Show();
        if (e.Args.FirstOrDefault(a => a.StartsWith("--uishot=")) is { } shot)
            _ = win.SaveUiShotsAsync(shot["--uishot=".Length..]);
        else _ = Updates.RunAsync();
    }

    public static void ShowError(string message)
    {
        try { Ui.Toast.Show(new Notification("Something went wrong", message, IsError: true)); } catch { }
    }

    public void Quit()
    {
        if (_exiting) return;
        _exiting = true;
        Updates?.Stop();
        try { Recorder?.Shutdown(); } catch (Exception ex) { Log.Error("Shutdown failed", ex); }
        try { Store?.SaveNow(); } catch { }
        Log.Shutdown();
        Shutdown();
    }

    /// <summary>Stops capture cleanly, releases the single-instance lock, starts a fresh process, and exits.</summary>
    public void Relaunch()
    {
        if (_exiting) return;
        _exiting = true;
        Updates?.Stop();
        try { Recorder?.Shutdown(); } catch (Exception ex) { Log.Error("Relaunch shutdown failed", ex); }
        try { Store?.SaveNow(); } catch { }
        Log.Info("Relaunching Framelock with a fresh capture session");

        _activate?.Dispose();
        _activate = null;
        try { _mutex?.ReleaseMutex(); } catch { }
        _mutex?.Dispose();
        _mutex = null;

        if (Environment.ProcessPath is { Length: > 0 } exe)
        {
            try
            {
                Process.Start(new ProcessStartInfo(exe, "--relaunch") { UseShellExecute = true });
            }
            catch (Exception ex) { Log.Error("Failed to start relaunched Framelock", ex); }
        }
        Log.Shutdown();
        Shutdown(0);
    }

    protected override void OnSessionEnding(SessionEndingCancelEventArgs e)
    {
        // Logoff / shutdown: finish the file before Windows tears the process down. Only the recording is stopped;
        // the logoff can still be cancelled (by another app), and then Framelock must keep working.
        base.OnSessionEnding(e);
        Recorder?.FinishRecordingBlocking();
        try { Store?.SaveNow(); } catch { }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        Updates?.Stop();
        // Any exit path (not just Quit) must finalize an active recording. Shutdown is idempotent.
        try { Recorder?.Shutdown(); } catch (Exception ex) { Log.Error("Shutdown on exit failed", ex); }
        Ui.RemixWindow.CancelAllExports();
        _activate?.Dispose();
        try { _mutex?.ReleaseMutex(); } catch { }
        base.OnExit(e);
    }
}
