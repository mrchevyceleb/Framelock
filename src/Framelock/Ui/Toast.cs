using System.Collections.Specialized;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using Framelock.Core;
using Framelock.Encoding;
using Framelock.Engine;

namespace Framelock.Ui;

/// <summary>
/// Bottom-right notifications. They live in one transparent, click-through-where-empty window that is
/// excluded from capture, so they never end up in a recording.
/// </summary>
public static class Toast
{
    private static Window? _host;
    private static StackPanel? _stack;
    private const int MaxVisible = 4;

    public static void Show(Notification n)
    {
        var app = Application.Current;
        if (app == null) return;
        if (!app.Dispatcher.CheckAccess()) { app.Dispatcher.BeginInvoke(() => Show(n)); return; }
        try { ShowCore(n); }
        catch (Exception ex) { Log.Warn("Toast failed: " + ex.Message); }
    }

    private static void EnsureHost()
    {
        if (_host != null) return;
        _stack = new StackPanel { VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(0, 0, 16, 16) };
        _host = new Window
        {
            WindowStyle = WindowStyle.None,
            AllowsTransparency = true,
            Background = Brushes.Transparent,
            ShowInTaskbar = false,
            ShowActivated = false,
            Topmost = true,
            ResizeMode = ResizeMode.NoResize,
            Width = 400,
            // Sized to the cards (not a tall transparent strip) so it never sits over clicks meant for the desktop/game.
            SizeToContent = SizeToContent.Height,
            Content = _stack,
            Title = "Framelock notifications",
        };
        _host.SourceInitialized += (_, _) =>
        {
            var h = new WindowInteropHelper(_host).Handle;
            Native.MakeToolWindow(h, true);
            Native.ExcludeFromCapture(h, true);
        };
        _host.SizeChanged += (_, _) => PositionHost();
        _host.Closed += (_, _) => { _host = null; _stack = null; };
    }

    private static void PositionHost()
    {
        var wa = SystemParameters.WorkArea; // primary monitor, DIPs
        _host!.MaxHeight = wa.Height;
        _host.Left = wa.Right - _host.Width;
        _host.Top = wa.Bottom - (_host.ActualHeight > 0 ? _host.ActualHeight : 0);
    }

    private static void ShowCore(Notification n)
    {
        EnsureHost();
        PositionHost();
        var card = BuildCard(n);
        while (_stack!.Children.Count >= MaxVisible) _stack.Children.RemoveAt(0);
        _stack.Children.Add(card);
        if (!_host!.IsVisible) _host.Show();

        card.Opacity = 0;
        var tt = new TranslateTransform(24, 0);
        card.RenderTransform = tt;
        var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
        card.BeginAnimation(UIElement.OpacityProperty, new DoubleAnimation(1, TimeSpan.FromMilliseconds(180)));
        tt.BeginAnimation(TranslateTransform.XProperty, new DoubleAnimation(0, TimeSpan.FromMilliseconds(220)) { EasingFunction = ease });

        var life = TimeSpan.FromSeconds(n.IsError ? 9 : n.FilePath != null ? 6 : 3.5);
        var timer = new DispatcherTimer { Interval = life };
        timer.Tick += (_, _) =>
        {
            if (card.IsMouseOver) return; // keep while hovered
            timer.Stop();
            Dismiss(card);
        };
        timer.Start();
    }

    private static void Dismiss(FrameworkElement card)
    {
        var fade = new DoubleAnimation(0, TimeSpan.FromMilliseconds(200));
        fade.Completed += (_, _) =>
        {
            _stack?.Children.Remove(card);
            if (_stack?.Children.Count == 0) _host?.Hide();
        };
        card.BeginAnimation(UIElement.OpacityProperty, fade);
    }

    private static Brush Res(string key) => (Brush)Application.Current.FindResource(key);

    private static FrameworkElement BuildCard(Notification n)
    {
        var accent = n.IsError ? Res("RecBrush") : n.FilePath != null ? Res("GoodBrush") : Res("AccentBrush");
        var title = new TextBlock { Text = n.Title, FontWeight = FontWeights.SemiBold, FontSize = 13.5, Foreground = Res("TextBrush"), TextTrimming = TextTrimming.CharacterEllipsis };
        var body = new StackPanel();
        body.Children.Add(title);
        if (!string.IsNullOrWhiteSpace(n.Message))
            body.Children.Add(new TextBlock { Text = n.Message, FontSize = 12, Foreground = Res("TextDimBrush"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 3, 0, 0), MaxHeight = 90 });

        var close = new Button { Style = (Style)Application.Current.FindResource("IconButton"), Width = 24, Height = 24, Padding = new Thickness(0), VerticalAlignment = VerticalAlignment.Top };
        close.Content = new TextBlock { Text = "", FontFamily = (FontFamily)Application.Current.FindResource("IconFont"), FontSize = 9 };

        if (n.FilePath is { } filePath && File.Exists(filePath))
        {
            var actions = new WrapPanel { Margin = new Thickness(0, 2, 0, 0) };
            Button AddAction(string text, string? tip, Action<Button> click)
            {
                var b = new Button { Style = (Style)Application.Current.FindResource("GhostButton"), Content = text, Padding = new Thickness(10, 3, 10, 3), FontSize = 12, Margin = new Thickness(0, 6, 6, 0), ToolTip = tip };
                b.Click += (_, _) => click(b);
                actions.Children.Add(b);
                return b;
            }
            AddAction("Open", null, _ => MainViewModel.OpenFile(filePath));
            AddAction("Show in folder", null, _ => MainViewModel.RevealFile(filePath));
            bool finished = !filePath.EndsWith(".recording.mkv", StringComparison.OrdinalIgnoreCase);
            bool video = finished && MediaFile.VideoExtensions.Contains(Path.GetExtension(filePath).ToLowerInvariant());
            // Each copy replaces the clipboard, so only the latest copy button reads as copied.
            const string videoTip = "Copy this video file to paste into another app", pathTip = "Copy the full file path to your clipboard";
            Button? copyVideo = null, copyPath = null;
            if (video)
                copyVideo = AddAction("Copy video", videoTip, b =>
                {
                    if (!CopyVideo(filePath, b) || copyPath == null) return;
                    copyPath.Content = "Copy path";
                    copyPath.ToolTip = pathTip;
                });
            if (finished)
                copyPath = AddAction("Copy path", pathTip, b =>
                {
                    if (!CopyPath(filePath)) return;
                    b.Content = "Path copied";
                    b.ToolTip = "File path copied to clipboard.";
                    if (copyVideo == null) return;
                    copyVideo.Content = "Copy video";
                    copyVideo.ToolTip = videoTip;
                });
            // Game too loud? Rebalance game and mic right after stopping.
            if (video) AddAction("Fix audio", "Change the game and mic volume", _ => RemixWindow.ShowFor(filePath));
            body.Children.Add(actions);
        }

        Button? actionButton = null;
        if (n.ActionLabel is { Length: > 0 } label && n.OnAction != null)
        {
            actionButton = new Button
            {
                Style = (Style)Application.Current.FindResource("GhostButton"), Content = label, Padding = new Thickness(10, 3, 10, 3),
                FontSize = 12, Margin = new Thickness(0, 8, 0, 0), HorizontalAlignment = HorizontalAlignment.Left, Cursor = Cursors.Hand,
            };
            body.Children.Add(actionButton);
        }

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var bar = new Border { Width = 3, CornerRadius = new CornerRadius(2), Background = accent, Margin = new Thickness(0, 2, 12, 2) };
        Grid.SetColumn(body, 1);
        Grid.SetColumn(close, 2);
        grid.Children.Add(bar);
        grid.Children.Add(body);
        grid.Children.Add(close);

        var card = new Border
        {
            Background = Res("Bg2Brush"),
            BorderBrush = Res("StrokeBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 10, 8, 10),
            Margin = new Thickness(0, 8, 0, 0),
            Child = grid,
            Cursor = n.FilePath != null ? Cursors.Hand : Cursors.Arrow,
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 18, ShadowDepth = 3, Opacity = 0.45, Color = Colors.Black },
        };
        close.Click += (_, e) => { e.Handled = true; Dismiss(card); };
        if (actionButton != null)
            actionButton.Click += (_, e) => { e.Handled = true; n.OnAction?.Invoke(); Dismiss(card); };
        card.MouseLeftButtonUp += (_, e) =>
        {
            if (e.OriginalSource is DependencyObject d && FindButton(d) != null) return;
            if (n.FilePath != null) MainViewModel.RevealFile(n.FilePath);
            else if (Application.Current.MainWindow is MainWindow mw) mw.BringToFront();
            Dismiss(card);
        };
        return card;
    }

    private static bool CopyVideo(string path, Button button)
    {
        try
        {
            if (!File.Exists(path))
            {
                Show(new Notification("Couldn't copy video", "The video has been moved or deleted.", IsError: true));
                return false;
            }
            var data = new DataObject();
            data.SetFileDropList(new StringCollection { Path.GetFullPath(path) });
            // Match Explorer's Copy operation, and keep the clipboard usable after Framelock exits.
            using var effect = new MemoryStream(BitConverter.GetBytes(1)); // DROPEFFECT_COPY
            data.SetData("Preferred DropEffect", effect);
            Clipboard.SetDataObject(data, true);
            button.Content = "Copied";
            button.ToolTip = "Video copied. Paste it into an app that accepts files.";
            return true;
        }
        catch (Exception ex)
        {
            Log.Warn("Copy video failed: " + ex.Message);
            Show(new Notification("Couldn't copy video", "The clipboard couldn't be updated. Try Copy video again.", IsError: true));
            return false;
        }
    }

    /// <summary>Copies the file's full path as text. Shows an error toast and returns false when it can't.</summary>
    public static bool CopyPath(string path)
    {
        if (!File.Exists(path))
        {
            Show(new Notification("Couldn't copy path", "The file has been moved or deleted.", IsError: true));
            return false;
        }
        try
        {
            // copy: true keeps the path pasteable after Framelock exits.
            Clipboard.SetDataObject(Path.GetFullPath(path), true);
            return true;
        }
        catch (Exception ex)
        {
            Log.Warn("Copy path failed: " + ex.Message);
            Show(new Notification("Couldn't copy path", "The clipboard couldn't be updated. Try Copy path again.", IsError: true));
            return false;
        }
    }

    private static Button? FindButton(DependencyObject d)
    {
        while (d != null)
        {
            if (d is Button b) return b;
            d = d is Visual or System.Windows.Media.Media3D.Visual3D ? VisualTreeHelper.GetParent(d) : LogicalTreeHelper.GetParent(d);
        }
        return null;
    }
}
