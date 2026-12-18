using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Framelock.Core;

namespace Framelock.Ui;

/// <summary>Picker session setup shared by every monitor's window: shape and exact-size choices, plus dev aids.</summary>
public sealed partial class RegionSelectorWindow
{
    internal sealed record AspectChoice(string Label, double? Ratio, int ExactW = 0, int ExactH = 0);

    internal sealed class Session
    {
        public readonly TaskCompletionSource<RegionResult?> Tcs = new();
        public readonly List<RegionSelectorWindow> Windows = new();
        public List<WindowInfo> TopWindows = new();
        public List<AspectChoice> Aspects = new();
        public int AspectIndex;
        public AspectChoice Aspect => Aspects[AspectIndex];

        public void Finish(RegionResult? r)
        {
            if (Tcs.Task.IsCompleted) return;
            Tcs.TrySetResult(r);
            foreach (var w in Windows.ToArray()) if (!w._closed) w.Close();
        }
    }

    /// <summary>Exact capture sizes YouTube takes as-is (the box is locked to these pixels).</summary>
    private static readonly (string Label, int W, int H)[] ExactSizes =
    {
        ("4K", 3840, 2160), ("1440p", 2560, 1440), ("1080p", 1920, 1080), ("720p", 1280, 720), ("Shorts", 1080, 1920),
    };

    /// <param name="output">The video size, or null when it follows the source.</param>
    public static Task<RegionResult?> PickAsync((int W, int H)? output, string? lastDisplayId, Native.RECT lastRect)
    {
        var displays = DisplayInfo.GetAll();
        var s = BuildSession(output);
        foreach (var d in displays)
        {
            Native.RECT? initial = d.DeviceName == lastDisplayId && lastRect.Left >= 0 && lastRect.Top >= 0
                                   && lastRect.Width > 16 && lastRect.Height > 16 && lastRect.Right <= d.Width && lastRect.Bottom <= d.Height ? lastRect : null;
            var w = new RegionSelectorWindow(s, d, initial);
            s.Windows.Add(w);
            w.Show();
        }
        // Keyboard focus goes to the monitor under the cursor.
        Native.GetCursorPos(out var cp);
        var active = s.Windows.FirstOrDefault(w => w.Contains(cp)) ?? s.Windows.FirstOrDefault();
        active?.Activate();
        return s.Tcs.Task;
    }

    internal static Session BuildSession((int W, int H)? output)
    {
        var s = new Session { TopWindows = WindowInfo.GetCapturable(false) };
        double? outputAspect = output is { } o ? (double)o.W / o.H : null;
        if (outputAspect is double oa && !IsCommon(oa)) s.Aspects.Add(new AspectChoice($"Output {oa:0.##}:1", oa));
        s.Aspects.AddRange(new[]
        {
            new AspectChoice("Free", null), new AspectChoice("16:9", 16 / 9.0), new AspectChoice("9:16", 9 / 16.0), new AspectChoice("4:3", 4 / 3.0),
            new AspectChoice("1:1", 1), new AspectChoice("21:9", 21 / 9.0),
        });
        foreach (var (label, w, h) in ExactSizes) s.Aspects.Add(new AspectChoice($"{label} · {w}×{h}", (double)w / h, w, h));
        if (output is { } c && c.W >= 16 && c.H >= 16 && c.W % 2 == 0 && c.H % 2 == 0 && !s.Aspects.Any(a => a.ExactW == c.W && a.ExactH == c.H))
            s.Aspects.Add(new AspectChoice($"Video · {c.W}×{c.H}", (double)c.W / c.H, c.W, c.H));

        // Default to Free so users can drag any area right away; aspect locks and exact pixel sizes stay one click away.
        s.AspectIndex = Math.Max(0, s.Aspects.FindIndex(a => a.Ratio == null));
        return s;
    }

    /// <summary>Dev aid for <c>--uishot</c>: renders the picker's toolbar to a PNG without showing the full-screen picker.</summary>
    internal static void RenderToolbar(string file, (int W, int H)? output)
    {
        var displays = DisplayInfo.GetAll();
        var w = new RegionSelectorWindow(BuildSession(output), displays[0], null);
        var tb = w._toolbar;
        w._canvas.Children.Remove(tb);
        w.Close();
        // Laid out in a small window far off-screen (layout doesn't run on a never-shown tree).
        var host = new Window
        {
            WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = false, ResizeMode = ResizeMode.NoResize,
            Left = -20000, Top = -20000, SizeToContent = SizeToContent.WidthAndHeight, Background = Brushes.Black, Content = tb,
        };
        host.Show();
        host.UpdateLayout();
        var bmp = new RenderTargetBitmap((int)Math.Ceiling(tb.ActualWidth), (int)Math.Ceiling(tb.ActualHeight), 96, 96, PixelFormats.Pbgra32);
        bmp.Render(tb);
        host.Close();
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(bmp));
        using var fs = System.IO.File.Create(file);
        enc.Save(fs);
    }

    private static bool IsCommon(double r) => new[] { 16 / 9.0, 9 / 16.0, 4 / 3.0, 1, 21 / 9.0 }.Any(c => Math.Abs(c - r) < 0.01);

    /// <summary>Self-test: every picker opens on Free whatever the video size, with the exact sizes still one click away.</summary>
    internal static void RunSelfChecks()
    {
        foreach (var output in new (int W, int H)?[] { (1920, 1080), (2560, 1440), (3840, 2160), (1080, 1920), null })
        {
            var s = BuildSession(output);
            string what = output is { } o ? $"{o.W}x{o.H} video" : "source-size video";
            if (s.Aspect is not { Ratio: null, ExactW: 0, ExactH: 0 })
                throw new InvalidOperationException($"Region picker for a {what} opened on {s.Aspect.Label} instead of Free");
            foreach (var (label, w, h) in ExactSizes)
                if (!s.Aspects.Any(a => a.ExactW == w && a.ExactH == h))
                    throw new InvalidOperationException($"Region picker for a {what} lost the {label} preset");
        }
    }
}
