using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Shapes;
using Framelock.Audio;
using NAudio.CoreAudioApi;

namespace Framelock.Ui;

/// <summary>What the capture bar shows about audio and output, pushed about 30 times a second.</summary>
public readonly record struct CaptureBarAudioState(
    bool MicEnabled, bool MicMuted, bool MicUnavailable, string MicName, string? MicDeviceId, float MicLevel,
    bool DesktopEnabled, bool DesktopMuted, bool DesktopUnavailable, float DesktopLevel,
    int Fps, string OutputInfo);

/// <summary>
/// The floating capture bar: mode, microphone, system audio, frame rate, Record and close, a helper strip below it,
/// and an audio warning when the take would be silent or voiceless. Raises events; the session applies them.
/// </summary>
public sealed class CaptureBarControl : StackPanel
{
    private const string GlyphMic = "", GlyphMicOff = "", GlyphWarning = "", GlyphSpeaker = "", GlyphSpeakerOff = "";
    private const float SignalLevel = 0.00316f; // -50 dB: the mic icon turns green while you speak
    private static readonly SolidColorBrush WarnBgSevere = Frozen(Color.FromArgb(0x30, 0xFF, 0x3B, 0x4E));
    private static readonly SolidColorBrush WarnBgMild = Frozen(Color.FromArgb(0x30, 0xFB, 0xBF, 0x24));

    private static SolidColorBrush Frozen(Color c) { var b = new SolidColorBrush(c); b.Freeze(); return b; }

    public event Action<CaptureBarMode>? ModeChanged;
    public event Action<int>? AspectChosen;
    public event Action<string?, string?>? MicDeviceChosen;
    public event Action? LastAreaClicked, MicToggleClicked, MicOffClicked, DesktopToggleClicked, FpsClicked, RecordClicked, CloseClicked;

    private readonly RadioButton[] _modes = new RadioButton[3];
    private readonly Button _micButton, _micNameButton, _desktopButton, _fpsButton, _record, _lastArea;
    private readonly TextBlock _micGlyph, _micName, _desktopGlyph, _desktopLabel, _fpsText, _hint, _warnText, _warnGlyph;
    private readonly ProgressBar _micMeter, _desktopMeter;
    private readonly Ellipse _fpsDot;
    private readonly StackPanel _aspectRow = new() { Orientation = Orientation.Horizontal };
    private readonly Border _aspectBox, _warn;
    private CaptureBarAudioState _audio;
    private CaptureBarMode _mode;
    private bool _updating, _lastAreaAvailable;
    private Point _gripStart;
    private double _gripLeft, _gripTop;

    /// <summary>The user dragged the bar; the host stops placing it automatically.</summary>
    public bool UserMoved { get; private set; }

    public CaptureBarControl()
    {
        Orientation = Orientation.Vertical;
        Cursor = Cursors.Arrow;
        TextElement.SetFontFamily(this, (FontFamily)Application.Current.FindResource("UiFont"));

        // ---- row 1: the bar
        var grip = new Border
        {
            Background = Brushes.Transparent, Cursor = Cursors.SizeAll, Padding = new Thickness(6, 0, 6, 0), ToolTip = "Drag to move",
            Child = new TextBlock { Text = "⋮⋮", FontSize = 14, Foreground = Placement.Res("TextMutedBrush"), VerticalAlignment = VerticalAlignment.Center },
        };
        grip.MouseLeftButtonDown += (_, e) =>
        {
            if (Parent is not Canvas c) return;
            _gripStart = e.GetPosition(c);
            _gripLeft = double.IsNaN(Canvas.GetLeft(this)) ? 0 : Canvas.GetLeft(this);
            _gripTop = double.IsNaN(Canvas.GetTop(this)) ? 0 : Canvas.GetTop(this);
            grip.CaptureMouse();
            e.Handled = true;
        };
        grip.MouseMove += (_, e) =>
        {
            if (!grip.IsMouseCaptured || Parent is not Canvas c) return;
            var p = e.GetPosition(c);
            MoveTo(c, _gripLeft + p.X - _gripStart.X, _gripTop + p.Y - _gripStart.Y);
            UserMoved = true;
        };
        grip.MouseLeftButtonUp += (_, e) => { grip.ReleaseMouseCapture(); e.Handled = true; };

        var modeRow = new StackPanel { Orientation = Orientation.Horizontal };
        (string Glyph, string Label, string Tip)[] modes =
        {
            ("", "Area", "Drag a rectangle to record"), ("", "Window", "Record one window"), ("", "Screen", "Record a whole monitor"),
        };
        for (int i = 0; i < modes.Length; i++)
        {
            var mode = (CaptureBarMode)i;
            var content = new StackPanel { Orientation = Orientation.Horizontal };
            content.Children.Add(new TextBlock { Text = modes[i].Glyph, FontFamily = Placement.IconFont, FontSize = 13, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 6, 0) });
            content.Children.Add(new TextBlock { Text = modes[i].Label, FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center });
            var rb = new RadioButton { Style = StyleOf("SegmentedRadio"), GroupName = "CaptureMode", Content = content, Padding = new Thickness(10, 5, 11, 5), Focusable = false, Cursor = Cursors.Hand, ToolTip = modes[i].Tip, IsChecked = i == 0 };
            rb.Checked += (_, _) => { if (!_updating) ModeChanged?.Invoke(mode); };
            _modes[i] = rb;
            modeRow.Children.Add(rb);
        }
        var modeBox = new Border { Background = Placement.Res("Bg2Brush"), CornerRadius = new CornerRadius(8), Padding = new Thickness(3), Child = modeRow, VerticalAlignment = VerticalAlignment.Center };

        // Microphone: toggle, device picker and level (clicking while unavailable opens the mic menu).
        _micGlyph = Glyph(GlyphMic);
        _micButton = IconButton(_micGlyph, () => { if (_audio.MicEnabled && _audio.MicUnavailable) OpenMicMenu(); else MicToggleClicked?.Invoke(); });
        _micName = new TextBlock { FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        var chevron = new TextBlock { Text = "▾", FontSize = 10, Foreground = Placement.Res("TextMutedBrush"), Margin = new Thickness(4, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        var nameGrid = new Grid();
        nameGrid.ColumnDefinitions.Add(new ColumnDefinition());
        nameGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(chevron, 1);
        nameGrid.Children.Add(_micName);
        nameGrid.Children.Add(chevron);
        _micNameButton = new Button
        {
            Style = StyleOf("GhostButton"), BorderThickness = new Thickness(0), Padding = new Thickness(5, 1, 5, 1), Content = nameGrid,
            HorizontalContentAlignment = HorizontalAlignment.Stretch, Focusable = false, Cursor = Cursors.Hand, ToolTip = "Choose a microphone",
        };
        _micNameButton.Click += (_, _) => OpenMicMenu();
        _micMeter = Meter();
        var micStack = Stacked(_micNameButton, _micMeter, 168);

        // System audio: toggle and level.
        _desktopGlyph = Glyph(GlyphSpeaker);
        _desktopButton = IconButton(_desktopGlyph, () => DesktopToggleClicked?.Invoke());
        _desktopLabel = new TextBlock { FontSize = 12, Margin = new Thickness(5, 2, 5, 1), TextTrimming = TextTrimming.CharacterEllipsis };
        _desktopMeter = Meter();
        var desktopStack = Stacked(_desktopLabel, _desktopMeter, 76);

        // Frame rate pill: tap to cycle 60, 120, 30.
        _fpsDot = new Ellipse { Width = 6, Height = 6, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 6, 0) };
        _fpsText = new TextBlock { FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12, VerticalAlignment = VerticalAlignment.Center, Foreground = Placement.Res("TextBrush") };
        var fpsContent = new StackPanel { Orientation = Orientation.Horizontal };
        fpsContent.Children.Add(_fpsDot);
        fpsContent.Children.Add(_fpsText);
        _fpsButton = new Button { Style = StyleOf("GhostButton"), Content = fpsContent, Padding = new Thickness(10, 4, 10, 4), Focusable = false, Cursor = Cursors.Hand, VerticalAlignment = VerticalAlignment.Center };
        _fpsButton.Click += (_, _) => FpsClicked?.Invoke();

        var recContent = new StackPanel { Orientation = Orientation.Horizontal };
        recContent.Children.Add(new Ellipse { Width = 8, Height = 8, Fill = Brushes.White, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 7, 0) });
        recContent.Children.Add(new TextBlock { Text = "Record", VerticalAlignment = VerticalAlignment.Center });
        _record = new Button { Style = StyleOf("DangerButton"), Content = recContent, Padding = new Thickness(14, 6, 15, 6), Margin = new Thickness(8, 0, 2, 0), Focusable = false, Cursor = Cursors.Hand, VerticalAlignment = VerticalAlignment.Center };
        ToolTipService.SetShowOnDisabled(_record, true);
        _record.Click += (_, _) => RecordClicked?.Invoke();

        var close = IconButton(new TextBlock { Text = "", FontFamily = Placement.IconFont, FontSize = 11 }, () => CloseClicked?.Invoke());
        close.ToolTip = "Cancel (Esc)";
        close.Margin = new Thickness(2, 0, 0, 0);

        var bar = new StackPanel { Orientation = Orientation.Horizontal };
        foreach (var part in new UIElement[]
        {
            grip, modeBox, Divider(), _micButton, micStack, Divider(), _desktopButton, desktopStack, Divider(), _fpsButton, _record, close,
        }) bar.Children.Add(part);
        Children.Add(new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0xEE, 0x16, 0x18, 0x1D)), BorderBrush = Placement.Res("StrokeBrush"), BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14), Padding = new Thickness(4, 5, 6, 5), Child = bar, HorizontalAlignment = HorizontalAlignment.Center,
            Effect = new DropShadowEffect { BlurRadius = 18, ShadowDepth = 3, Opacity = 0.5, Color = Colors.Black },
        });

        // ---- row 2: helper strip (shapes and Last area in Area mode, a hint everywhere)
        _aspectBox = new Border { Background = Placement.Res("Bg2Brush"), CornerRadius = new CornerRadius(7), Padding = new Thickness(2), Child = _aspectRow, VerticalAlignment = VerticalAlignment.Center };
        _lastArea = new Button
        {
            Style = StyleOf("GhostButton"), Content = "Last area", FontSize = 12, Padding = new Thickness(9, 2, 9, 2), Margin = new Thickness(6, 0, 0, 0),
            Focusable = false, Cursor = Cursors.Hand, VerticalAlignment = VerticalAlignment.Center, ToolTip = "Select the area you recorded last time",
        };
        _lastArea.Click += (_, _) => LastAreaClicked?.Invoke();
        _hint = new TextBlock { FontSize = 12, Foreground = Placement.Res("TextDimBrush"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 0, 2, 0) };
        var helper = new StackPanel { Orientation = Orientation.Horizontal };
        helper.Children.Add(_aspectBox);
        helper.Children.Add(_lastArea);
        helper.Children.Add(_hint);
        Children.Add(new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(0xD8, 0x11, 0x13, 0x18)), CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 4, 10, 4),
            Margin = new Thickness(0, 6, 0, 0), HorizontalAlignment = HorizontalAlignment.Center, Child = helper,
        });

        // ---- row 3: audio warning, only when this take would be silent or voiceless
        _warnGlyph = new TextBlock { Text = GlyphWarning, FontFamily = Placement.IconFont, FontSize = 12, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) };
        _warnText = new TextBlock { FontSize = 12, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        var warnRow = new StackPanel { Orientation = Orientation.Horizontal };
        warnRow.Children.Add(_warnGlyph);
        warnRow.Children.Add(_warnText);
        _warn = new Border
        {
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 4, 12, 4), Margin = new Thickness(0, 6, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Center, Child = warnRow, Visibility = Visibility.Collapsed,
        };
        Children.Add(_warn);

        SetMode(CaptureBarMode.Area);
    }

    // ------------------------------------------------------------------ state from the session

    public void SetMode(CaptureBarMode mode)
    {
        _mode = mode;
        _updating = true;
        _modes[(int)mode].IsChecked = true;
        _updating = false;
        bool area = mode == CaptureBarMode.Area;
        _aspectBox.Visibility = area && _aspectRow.Children.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        _lastArea.Visibility = area && _lastAreaAvailable ? Visibility.Visible : Visibility.Collapsed;
        _hint.Text = mode switch
        {
            CaptureBarMode.Area => "Drag to select, click window to snap, Enter to record",
            CaptureBarMode.Window => "Click a window to select, double-click or Enter to record",
            _ => "Click a monitor or press Enter to record full screen",
        };
        _hint.Margin = new Thickness(area ? 10 : 2, 0, 2, 0);
    }

    /// <summary>Shape choices for the area box (Free first).</summary>
    public void SetAspects(IReadOnlyList<string> labels, int selected, bool lastAreaAvailable)
    {
        _aspectRow.Children.Clear();
        for (int i = 0; i < labels.Count; i++)
        {
            int index = i;
            var rb = new RadioButton { Style = StyleOf("SegmentedRadio"), GroupName = "CaptureAspect", Content = labels[i], FontSize = 12, Padding = new Thickness(8, 2, 8, 2), Focusable = false, Cursor = Cursors.Hand, IsChecked = i == selected };
            rb.Checked += (_, _) => { if (!_updating) AspectChosen?.Invoke(index); };
            _aspectRow.Children.Add(rb);
        }
        _lastAreaAvailable = lastAreaAvailable;
        SetMode(_mode);
    }

    public void SetAspectIndex(int index)
    {
        if (index < 0 || index >= _aspectRow.Children.Count) return;
        _updating = true;
        ((RadioButton)_aspectRow.Children[index]).IsChecked = true;
        _updating = false;
    }

    public void SetSelectionState(bool canRecord, string? selectionSummary)
    {
        _record.IsEnabled = canRecord;
        _record.ToolTip = canRecord
            ? selectionSummary is { Length: > 0 } s ? $"Record {s} (Enter)" : "Start recording (Enter)"
            : _mode switch
            {
                CaptureBarMode.Area => "Drag an area on screen first",
                CaptureBarMode.Window => "Click a window first",
                _ => "Click a monitor first",
            };
    }

    public void UpdateAudio(in CaptureBarAudioState a)
    {
        _audio = a;
        bool micLive = a.MicEnabled && !a.MicMuted && !a.MicUnavailable;
        (string glyph, string glyphBrush, string name, string nameBrush, string tip) = !a.MicEnabled
            ? (GlyphMicOff, "RecBrush", "Mic off", "TextMutedBrush", "Microphone is off. Click to turn it on.")
            : a.MicUnavailable
                ? (GlyphWarning, "RecBrush", "Mic unavailable", "RecBrush", "Microphone unavailable. Check the connection or pick another mic.")
                : a.MicMuted
                    ? (GlyphMicOff, "RecBrush", "Mic muted", "WarnBrush", "Microphone is muted. Click to unmute.")
                    : (GlyphMic, a.MicLevel > SignalLevel ? "GoodBrush" : "TextBrush", a.MicName, "TextBrush", "Microphone is live. Click to mute.");
        _micGlyph.Text = glyph;
        _micGlyph.Foreground = Placement.Res(glyphBrush);
        _micName.Text = name;
        _micName.Foreground = Placement.Res(nameBrush);
        _micButton.ToolTip = tip;
        _micNameButton.ToolTip = micLive ? $"{a.MicName} (click to switch microphone)" : "Choose a microphone";
        var micVal = micLive ? LevelToMeter.ToFraction(a.MicLevel) : 0;
        if (Math.Abs(_micMeter.Value - micVal) >= 0.0025 || (micVal == 0 && _micMeter.Value != 0)) _micMeter.Value = micVal;

        bool desktopLive = a.DesktopEnabled && !a.DesktopMuted && !a.DesktopUnavailable;
        _desktopGlyph.Text = desktopLive ? GlyphSpeaker : GlyphSpeakerOff;
        _desktopGlyph.Foreground = Placement.Res(desktopLive ? "TextBrush" : "RecBrush");
        _desktopLabel.Text = !a.DesktopEnabled ? "Off" : a.DesktopUnavailable ? "Unavailable" : a.DesktopMuted ? "Muted" : "System";
        _desktopLabel.Foreground = Placement.Res(desktopLive ? "TextBrush" : "TextMutedBrush");
        _desktopButton.ToolTip = !a.DesktopEnabled ? "System audio is off. Click to turn it on."
            : a.DesktopUnavailable ? "System audio is unavailable. Check your playback device."
            : a.DesktopMuted ? "System audio is muted. Click to unmute." : "System audio is live. Click to mute.";
        var deskVal = desktopLive ? LevelToMeter.ToFraction(a.DesktopLevel) : 0;
        if (Math.Abs(_desktopMeter.Value - deskVal) >= 0.0025 || (deskVal == 0 && _desktopMeter.Value != 0)) _desktopMeter.Value = deskVal;

        _fpsText.Text = $"{a.Fps} fps";
        _fpsDot.Fill = Placement.Res(a.Fps >= 60 ? "GoodBrush" : "TextMutedBrush");
        _fpsButton.ToolTip = $"{(a.OutputInfo.Length > 0 ? a.OutputInfo : $"{a.Fps} fps")} (click to switch 30 / 60 / 120)";

        bool desktopSilent = !a.DesktopEnabled || a.DesktopMuted || a.DesktopUnavailable;
        (string? warn, bool severe) = a.MicEnabled && a.MicUnavailable ? ("Microphone unavailable: check connection or pick another mic above", true)
            : (!a.MicEnabled || a.MicMuted) && desktopSilent ? ("All audio is muted or off: this video will have no sound", true)
            : a.MicEnabled && a.MicMuted ? ("Microphone is muted: click the mic icon above to unmute", false)
            : ((string?)null, true);
        _warn.Visibility = warn == null ? Visibility.Collapsed : Visibility.Visible;
        if (warn == null) return;
        var brush = Placement.Res(severe ? "RecBrush" : "WarnBrush");
        _warn.BorderBrush = brush;
        _warn.Background = severe ? WarnBgSevere : WarnBgMild;
        _warnText.Text = warn;
        _warnText.Foreground = _warnGlyph.Foreground = brush;
    }

    /// <summary>Moves the bar inside its canvas (the monitor), never past an edge.</summary>
    public void MoveTo(Canvas c, double x, double y)
    {
        Canvas.SetLeft(this, Math.Clamp(x, 0, Math.Max(0, c.ActualWidth - ActualWidth)));
        Canvas.SetTop(this, Math.Clamp(y, 0, Math.Max(0, c.ActualHeight - ActualHeight)));
    }

    private void OpenMicMenu()
    {
        var menu = new ContextMenu { PlacementTarget = _micNameButton, Placement = PlacementMode.Bottom };
        void Add(string header, bool isCheckable, bool isChecked, Action click)
        {
            var item = new MenuItem { Header = header.Replace("_", "__"), IsCheckable = isCheckable, IsChecked = isCheckable && isChecked };
            item.Click += (_, _) => click();
            menu.Items.Add(item);
        }
        bool on = _audio.MicEnabled;
        Add("System default", true, on && string.IsNullOrEmpty(_audio.MicDeviceId), () => MicDeviceChosen?.Invoke(null, null));
        foreach (var d in AudioDevices.Get(DataFlow.Capture))
            Add(d.ToString(), true, on && d.Id == _audio.MicDeviceId, () => MicDeviceChosen?.Invoke(d.Id, d.Name));
        menu.Items.Add(new Separator());
        if (on)
        {
            Add(_audio.MicMuted ? "Unmute microphone" : "Mute microphone", false, false, () => MicToggleClicked?.Invoke());
            Add("Turn microphone off", false, false, () => MicOffClicked?.Invoke());
        }
        else Add("Turn microphone on", false, false, () => MicToggleClicked?.Invoke());
        menu.IsOpen = true;
    }

    // ------------------------------------------------------------------ building blocks

    private static Style StyleOf(string key) => (Style)Application.Current.FindResource(key);

    private static TextBlock Glyph(string glyph) => new() { Text = glyph, FontFamily = Placement.IconFont, FontSize = 15 };

    private static Button IconButton(object content, Action click)
    {
        var b = new Button { Style = StyleOf("IconButton"), Width = 30, Height = 30, Content = content, Focusable = false, Cursor = Cursors.Hand, VerticalAlignment = VerticalAlignment.Center };
        b.Click += (_, _) => click();
        return b;
    }

    private static ProgressBar Meter() => new() { Style = StyleOf("MeterBar"), Height = 5, Margin = new Thickness(5, 3, 5, 0), IsHitTestVisible = false };

    private static StackPanel Stacked(FrameworkElement top, FrameworkElement meter, double width)
    {
        var s = new StackPanel { Width = width, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0, 0, 0) };
        s.Children.Add(top);
        s.Children.Add(meter);
        return s;
    }

    private static Border Divider() => new() { Width = 1, Background = Placement.Res("StrokeBrush"), Margin = new Thickness(8, 4, 8, 4) };

    // ------------------------------------------------------------------ previews (--capturebarshot)

    /// <summary>Dev aid: renders the bar in four states to PNGs, laid out off-screen. Nothing appears on screen.</summary>
    internal static void RenderPreviews(string outputDir)
    {
        System.IO.Directory.CreateDirectory(outputDir);
        var labels = new[] { "Free", "16:9", "9:16", "1080p", "1440p" };
        var ready = new CaptureBarAudioState(true, false, false, "USB Microphone", "mic", 0.12f, true, false, false, 0.04f, 60, "2560×1440 · 60 fps · NVENC H.264");
        void Shot(string file, CaptureBarAudioState audio, bool canRecord)
        {
            var bar = new CaptureBarControl();
            bar.SetAspects(labels, 0, lastAreaAvailable: true);
            bar.UpdateAudio(audio);
            bar.SetSelectionState(canRecord, canRecord ? "1920 x 1080 area" : null);
            Placement.RenderOffscreen(bar, System.IO.Path.Combine(outputDir, file));
        }
        Shot("capture-bar-ready.png", ready, false);
        Shot("capture-bar-selected.png", ready, true);
        Shot("capture-bar-muted.png", ready with { MicMuted = true, MicLevel = 0 }, true);
        Shot("capture-bar-no-mic.png", ready with { MicUnavailable = true, MicLevel = 0 }, true);
    }
}
