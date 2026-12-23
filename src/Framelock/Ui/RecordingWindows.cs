using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using Framelock.Core;
using Framelock.Engine;

namespace Framelock.Ui;

internal static class Placement
{
    /// <summary>Positions a window in physical pixels (reliable across monitors with different scaling).</summary>
    public static void SetPhysical(Window w, Native.RECT r, bool topmost = true)
    {
        var h = new WindowInteropHelper(w).Handle;
        if (h == IntPtr.Zero) return;
        Native.SetWindowPos(h, topmost ? Native.HWND_TOPMOST : IntPtr.Zero, r.Left, r.Top, r.Width, r.Height,
            Native.SWP_NOACTIVATE | (topmost ? 0 : Native.SWP_NOZORDER));
    }

    public static Brush Res(string key) => (Brush)Application.Current.FindResource(key);
    public static FontFamily IconFont => (FontFamily)Application.Current.FindResource("IconFont");

    /// <summary>Dev aid: lays out <paramref name="content"/> in a window far off-screen and saves it as a PNG.</summary>
    public static void RenderOffscreen(FrameworkElement content, string file)
    {
        // Rendered from a padded root so margins and drop shadows land inside the image.
        var root = new Border { Background = Res("Bg0Brush"), Padding = new Thickness(16), Child = content };
        var host = new Window
        {
            WindowStyle = WindowStyle.None, ShowInTaskbar = false, ShowActivated = false, ResizeMode = ResizeMode.NoResize,
            Left = -20000, Top = -20000, SizeToContent = SizeToContent.WidthAndHeight, Content = root,
            FontFamily = (FontFamily)Application.Current.FindResource("UiFont"),
        };
        host.Show();
        host.UpdateLayout();
        var bmp = new RenderTargetBitmap((int)Math.Ceiling(root.ActualWidth), (int)Math.Ceiling(root.ActualHeight), 96, 96, PixelFormats.Pbgra32);
        bmp.Render(root);
        host.Close();
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(bmp));
        using var fs = System.IO.File.Create(file);
        enc.Save(fs);
    }
}

/// <summary>Floating pill shown while recording: timer, size, pause, marker, stop. Never appears in the video.</summary>
public sealed class HudWindow : Window
{
    private readonly RecorderController _rec;
    private static Point? _lastPos;

    /// <param name="onInspectAudio">Opens the audio settings when the warning badge has no one-click fix.</param>
    public HudWindow(RecorderController rec, Window owner, Action? onInspectAudio = null)
    {
        _rec = rec;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        ShowActivated = false;
        Topmost = true;
        SizeToContent = SizeToContent.WidthAndHeight;
        Title = "Framelock HUD";
        FontFamily = (FontFamily)Application.Current.FindResource("UiFont");

        var dot = new Ellipse { Width = 10, Height = 10, Fill = Placement.Res("RecBrush"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0, 10, 0) };
        dot.BeginAnimation(OpacityProperty, new DoubleAnimation(1, 0.35, TimeSpan.FromSeconds(0.9)) { AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever });

        var time = new TextBlock { FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 15, FontWeight = FontWeights.SemiBold, Foreground = Placement.Res("TextBrush"), VerticalAlignment = VerticalAlignment.Center, MinWidth = 64 };
        time.SetBinding(TextBlock.TextProperty, new Binding(nameof(RecorderController.Elapsed)) { Source = rec, Converter = new DurationConverter() });
        var size = new TextBlock { FontSize = 11.5, Foreground = Placement.Res("TextMutedBrush"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 1, 6, 0), MinWidth = 48 };
        size.SetBinding(TextBlock.TextProperty, new Binding(nameof(RecorderController.FileSize)) { Source = rec });

        var pauseGlyph = new TextBlock { FontFamily = Placement.IconFont, FontSize = 13 };
        pauseGlyph.SetBinding(TextBlock.TextProperty, new Binding(nameof(RecorderController.IsPaused)) { Source = rec, Converter = new PauseGlyphConverter() });
        var pause = MakeButton(pauseGlyph, "Pause / resume", () => rec.TogglePause());
        var marker = MakeButton(new TextBlock { Text = "", FontFamily = Placement.IconFont, FontSize = 13 }, "Add marker", rec.AddMarker);
        var stopIcon = new Rectangle { Width = 11, Height = 11, RadiusX = 2, RadiusY = 2, Fill = Placement.Res("RecBrush") };
        var stop = MakeButton(stopIcon, "Stop recording", () => _ = rec.StopRecordingAsync());

        // BLACK SCREEN / NO VIDEO (red): clicking relaunches Framelock cleanly after saving any active recording.
        var (videoWarn, videoWarnText) = MakeWarnPill(rec.VideoAlertText, severe: true);
        videoWarnText.SetBinding(TextBlock.TextProperty, new Binding(nameof(RecorderController.VideoAlertText)) { Source = rec });
        videoWarn.SetBinding(VisibilityProperty, new Binding(nameof(RecorderController.VideoAlertText)) { Source = rec, Converter = new NullToVisibility() });
        videoWarn.SetBinding(ToolTipProperty, new Binding(nameof(RecorderController.VideoAlertTooltip)) { Source = rec });
        videoWarn.MouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true; // not a drag of the HUD
            rec.RequestRelaunch();
        };

        // NO MIC, NO AUDIO, MIC SILENT (red) or MIC MUTED (amber). Clicking unmutes when that's the fix.
        var (audioWarn, warnText) = MakeWarnPill(rec.AudioAlertText, rec.AudioAlertSevere);
        warnText.SetBinding(TextBlock.TextProperty, new Binding(nameof(RecorderController.AudioAlertText)) { Source = rec });
        audioWarn.SetBinding(VisibilityProperty, new Binding(nameof(RecorderController.AudioAlertText)) { Source = rec, Converter = new NullToVisibility() });
        audioWarn.SetBinding(ToolTipProperty, new Binding(nameof(RecorderController.AudioAlertTooltip)) { Source = rec });
        audioWarn.MouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true; // not a drag of the HUD
            if (rec.AudioAlertCanUnmute) rec.SetMicMuted(false);
            else onInspectAudio?.Invoke();
        };

        var row = new StackPanel { Orientation = Orientation.Horizontal };
        row.Children.Add(dot);
        row.Children.Add(time);
        row.Children.Add(size);
        row.Children.Add(videoWarn);
        row.Children.Add(audioWarn);
        row.Children.Add(pause);
        row.Children.Add(marker);
        row.Children.Add(stop);

        var pill = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0xEE, 0x16, 0x18, 0x1D)),
            BorderBrush = Placement.Res("StrokeBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(20),
            Padding = new Thickness(12, 5, 6, 5),
            Margin = new Thickness(10),
            Child = row,
            Cursor = Cursors.SizeAll,
            ToolTip = "Drag to move",
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 14, ShadowDepth = 2, Opacity = 0.5 },
        };
        pill.MouseLeftButtonDown += (_, e) => { if (e.ButtonState == MouseButtonState.Pressed) { try { DragMove(); } catch { } _lastPos = new Point(Left, Top); } };
        Content = pill;

        rec.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(RecorderController.State))
                dot.Fill = Placement.Res(rec.IsPaused ? "WarnBrush" : "RecBrush");
            else if (e.PropertyName == nameof(RecorderController.AudioAlertSevere))
                StyleWarnPill(audioWarn, warnText, rec.AudioAlertSevere);
        };

        SourceInitialized += (_, _) =>
        {
            var h = new WindowInteropHelper(this).Handle;
            Native.MakeToolWindow(h, true);
            Native.ExcludeFromCapture(h, true);
        };
        Loaded += (_, _) =>
        {
            // Reuse the dragged position only if it's still on the desktop (a monitor may have been unplugged).
            if (_lastPos is Point p
                && p.X >= SystemParameters.VirtualScreenLeft && p.Y >= SystemParameters.VirtualScreenTop
                && p.X + ActualWidth <= SystemParameters.VirtualScreenLeft + SystemParameters.VirtualScreenWidth
                && p.Y + ActualHeight <= SystemParameters.VirtualScreenTop + SystemParameters.VirtualScreenHeight)
            { Left = p.X; Top = p.Y; return; }
            var wa = SystemParameters.WorkArea;
            Left = wa.Left + (wa.Width - ActualWidth) / 2;
            Top = wa.Top + 8;
        };
    }

    private static (Border Pill, TextBlock Text) MakeWarnPill(string text, bool severe)
    {
        var label = new TextBlock { Text = text, FontSize = 11, FontWeight = FontWeights.Bold };
        var pill = new Border
        {
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Padding = new Thickness(7, 2, 7, 2), Margin = new Thickness(4, 0, 4, 0),
            VerticalAlignment = VerticalAlignment.Center, Cursor = Cursors.Hand, Child = label,
        };
        StyleWarnPill(pill, label, severe);
        return (pill, label);
    }

    private static void StyleWarnPill(Border pill, TextBlock label, bool severe)
    {
        var brush = Placement.Res(severe ? "RecBrush" : "WarnBrush");
        pill.BorderBrush = brush;
        pill.Background = new SolidColorBrush(severe ? Color.FromArgb(0x33, 0xFF, 0x3B, 0x4E) : Color.FromArgb(0x33, 0xFF, 0xB0, 0x20));
        label.Foreground = brush;
    }

    /// <summary>Dev aid for <c>--capturebarshot</c>: the recording pill with a warning badge, rendered off-screen.</summary>
    internal static void RenderHudPreview(string path, string badgeText, bool severe)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        row.Children.Add(new Ellipse { Width = 10, Height = 10, Fill = Placement.Res("RecBrush"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0, 10, 0) });
        row.Children.Add(new TextBlock { Text = "04:27", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 15, FontWeight = FontWeights.SemiBold, Foreground = Placement.Res("TextBrush"), VerticalAlignment = VerticalAlignment.Center, MinWidth = 64 });
        row.Children.Add(new TextBlock { Text = "182 MB", FontSize = 11.5, Foreground = Placement.Res("TextMutedBrush"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 1, 6, 0), MinWidth = 48 });
        row.Children.Add(MakeWarnPill(badgeText, severe).Pill);
        row.Children.Add(MakeButton(new TextBlock { Text = "\uE769", FontFamily = Placement.IconFont, FontSize = 13 }, "Pause / resume", () => { }));
        row.Children.Add(MakeButton(new TextBlock { Text = "\uE7C1", FontFamily = Placement.IconFont, FontSize = 13 }, "Add marker", () => { }));
        row.Children.Add(MakeButton(new Rectangle { Width = 11, Height = 11, RadiusX = 2, RadiusY = 2, Fill = Placement.Res("RecBrush") }, "Stop recording", () => { }));
        var pill = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0xEE, 0x16, 0x18, 0x1D)), BorderBrush = Placement.Res("StrokeBrush"), BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(20), Padding = new Thickness(12, 5, 6, 5), Child = row,
        };
        Placement.RenderOffscreen(pill, path);
    }

    private static Button MakeButton(object content, string tip, Action click)
    {
        var b = new Button
        {
            Style = (Style)Application.Current.FindResource("IconButton"),
            Width = 30, Height = 30, Padding = new Thickness(0), Margin = new Thickness(2, 0, 0, 0),
            Content = content, ToolTip = tip, Cursor = Cursors.Hand,
        };
        b.Click += (_, _) => click();
        return b;
    }

    private sealed class DurationConverter : IValueConverter
    {
        public object Convert(object v, Type t, object p, System.Globalization.CultureInfo c) => v is TimeSpan ts ? RecorderController.FormatDuration(ts) : "";
        public object ConvertBack(object v, Type t, object p, System.Globalization.CultureInfo c) => throw new NotSupportedException();
    }

    private sealed class PauseGlyphConverter : IValueConverter
    {
        public object Convert(object v, Type t, object p, System.Globalization.CultureInfo c) => v is true ? "" : "";
        public object ConvertBack(object v, Type t, object p, System.Globalization.CultureInfo c) => throw new NotSupportedException();
    }
}

/// <summary>Click-through outline around the recorded area (follows a moving window). Excluded from capture.</summary>
public sealed class BorderWindow : Window
{
    private const int Pad = 3; // physical px outside the captured area
    private readonly Func<Native.RECT?> _rect;
    private readonly DispatcherTimer _timer;
    private readonly Border _frame;
    private Native.RECT _last;

    public BorderWindow(Func<Native.RECT?> rect)
    {
        _rect = rect;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        ShowActivated = false;
        Topmost = true;
        Title = "Framelock region";
        _frame = new Border { BorderBrush = Placement.Res("RecBrush"), BorderThickness = new Thickness(2), IsHitTestVisible = false };
        Content = _frame;
        SourceInitialized += (_, _) =>
        {
            var h = new WindowInteropHelper(this).Handle;
            Native.MakeClickThrough(h);
            Native.ExcludeFromCapture(h, true);
        };
        _timer = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(60) };
        _timer.Tick += (_, _) => Refresh();
        IsVisibleChanged += (_, _) => { if (IsVisible) { _last = default; Refresh(); _timer.Start(); } else _timer.Stop(); };
        Closed += (_, _) => _timer.Stop();
    }

    public void Refresh()
    {
        if (_rect() is not { } r || r.Width <= 0) { Opacity = 0; return; }
        Opacity = 1;
        var outer = new Native.RECT(r.Left - Pad, r.Top - Pad, r.Right + Pad, r.Bottom + Pad);
        if (outer.Equals(_last)) return;
        _last = outer;
        Placement.SetPhysical(this, outer);
        double scale = VisualTreeHelper.GetDpi(this).DpiScaleX;
        _frame.BorderThickness = new Thickness(2.0 / scale); // 2 physical pixels at any scaling
    }
}

/// <summary>3-2-1 before recording starts, centred on what's about to be recorded. Excluded from capture.</summary>
public sealed class CountdownWindow : Window
{
    private static CountdownWindow? _active;
    private readonly TextBlock _number;
    private int _left;
    private readonly DispatcherTimer _timer;

    public static void CancelActive()
    {
        if (_active is not { } w) return;
        _active = null;
        w._timer.Stop();
        w.Close();
    }

    public static void ShowOn(Native.RECT? area, int seconds)
    {
        CancelActive();
        if (seconds <= 0) return;
        var w = new CountdownWindow(seconds);
        _active = w;
        w.Closed += (_, _) => { if (_active == w) _active = null; };
        w.SourceInitialized += (_, _) =>
        {
            var h = new WindowInteropHelper(w).Handle;
            Native.MakeClickThrough(h);
            Native.ExcludeFromCapture(h, true);
            if (area is { } a)
            {
                double scale = w.DpiScaleForPoint(a.Left + a.Width / 2, a.Top + a.Height / 2);
                int size = (int)(220 * scale);
                int cx = a.Left + a.Width / 2, cy = a.Top + a.Height / 2;
                Placement.SetPhysical(w, new Native.RECT(cx - size / 2, cy - size / 2, cx + size / 2, cy + size / 2));
            }
        };
        w.Show();
    }

    private double DpiScaleForPoint(int x, int y)
    {
        var mon = Native.MonitorFromPoint(new Native.POINT(x, y), Native.MONITOR_DEFAULTTONEAREST);
        return Native.GetDpiForMonitor(mon, 0, out uint dx, out _) == 0 ? dx / 96.0 : 1.0;
    }

    private CountdownWindow(int seconds)
    {
        _left = seconds;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        ShowActivated = false;
        Topmost = true;
        Width = Height = 220;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Title = "Framelock countdown";

        _number = new TextBlock
        {
            Text = seconds.ToString(), FontSize = 96, FontWeight = FontWeights.Bold, Foreground = Brushes.White,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            FontFamily = (FontFamily)Application.Current.FindResource("UiFont"),
        };
        var ring = new Ellipse { Stroke = Placement.Res("RecBrush"), StrokeThickness = 6, Fill = new SolidColorBrush(Color.FromArgb(0xCC, 0x10, 0x11, 0x14)) };
        var grid = new Grid { Margin = new Thickness(10) };
        grid.Children.Add(ring);
        grid.Children.Add(_number);
        Content = grid;

        _timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        _timer.Tick += (_, _) =>
        {
            _left--;
            if (_left <= 0) { _timer.Stop(); Close(); return; }
            _number.Text = _left.ToString();
            Pop();
        };
        Loaded += (_, _) => { Pop(); _timer.Start(); };
    }

    private void Pop()
    {
        var st = new ScaleTransform(1.25, 1.25);
        _number.RenderTransformOrigin = new Point(0.5, 0.5);
        _number.RenderTransform = st;
        var a = new DoubleAnimation(1, TimeSpan.FromMilliseconds(260)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
        st.BeginAnimation(ScaleTransform.ScaleXProperty, a);
        st.BeginAnimation(ScaleTransform.ScaleYProperty, a);
    }
}
