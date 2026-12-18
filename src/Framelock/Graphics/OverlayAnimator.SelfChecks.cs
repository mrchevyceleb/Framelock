using Framelock.Core;

namespace Framelock.Graphics;

public sealed partial class OverlayAnimator
{
    private const int CheckW = 1920, CheckH = 1080;
    private const double FrameSec = 1 / 60.0;

    /// <summary>Drives one overlay through an animator at 60 fps, with the recording clock starting at zero.</summary>
    private sealed class Rig(OverlayItem item)
    {
        public readonly OverlayAnimator Animator = new();
        public readonly OverlayItem Item = item;
        public double Clock;

        public OverlayFrameTransform? Step(double dt = FrameSec)
        {
            Clock += dt;
            var s = OverlayState.From(Item);
            Animator.Advance(new[] { s }, Clock, Clock);
            return Animator.TryGetTransform(s, CheckW, CheckH, out var t) ? t : null;
        }

        /// <summary>Runs whole frames for <paramref name="seconds"/> and returns every frame, null where hidden.</summary>
        public List<OverlayFrameTransform?> Run(double seconds)
        {
            var frames = new List<OverlayFrameTransform?>();
            for (int i = 0, n = (int)Math.Round(seconds / FrameSec); i < n; i++) frames.Add(Step());
            return frames;
        }

        public System.Windows.Rect Rest => OverlayLayout.GetRect(Item, CheckW, CheckH);
    }

    private static OverlayItem Card(OverlayAnimation animation, OverlayAnchor anchor = OverlayAnchor.BottomRight, bool visible = true) =>
        new() { Kind = OverlayKind.Image, Animation = animation, Anchor = anchor, Visible = visible, Width = 0.2, AnimationDuration = 0.45, MotionBlur = 0.75 };

    private static void Check(bool pass, string what)
    {
        if (!pass) throw new InvalidOperationException("Overlay animation check failed: " + what);
    }

    /// <summary>Index of the frame <paramref name="seconds"/> into a <see cref="Rig.Run"/>.</summary>
    private static int At(double seconds) => (int)Math.Round(seconds / FrameSec) - 1;

    private static bool HasBlur(OverlayFrameTransform t) => t.BlurPxX != 0 || t.BlurPxY != 0 || t.ZoomBlur != 0;

    private static bool IsFinite(OverlayFrameTransform t) =>
        new[] { t.X, t.Y, t.W, t.H, t.Opacity, t.BlurPxX, t.BlurPxY, t.ZoomBlur }.All(double.IsFinite);

    /// <summary>Self-test for the animation maths. Throws on the first failure.</summary>
    internal static void RunSelfChecks()
    {
        CheckStartupAndToggle();
        CheckReversal();
        CheckStyles();
        CheckSlideInEdges();
        CheckIntervalAndPreview();
        CheckPruneAndMigration();
    }

    private static void CheckStartupAndToggle()
    {
        var rig = new Rig(Card(OverlayAnimation.RiseUp));
        var first = rig.Step();
        Check(first is { } f && f.Y == rig.Rest.Y && f.Opacity == 1 && !HasBlur(f), "an overlay already shown at startup appears at rest");
        var hidden = new Rig(Card(OverlayAnimation.RiseUp, visible: false));
        Check(hidden.Step() == null, "an overlay hidden at startup stays hidden");

        rig.Item.Visible = false;
        var exit = rig.Run(0.6);
        Check(exit.Any(t => t is { } x && x.BlurPxY > 0 && x.Opacity is > 0 and < 1), "toggling off moves down with motion blur");
        Check(exit.Zip(exit.Skip(1)).All(p => p.Second == null || p.First is { } a && p.Second.Value.Y >= a.Y), "toggling off moves steadily away");
        Check(exit[^1] == null, "toggling off ends hidden");

        rig.Item.Visible = true;
        var enter = rig.Run(0.6);
        Check(enter.Any(t => t is { } x && x.BlurPxY < 0 && x.Opacity is > 0 and < 1), "toggling on rises with motion blur");
        Check(enter[^1] is { } end && end.Y == rig.Rest.Y && end.Opacity == 1 && !HasBlur(end), "toggling on ends at rest with no blur");
    }

    private static void CheckReversal()
    {
        foreach (bool fromEnter in new[] { true, false })
        {
            var rig = new Rig(Card(OverlayAnimation.RiseUp, visible: !fromEnter));
            rig.Step();
            rig.Item.Visible = fromEnter;
            rig.Run(0.15);
            var before = rig.Step(0);
            rig.Item.Visible = !fromEnter;
            var after = rig.Step(0);
            Check(before is { } b && after is { } a && Math.Abs(b.Y - a.Y) < 1e-6 && Math.Abs(b.Opacity - a.Opacity) < 1e-6,
                $"reversing mid-{(fromEnter ? "entrance" : "exit")} keeps the overlay in place");
            Check(Math.Sign(before!.Value.BlurPxY) == -Math.Sign(after!.Value.BlurPxY), "reversing flips the streak direction");
        }
    }

    private static void CheckStyles()
    {
        // Signs of the mid-entrance offset from rest (x, y, width) and of the streak (x, y, zoom), which points toward rest.
        var expected = new (OverlayAnimation Style, int X, int Y, int W, int BlurX, int BlurY, int Zoom)[]
        {
            (OverlayAnimation.Fade, 0, 0, 0, 0, 0, 0), (OverlayAnimation.RiseUp, 0, 1, 0, 0, -1, 0), (OverlayAnimation.DropDown, 0, -1, 0, 0, 1, 0),
            (OverlayAnimation.SlideIn, 1, 0, 0, -1, 0, 0), (OverlayAnimation.SlideFromLeft, -1, 0, 0, 1, 0, 0),
            (OverlayAnimation.SlideFromRight, 1, 0, 0, -1, 0, 0), (OverlayAnimation.SlideFromBottom, 0, 1, 0, 0, -1, 0),
            (OverlayAnimation.SlideFromTop, 0, -1, 0, 0, 1, 0), (OverlayAnimation.PushIn, 1, 1, -1, 0, 0, 1),
        };
        foreach (var (style, sx, sy, sw, bx, by, bz) in expected)
        {
            foreach (double blur in new[] { 0.75, 0.0 })
            {
                var rig = new Rig(Card(style, visible: false));
                rig.Item.MotionBlur = blur;
                rig.Step();
                rig.Item.Visible = true;
                var mid = rig.Run(0.12)[^1];
                var r = rig.Rest;
                Check(mid is { } m && IsFinite(m) && m.Opacity is > 0 and <= 1, $"{style} is part way in");
                var t = mid!.Value;
                Check(Math.Sign(Math.Round(t.X - r.X, 3)) == sx && Math.Sign(Math.Round(t.Y - r.Y, 3)) == sy && Math.Sign(Math.Round(t.W - r.Width, 3)) == sw,
                    $"{style} starts from the expected side");
                if (style == OverlayAnimation.Fade) Check(t.Opacity < 1, "Fade is part way in");
                if (blur == 0) Check(!HasBlur(t), $"{style} has no blur at 0% motion blur");
                else Check(Math.Sign(t.BlurPxX) == bx && Math.Sign(t.BlurPxY) == by && Math.Sign(t.ZoomBlur) == bz, $"{style} streaks along its motion");
                var rest = rig.Run(0.6)[^1];
                Check(rest is { } e && e.X == r.X && e.Y == r.Y && e.W == r.Width && e.Opacity == 1 && !HasBlur(e), $"{style} settles at rest with no blur");
            }
        }
        var none = new Rig(Card(OverlayAnimation.None, visible: false));
        none.Step();
        none.Item.Visible = true;
        Check(none.Step() is { } n && n.Y == none.Rest.Y && n.Opacity == 1 && !HasBlur(n), "None appears at once");
        none.Item.Visible = false;
        Check(none.Step() == null, "None hides at once");
    }

    private static void CheckSlideInEdges()
    {
        var anchors = new (OverlayAnchor Anchor, double X, double Y, OverlayAnimation Edge)[]
        {
            (OverlayAnchor.TopLeft, 0, 0, OverlayAnimation.SlideFromLeft), (OverlayAnchor.MiddleLeft, 0, 0, OverlayAnimation.SlideFromLeft),
            (OverlayAnchor.BottomRight, 0, 0, OverlayAnimation.SlideFromRight), (OverlayAnchor.TopRight, 0, 0, OverlayAnimation.SlideFromRight),
            (OverlayAnchor.TopCenter, 0, 0, OverlayAnimation.SlideFromTop), (OverlayAnchor.BottomCenter, 0, 0, OverlayAnimation.SlideFromBottom),
            (OverlayAnchor.Center, 0, 0, OverlayAnimation.SlideFromBottom), (OverlayAnchor.Custom, 0.02, 0.45, OverlayAnimation.SlideFromLeft),
            (OverlayAnchor.Custom, 0.78, 0.40, OverlayAnimation.SlideFromRight), (OverlayAnchor.Custom, 0.40, 0.02, OverlayAnimation.SlideFromTop),
            (OverlayAnchor.Custom, 0.40, 0.90, OverlayAnimation.SlideFromBottom),
        };
        foreach (var (anchor, x, y, edge) in anchors)
        {
            OverlayFrameTransform? Mid(OverlayAnimation style)
            {
                var rig = new Rig(Card(style, anchor, visible: false));
                rig.Item.X = x;
                rig.Item.Y = y;
                rig.Step();
                rig.Item.Visible = true;
                return rig.Run(0.1)[^1];
            }
            Check(Mid(OverlayAnimation.SlideIn) == Mid(edge), $"Slide in from {anchor} ({x}, {y}) uses {edge}");
        }
    }

    private static void CheckIntervalAndPreview()
    {
        // 3 s every 10 s: the exit starts 0.45 s early so the overlay is gone when its slot ends.
        var item = Card(OverlayAnimation.RiseUp);
        item.ShowMode = OverlayShowMode.Interval;
        item.IntervalSeconds = 10;
        item.DurationSeconds = 3;
        var rig = new Rig(item);
        var slot = rig.Run(3.1);
        Check(slot[At(1.0)] is { } shown && shown.Opacity == 1 && !HasBlur(shown), "Interval overlay is at rest 1 s in");
        Check(slot[At(2.8)] is { } leaving && leaving.Opacity < 1 && leaving.BlurPxY > 0, "Interval overlay is leaving at 2.8 s");
        Check(slot[^1] == null, "Interval overlay is gone when its 3 s slot ends");

        rig.Run(1.9); // 5 s: between slots
        item.TriggerPreview();
        var preview = rig.Run(2.0);
        Check(preview[At(0.15)] is { } p && p.Opacity < 1 && p.BlurPxY < 0, "Preview of a hidden Interval overlay enters");
        Check(preview[At(0.8)] is { } h && h.Opacity == 1, "Preview holds the Interval overlay briefly");
        Check(preview[^1] == null, "Preview of an Interval overlay leaves again");

        var always = new Rig(Card(OverlayAnimation.PushIn));
        always.Step();
        always.Item.TriggerPreview();
        Check(always.Step() is { } a && a.W < always.Rest.Width && a.ZoomBlur > 0, "Preview replays the entrance");
        Check(always.Run(0.6)[^1] is { } done && done.W == always.Rest.Width && !HasBlur(done), "Preview ends at rest");
        always.Item.TriggerPreview();
        always.Step();
        always.Item.Visible = false;
        Check(always.Run(0.6)[^1] == null, "hiding stops a running preview");
    }

    private static void CheckPruneAndMigration()
    {
        var animator = new OverlayAnimator();
        var a = OverlayState.From(Card(OverlayAnimation.Fade));
        var b = OverlayState.From(Card(OverlayAnimation.RiseUp));
        animator.Advance(new[] { a, b }, 0, 0);
        animator.Advance(new[] { b }, FrameSec, FrameSec);
        Check(animator._tracks.Count == 1 && animator._tracks.ContainsKey(b.Id), "removed overlays are forgotten");

        var legacy = new AppSettings();
        legacy.Overlays.Add(new OverlayItem { Fade = true, ShowMode = OverlayShowMode.Interval, MotionBlur = 3, AnimationDuration = 0 });
        legacy.Overlays.Add(new OverlayItem { Fade = true, ShowMode = OverlayShowMode.Always });
        SettingsStore.Sanitize(legacy);
        var (interval, always) = (legacy.Overlays[0], legacy.Overlays[1]);
        Check(interval.Animation == OverlayAnimation.Fade && !interval.Fade && interval.MotionBlur == 1 && interval.AnimationDuration == 0.1,
            "a legacy Interval fade becomes the Fade animation");
        Check(always.Animation == OverlayAnimation.None && !always.Fade, "a legacy fade on an Always overlay stays off");
    }
}
