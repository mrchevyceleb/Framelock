using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using Framelock.Core;

namespace Framelock.Ui;

/// <summary>
/// One see-through overlay per monitor for the capture bar. The desktop stays live underneath and everything outside
/// the pick is dimmed. Area: drag to draw, drag inside to move, drag corners to resize, click a window to snap to it,
/// arrows nudge (Shift = 10 px). Window: click a window. Screen: click a monitor. Enter or double-click records, Esc cancels.
/// Selection maths in physical pixels relative to this monitor, drawn in DIPs (px / scale).
/// </summary>
internal sealed class CaptureBarOverlay : Window
{
    private enum Drag { None, Drawing, Moving, Resizing }

    private readonly CaptureBarSession _session;
    // Alpha 1 instead of transparent: the cut-out stays visually clear but still takes every click and drag.
    private readonly Canvas _canvas = new() { ClipToBounds = true, Background = new SolidColorBrush(Color.FromArgb(1, 0, 0, 0)) };
    private readonly Path _dim = new() { Fill = new SolidColorBrush(Color.FromArgb(0x78, 0x09, 0x0B, 0x10)), IsHitTestVisible = false };
    private readonly Rectangle _frame, _hoverRect;
    private readonly Line _crossH, _crossV;
    private readonly Border _badge;
    private readonly TextBlock _badgeText;
    private readonly Rectangle[] _handles = new Rectangle[4];
    private double _scale = 1;
    private Drag _drag;
    private Point _anchorPx, _startPx;
    private Native.RECT _startSel;
    private Native.RECT? _before;        // the area before this drag, restored by Esc
    private Native.RECT? _hover;         // Area mode: window under the cursor (monitor-relative)
    private WindowInfo? _hoverWindow;    // Window mode
    private (Rect? Hole, double W, double H) _drawn;
    private int _barCursorX;
    private bool _moved, _closed;

    public DisplayInfo Display { get; }

    public CaptureBarOverlay(CaptureBarSession session, DisplayInfo display)
    {
        _session = session;
        Display = display;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        Topmost = true;
        Title = "Framelock capture bar";
        Cursor = Cursors.Cross;
        UseLayoutRounding = true;
        FontFamily = (FontFamily)Application.Current.FindResource("UiFont");

        var accent = Placement.Res("AccentBrush");
        _frame = new Rectangle { Stroke = accent, StrokeThickness = 2, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        _hoverRect = new Rectangle { Stroke = accent, StrokeThickness = 2, StrokeDashArray = new DoubleCollection { 4, 3 }, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        var crossBrush = new SolidColorBrush(Color.FromArgb(0x70, 0xFF, 0xFF, 0xFF));
        _crossH = new Line { Stroke = crossBrush, StrokeThickness = 1, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        _crossV = new Line { Stroke = crossBrush, StrokeThickness = 1, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        _badgeText = new TextBlock { Foreground = Brushes.White, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12.5, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 520 };
        _badge = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0xE0, 0x10, 0x11, 0x14)), CornerRadius = new CornerRadius(5), Padding = new Thickness(7, 3, 7, 3),
            Child = _badgeText, IsHitTestVisible = false, Visibility = Visibility.Collapsed,
        };
        for (int i = 0; i < 4; i++)
            _handles[i] = new Rectangle { Width = 10, Height = 10, Fill = Brushes.White, Stroke = accent, StrokeThickness = 1.5, IsHitTestVisible = false, Visibility = Visibility.Collapsed };

        foreach (var e in new UIElement[] { _dim, _hoverRect, _crossH, _crossV, _frame }) _canvas.Children.Add(e);
        foreach (var h in _handles) _canvas.Children.Add(h);
        _canvas.Children.Add(_badge);
        Content = _canvas;

        SourceInitialized += (_, _) =>
        {
            Native.ExcludeFromCapture(new WindowInteropHelper(this).Handle, true);
            Placement.SetPhysical(this, display.Bounds);
            Dispatcher.BeginInvoke(() => Placement.SetPhysical(this, display.Bounds)); // again after any DPI change
        };
        Loaded += (_, _) => { _scale = VisualTreeHelper.GetDpi(this).DpiScaleX; Redraw(); PlaceBar(force: MountedBar?.Visibility == Visibility.Hidden); };
        DpiChanged += (_, e) => { _scale = e.NewDpi.DpiScaleX; Redraw(); PlaceBar(); };
        _canvas.SizeChanged += (_, _) => { Redraw(); PlaceBar(); };

        MouseLeftButtonDown += OnDown;
        MouseMove += OnMove;
        MouseLeftButtonUp += OnUp;
        LostMouseCapture += (_, _) =>
        {
            if (_drag == Drag.None) return;
            _drag = Drag.None;
            if (_before is { } b) _session.SelectArea(this, b); else _session.ClearPick();
            _hover = null;
            Redraw();
        };
        MouseLeave += (_, _) =>
        {
            if (_drag != Drag.None) return;
            _hover = null;
            _hoverWindow = null;
            ShowCross(null);
            Redraw();
        };
        KeyDown += OnKey;
        Closed += (_, _) => { _closed = true; _session.Finish(null); }; // Alt+F4 etc. cancels
    }

    public bool Contains(Native.POINT p) => p.X >= Display.Bounds.Left && p.X < Display.Bounds.Right && p.Y >= Display.Bounds.Top && p.Y < Display.Bounds.Bottom;

    public void CloseQuietly()
    {
        if (!_closed) Close();
    }

    // ------------------------------------------------------------------ the bar

    /// <param name="cursorX">Screen x (physical) the bar centres on when this is an ultrawide monitor.</param>
    public void MountBar(CaptureBarControl bar, int cursorX)
    {
        _barCursorX = cursorX;
        bar.Visibility = Visibility.Hidden;
        _canvas.Children.Add(bar);
        bar.SizeChanged += OnBarSizeChanged;
        if (IsLoaded && _canvas.ActualWidth > 0) PlaceBar(force: true);
    }

    public void UnmountBar(CaptureBarControl bar)
    {
        bar.SizeChanged -= OnBarSizeChanged;
        _canvas.Children.Remove(bar);
    }

    private CaptureBarControl? MountedBar => _session.Bar.Parent == _canvas ? _session.Bar : null;

    /// <summary>Physical x on this monitor where exact presets spawn: beneath the bar if mounted here, else monitor centre.</summary>
    public double DefaultCenterX
    {
        get
        {
            if (MountedBar is not { } bar) return Display.Width / 2.0;
            if (!double.IsNaN(Canvas.GetLeft(bar)))
            {
                double w = bar.ActualWidth > 0 ? bar.ActualWidth : bar.DesiredSize.Width;
                if (w > 0) return Math.Clamp((Canvas.GetLeft(bar) + w / 2.0) * _scale, 0, Display.Width);
            }
            return Display.Width / (double)Display.Height > 2.3
                ? Math.Clamp(_barCursorX - Display.Bounds.Left, 0, Display.Width)
                : Display.Width / 2.0;
        }
    }

    /// <summary>Top centre, or in front of the cursor on an ultrawide (wider than 2.3:1) so it lands where you're looking.</summary>
    private void PlaceBar(bool force = false)
    {
        if (MountedBar is not { } bar || !IsLoaded || _canvas.ActualWidth <= 0) return;
        if (bar.UserMoved && !force) { bar.MoveTo(_canvas, Canvas.GetLeft(bar), Canvas.GetTop(bar)); bar.Visibility = Visibility.Visible; return; }
        bar.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        double w = bar.DesiredSize.Width, W = _canvas.ActualWidth;
        double x = (W - w) / 2;
        if (Display.Width / (double)Display.Height > 2.3)
            x = Math.Clamp((_barCursorX - Display.Bounds.Left) / _scale - w / 2, 24, Math.Max(24, W - w - 24));
        Canvas.SetLeft(bar, Math.Max(0, x));
        Canvas.SetTop(bar, 16);
        bar.Visibility = Visibility.Visible;
    }

    /// <summary>The bar grows and shrinks around its centre (helper text and warnings change width and height).</summary>
    private void OnBarSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if ((!e.WidthChanged && !e.HeightChanged) || MountedBar is not { } bar || double.IsNaN(Canvas.GetLeft(bar))) return;
        double x = e.WidthChanged && e.PreviousSize.Width > 0
            ? Canvas.GetLeft(bar) - (e.NewSize.Width - e.PreviousSize.Width) / 2
            : Canvas.GetLeft(bar);
        bar.MoveTo(_canvas, x, Canvas.GetTop(bar));
    }

    private bool OverBar => MountedBar is { IsMouseOver: true };

    // ------------------------------------------------------------------ geometry (physical px, monitor-relative)

    public bool Fits(CaptureAspect a) => a.ExactW == 0 || (a.ExactW <= Display.Width && a.ExactH <= Display.Height);

    private bool ExactHere => _session.Aspect.ExactW > 0 && Fits(_session.Aspect);

    private Native.RECT? MySel => _session.Mode == CaptureBarMode.Area && _session.Owner == this ? _session.AreaRect : null;

    /// <summary>An exact-size box centred on (cx, cy), kept on this monitor.</summary>
    public Native.RECT ExactAt(double cx, double cy, CaptureAspect a) =>
        ClampMove((int)(cx - a.ExactW / 2.0), (int)(cy - a.ExactH / 2.0), a.ExactW, a.ExactH);

    /// <summary>Re-shapes a box to a new aspect ratio around its centre, keeping roughly the same area.</summary>
    public Native.RECT Reshape(Native.RECT s, double ratio)
    {
        double area = (double)s.Width * s.Height;
        int w = (int)Math.Sqrt(area * ratio), h = (int)(w / ratio);
        if (w < 16) { w = 16; h = Math.Max(16, (int)Math.Round(w / ratio)); }
        if (h < 16) { h = 16; w = Math.Max(16, (int)Math.Round(h * ratio)); }
        if (w > Display.Width) { w = Display.Width; h = Math.Max(16, (int)(w / ratio)); }
        if (h > Display.Height) { h = Display.Height; w = Math.Max(16, (int)(h * ratio)); }
        return ClampMove(s.Left + s.Width / 2 - w / 2, s.Top + s.Height / 2 - h / 2, w, h);
    }

    private Native.RECT ClampMove(int left, int top, int w, int h)
    {
        w = Math.Min(w, Display.Width);
        h = Math.Min(h, Display.Height);
        int x = Math.Clamp(left, 0, Display.Width - w), y = Math.Clamp(top, 0, Display.Height - h);
        return new Native.RECT(x, y, x + w, y + h);
    }

    /// <summary>Rectangle from a fixed corner to the cursor, honouring the shape lock and the monitor edges.</summary>
    private Native.RECT RectFrom(Point a, Point p)
    {
        double maxW = p.X >= a.X ? Display.Width - a.X : a.X, maxH = p.Y >= a.Y ? Display.Height - a.Y : a.Y;
        double w = Math.Min(Math.Abs(p.X - a.X), maxW), h = Math.Min(Math.Abs(p.Y - a.Y), maxH);
        if (_session.Aspect.Ratio is double r)
        {
            if (w / r > h) h = w / r; else w = h * r;
            if (w > maxW) { w = maxW; h = w / r; }
            if (h > maxH) { h = maxH; w = h * r; }
        }
        double x = p.X >= a.X ? a.X : a.X - w, y = p.Y >= a.Y ? a.Y : a.Y - h;
        return new Native.RECT((int)Math.Round(x), (int)Math.Round(y), (int)Math.Round(x + w), (int)Math.Round(y + h));
    }

    /// <summary>What a click selects: the shape-locked or exact box that best fits <paramref name="target"/>.</summary>
    private Native.RECT FitTo(Native.RECT target)
    {
        var a = _session.Aspect;
        if (ExactHere) return ExactAt(target.Left + target.Width / 2.0, target.Top + target.Height / 2.0, a);
        if (a.Ratio is not double r) return target;
        int w = target.Width, h = target.Height;
        if (w / (double)h > r) w = (int)(h * r); else h = (int)(w / r);
        return ClampMove(target.Left + (target.Width - w) / 2, target.Top + (target.Height - h) / 2, w & ~1, h & ~1);
    }

    /// <summary>A screen rectangle's part on this monitor, monitor-relative; null when it's (nearly) off this monitor.</summary>
    private Native.RECT? OnThisMonitor(Native.RECT screen)
    {
        var b = Display.Bounds;
        int l = Math.Max(screen.Left, b.Left) - b.Left, t = Math.Max(screen.Top, b.Top) - b.Top;
        int r = Math.Min(screen.Right, b.Right) - b.Left, btm = Math.Min(screen.Bottom, b.Bottom) - b.Top;
        return r - l >= 16 && btm - t >= 16 ? new Native.RECT(l, t, r, btm) : null;
    }

    /// <summary>The top capturable window under a monitor-relative point.</summary>
    private WindowInfo? WindowAt(Point px)
    {
        int sx = Display.Bounds.Left + (int)px.X, sy = Display.Bounds.Top + (int)px.Y;
        return _session.TopWindows.FirstOrDefault(w => sx >= w.Bounds.Left && sx < w.Bounds.Right && sy >= w.Bounds.Top && sy < w.Bounds.Bottom);
    }

    private static bool Inside(Native.RECT r, Point p) => p.X >= r.Left && p.X < r.Right && p.Y >= r.Top && p.Y < r.Bottom;

    private int CornerAt(Point px)
    {
        if (MySel is not { } s) return -1;
        double r = 12 * _scale;
        Point[] c = { new(s.Left, s.Top), new(s.Right, s.Top), new(s.Right, s.Bottom), new(s.Left, s.Bottom) };
        for (int i = 0; i < 4; i++) if (Math.Abs(px.X - c[i].X) <= r && Math.Abs(px.Y - c[i].Y) <= r) return i;
        return -1;
    }

    // ------------------------------------------------------------------ input

    private Point Px(MouseEventArgs e) { var p = e.GetPosition(_canvas); return new Point(p.X * _scale, p.Y * _scale); }

    public void OnModeChanged()
    {
        _drag = Drag.None;
        _hover = null;
        _hoverWindow = null;
        ShowCross(null);
        Cursor = _session.Mode == CaptureBarMode.Area ? Cursors.Cross : Cursors.Hand;
    }

    private void OnDown(object sender, MouseButtonEventArgs e)
    {
        if (OverBar) return;
        var p = Px(e);
        e.Handled = true;
        switch (_session.Mode)
        {
            case CaptureBarMode.Window:
                if (WindowAt(p) is not { } w) return;
                if (e.ClickCount == 2 && _session.PickedWindow?.Handle == w.Handle) _session.Confirm();
                else { _session.SelectWindow(this, w); _session.BringBarTo(this); }
                return;
            case CaptureBarMode.Screen:
                if (e.ClickCount == 2 && _session.Owner == this) _session.Confirm();
                else { _session.SelectScreen(this); _session.BringBarTo(this); }
                return;
        }
        if (e.ClickCount == 2 && MySel is { } s0 && Inside(s0, p)) { _session.Confirm(); return; }
        _startPx = p;
        _moved = false;
        _before = MySel;
        int corner = CornerAt(p);
        if (corner >= 0 && !ExactHere)
        {
            _drag = Drag.Resizing;
            var s = MySel!.Value;
            _anchorPx = corner switch { 0 => new Point(s.Right, s.Bottom), 1 => new Point(s.Left, s.Bottom), 2 => new Point(s.Left, s.Top), _ => new Point(s.Right, s.Top) };
        }
        else if (MySel is { } s && Inside(s, p)) { _drag = Drag.Moving; _startSel = s; }
        else { _drag = Drag.Drawing; _anchorPx = p; }
        CaptureMouse();
    }

    private void OnMove(object sender, MouseEventArgs e)
    {
        if (_session.Bar.IsMouseCaptureWithin) return; // dragging the bar by its grip
        var p = Px(e);
        if (_drag == Drag.None)
        {
            if (OverBar) { ShowCross(null); return; }
            switch (_session.Mode)
            {
                case CaptureBarMode.Area:
                    var hover = MySel == null && WindowAt(p) is { } w ? OnThisMonitor(w.Bounds) : null;
                    if (!Nullable.Equals(hover, _hover)) { _hover = hover; Redraw(); }
                    Cursor = CornerAt(p) is int c and >= 0 && !ExactHere ? (c is 0 or 2 ? Cursors.SizeNWSE : Cursors.SizeNESW)
                        : MySel is { } s && Inside(s, p) ? Cursors.SizeAll : Cursors.Cross;
                    ShowCross(MySel == null ? p : null);
                    break;
                case CaptureBarMode.Window:
                    var win = WindowAt(p);
                    if (win != _hoverWindow) { _hoverWindow = win; Redraw(); }
                    break;
            }
            return;
        }
        if (!_moved && (Math.Abs(p.X - _startPx.X) >= 6 || Math.Abs(p.Y - _startPx.Y) >= 6)) _moved = true;
        if (!_moved) return;
        int dx = (int)Math.Round(p.X - _startPx.X), dy = (int)Math.Round(p.Y - _startPx.Y);
        var rect = _drag switch
        {
            Drag.Moving => ClampMove(_startSel.Left + dx, _startSel.Top + dy, _startSel.Width, _startSel.Height),
            Drag.Drawing when ExactHere => ExactAt(p.X, p.Y, _session.Aspect),
            _ => RectFrom(_anchorPx, p),
        };
        _hover = null;
        ShowCross(null);
        _session.SelectArea(this, rect);
    }

    private void OnUp(object sender, MouseButtonEventArgs e)
    {
        if (_drag == Drag.None) return;
        var drag = _drag;
        _drag = Drag.None;
        ReleaseMouseCapture();
        var p = Px(e);
        // A click (under 6 px of movement) snaps to the window under the cursor, or the whole monitor.
        if (!_moved && drag == Drag.Drawing)
            _session.SelectArea(this, FitTo((WindowAt(p) is { } w ? OnThisMonitor(w.Bounds) : null) ?? new Native.RECT(0, 0, Display.Width, Display.Height)));
        if (MySel is { } s && (s.Width < 16 || s.Height < 16)) _session.ClearPick();
        else if (MySel != null) _session.BringBarTo(this);
        _hover = null;
        Redraw();
    }

    private void OnKey(object sender, KeyEventArgs e)
    {
        switch (e.Key)
        {
            case Key.Escape:
                if (_drag != Drag.None)
                {
                    _drag = Drag.None;
                    ReleaseMouseCapture();
                    if (_before is { } b) _session.SelectArea(this, b); else _session.ClearPick();
                }
                else _session.Finish(null);
                break;
            case Key.Enter:
                _session.Confirm();
                break;
            case Key.Left or Key.Right or Key.Up or Key.Down when _drag == Drag.None && MySel is { } s:
            {
                int step = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift) ? 10 : 1;
                int dx = e.Key == Key.Left ? -step : e.Key == Key.Right ? step : 0, dy = e.Key == Key.Up ? -step : e.Key == Key.Down ? step : 0;
                _session.SelectArea(this, ClampMove(s.Left + dx, s.Top + dy, s.Width, s.Height));
                break;
            }
            default:
                return;
        }
        e.Handled = true;
    }

    // ------------------------------------------------------------------ drawing (DIPs = px / scale)

    private void ShowCross(Point? px)
    {
        if (px is not Point cp || _session.Mode != CaptureBarMode.Area)
        {
            _crossH.Visibility = _crossV.Visibility = Visibility.Collapsed;
            return;
        }
        double k = 1 / _scale, W = _canvas.ActualWidth, H = _canvas.ActualHeight;
        _crossH.X1 = 0; _crossH.X2 = W; _crossH.Y1 = _crossH.Y2 = Math.Round(cp.Y * k) + 0.5;
        _crossV.Y1 = 0; _crossV.Y2 = H; _crossV.X1 = _crossV.X2 = Math.Round(cp.X * k) + 0.5;
        _crossH.Visibility = _crossV.Visibility = Visibility.Visible;
    }

    /// <summary>Dims everything but the pick and draws its frame, handles and size badge.</summary>
    public void Redraw()
    {
        double W = _canvas.ActualWidth, H = _canvas.ActualHeight;
        if (W <= 0) return;
        double k = 1 / _scale;
        Native.RECT? hole = null, frame = null, dashed = null;
        string? badge = null;
        bool handles = false, inset = false;
        switch (_session.Mode)
        {
            case CaptureBarMode.Area:
                if (MySel is { } s)
                {
                    hole = frame = s;
                    handles = !ExactHere;
                    var a = _session.Aspect;
                    badge = $"{s.Width} x {s.Height}" + (a.ExactW == s.Width && a.ExactH == s.Height ? $"  {a.Label} exact" : "");
                }
                else if (_hover is { } hv && _drag == Drag.None)
                {
                    hole = dashed = hv;
                    badge = $"{hv.Width} x {hv.Height}, click to use this window's area";
                }
                break;
            case CaptureBarMode.Window:
                var picked = _session.PickedWindow is { } pw ? OnThisMonitor(pw.Bounds) : null;
                var hovered = _hoverWindow is { } hw && hw.Handle != _session.PickedWindow?.Handle ? OnThisMonitor(hw.Bounds) : null;
                hole = hovered ?? picked;
                frame = picked;
                dashed = hovered;
                var named = hovered != null ? _hoverWindow : picked != null ? _session.PickedWindow : null;
                if (named != null) badge = $"{named.Title} · {named.Bounds.Width} x {named.Bounds.Height}";
                break;
            case CaptureBarMode.Screen when _session.Owner == this:
                hole = frame = new Native.RECT(0, 0, Display.Width, Display.Height);
                inset = true;
                badge = $"Display {Display.Index} · {Display.Width} x {Display.Height}";
                break;
        }

        Rect? holeDip = hole is { } hr ? new Rect(hr.Left * k, hr.Top * k, hr.Width * k, hr.Height * k) : null;
        if (_drawn != (holeDip, W, H))
        {
            // Only rebuilt when the pick changes: these windows are full-screen and layered.
            var full = new RectangleGeometry(new Rect(0, 0, W, H));
            _dim.Data = holeDip is { } hd ? new CombinedGeometry(GeometryCombineMode.Exclude, full, new RectangleGeometry(hd)) : (Geometry)full;
            _drawn = (holeDip, W, H);
        }

        _frame.Visibility = frame is null ? Visibility.Collapsed : Visibility.Visible;
        if (frame is { } f)
        {
            _frame.StrokeThickness = inset ? 3 : 2;
            if (inset) Place(_frame, 0, 0, W, H); // inside the monitor edge
            else Place(_frame, f.Left * k - 1, f.Top * k - 1, f.Width * k + 2, f.Height * k + 2);
        }
        _hoverRect.Visibility = dashed is null ? Visibility.Collapsed : Visibility.Visible;
        if (dashed is { } d) Place(_hoverRect, d.Left * k, d.Top * k, d.Width * k, d.Height * k);

        for (int i = 0; i < 4; i++) _handles[i].Visibility = handles ? Visibility.Visible : Visibility.Collapsed;
        if (handles && frame is { } hf)
        {
            Point[] c = { new(hf.Left * k, hf.Top * k), new(hf.Right * k, hf.Top * k), new(hf.Right * k, hf.Bottom * k), new(hf.Left * k, hf.Bottom * k) };
            for (int i = 0; i < 4; i++) { Canvas.SetLeft(_handles[i], c[i].X - 5); Canvas.SetTop(_handles[i], c[i].Y - 5); }
        }

        _badge.Visibility = badge == null ? Visibility.Collapsed : Visibility.Visible;
        if (badge == null || hole is not { } at) return;
        _badgeText.Text = badge;
        _badge.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        var size = _badge.DesiredSize;
        double bx = at.Left * k + (inset ? 12 : 0), by = inset ? H - size.Height - 12 : at.Top * k - size.Height - 6;
        if (!inset && by < 4) by = at.Top * k + 6; // no room above: inside the top edge
        Canvas.SetLeft(_badge, Math.Clamp(bx, 4, Math.Max(4, W - size.Width - 4)));
        Canvas.SetTop(_badge, by);
    }

    private static void Place(FrameworkElement e, double x, double y, double w, double h)
    {
        Canvas.SetLeft(e, x);
        Canvas.SetTop(e, y);
        e.Width = Math.Max(0, w);
        e.Height = Math.Max(0, h);
    }
}
