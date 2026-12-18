using System.Windows;
using Framelock.Core;

namespace Framelock.Graphics;

/// <summary>One overlay's animated placement this frame, in output pixels.</summary>
/// <param name="BlurPxX">Signed horizontal streak length in output pixels.</param>
/// <param name="BlurPxY">Signed vertical streak length in output pixels.</param>
/// <param name="ZoomBlur">Radial streak as a fraction of the overlay size: positive while it grows.</param>
public readonly record struct OverlayFrameTransform(
    double X, double Y, double W, double H,
    double Opacity, float BlurPxX, float BlurPxY, float ZoomBlur);

/// <summary>
/// Enter and exit animations for overlays, stepped once per composed frame on the video thread. Pure maths with no
/// Direct3D, so the live preview, the recording and the self-test share it. Each overlay's progress is keyed by its id.
/// </summary>
public sealed partial class OverlayAnimator
{
    /// <summary>Shutter at 100% motion blur. Real time, so 30, 60 and 120 fps streak the same distance.</summary>
    private const double MaxShutterSec = 0.036;
    /// <summary>How long Preview keeps a currently hidden Interval overlay on screen between its entrance and exit.</summary>
    private const double PreviewHoldSec = 0.65;

    private sealed class Track
    {
        /// <summary>Linear progress: 0 hidden, 1 at rest. The eased value comes from the curve of the current direction.</summary>
        public double Phase;
        /// <summary>Heading in (or resting shown) when true, heading out (or resting hidden) when false.</summary>
        public bool Entering;
        /// <summary>Rate of change of the eased value, per second. Zero at rest.</summary>
        public double Velocity;
        public int PreviewToken;
        public double PreviewUntil = double.NegativeInfinity;
        public long LastStep;
    }

    private readonly Dictionary<string, Track> _tracks = new();
    private bool _initialized, _hasLastTime;
    private double _lastFrameSec;
    private long _step;

    /// <summary>True after <see cref="Advance"/> while a webcam overlay with a live frame is on screen or leaving it.</summary>
    public bool HasActiveWebcamOverlay { get; private set; }

    /// <summary>Steps every overlay in the snapshot, drawable or not, and forgets overlays that left it.</summary>
    /// <param name="frameSec">Timeline time of this frame (drives the animation clock).</param>
    /// <param name="recordingSec">Seconds since the recording started (drives Interval overlays).</param>
    /// <param name="webcamReady">False until the camera's first frame: webcam overlays wait so their entrance plays on real frames.</param>
    public void Advance(ReadOnlySpan<OverlayState> overlays, double frameSec, double recordingSec, bool webcamReady = true)
    {
        double dt = _hasLastTime ? Math.Clamp(frameSec - _lastFrameSec, 0.0, 0.1) : 0.0;
        _lastFrameSec = frameSec;
        _hasLastTime = true;
        _step++;
        bool webcamActive = false;
        foreach (var o in overlays)
        {
            Step(o, frameSec, recordingSec, dt, webcamReady);
            if (o.Kind == OverlayKind.Webcam && _tracks[o.Id].Phase > 0.0) webcamActive = true;
        }
        foreach (var (id, track) in _tracks)
            if (track.LastStep != _step) _tracks.Remove(id);
        _initialized = true;
        HasActiveWebcamOverlay = webcamReady && webcamActive;
    }

    /// <summary>The overlay's placement after the last <see cref="Advance"/>, or false while it is fully hidden.</summary>
    public bool TryGetTransform(OverlayState o, int outW, int outH, out OverlayFrameTransform transform)
    {
        transform = default;
        if (!_tracks.TryGetValue(o.Id, out var t) || t.Phase <= 0.0) return false;
        double e = Ease(t.Phase, t.Entering), v = t.Velocity;
        var r = OverlayLayout.GetRect(o, outW, outH);
        double shutter = Math.Clamp(o.MotionBlur, 0.0, 1.0) * MaxShutterSec;
        double rest = 1.0 - e;
        // Rises and zooms fade in slightly ahead of the motion; slides stay solid and only soften their first 5%.
        double soft = o.Opacity * Math.Pow(e, 0.65);
        double solid = o.Opacity * Math.Clamp(e / 0.05, 0.0, 1.0);
        transform = ResolveStyle(o, r, outW, outH) switch
        {
            OverlayAnimation.Fade => new(r.X, r.Y, r.Width, r.Height, o.Opacity * e, 0, 0, 0),
            OverlayAnimation.RiseUp => Vertical(r, Lift(r, outH), rest, v, shutter, soft),
            OverlayAnimation.DropDown => Vertical(r, -Lift(r, outH), rest, v, shutter, soft),
            OverlayAnimation.SlideFromLeft => Horizontal(r, -(r.X + r.Width + 8.0), rest, v, shutter, solid),
            OverlayAnimation.SlideFromRight => Horizontal(r, outW - r.X + 8.0, rest, v, shutter, solid),
            OverlayAnimation.SlideFromTop => Vertical(r, -(r.Y + r.Height + 8.0), rest, v, shutter, solid),
            OverlayAnimation.SlideFromBottom => Vertical(r, outH - r.Y + 8.0, rest, v, shutter, solid),
            OverlayAnimation.PushIn => PushIn(r, e, v, shutter, soft),
            _ => new(r.X, r.Y, r.Width, r.Height, o.Opacity, 0, 0, 0),
        };
        return true;
    }

    private void Step(OverlayState o, double frameSec, double recordingSec, double dt, bool webcamReady)
    {
        bool animated = o.Animation != OverlayAnimation.None;
        double animDur = Math.Clamp(o.AnimationDuration, 0.1, 2.0);
        bool scheduled = o.ShowMode == OverlayShowMode.Always || IntervalActive(o, recordingSec, animDur);
        bool want = o.Visible && scheduled;

        if (o.Kind == OverlayKind.Webcam && !webcamReady && _initialized)
        {
            WaitForCamera(o, frameSec, scheduled);
            return;
        }
        if (!_tracks.TryGetValue(o.Id, out var t))
        {
            // Overlays already on screen at startup stay put; one added later animates in.
            bool enter = _initialized && want && animated;
            t = new Track { Phase = want && !enter ? 1.0 : 0.0, Entering = want, PreviewToken = o.PreviewToken };
            _tracks[o.Id] = t;
        }
        else if (o.PreviewToken != t.PreviewToken)
        {
            t.PreviewToken = o.PreviewToken;
            if (animated && o.Visible)
            {
                t.Phase = 0.0;
                t.Entering = true;
                // An Interval overlay that is off right now enters, holds briefly and leaves again.
                if (!scheduled) t.PreviewUntil = frameSec + animDur + PreviewHoldSec;
            }
        }
        t.LastStep = _step;
        if (!o.Visible) t.PreviewUntil = double.NegativeInfinity; // hiding always wins over a running preview
        else if (frameSec < t.PreviewUntil) want = true;

        if (!animated)
        {
            t.Phase = want ? 1.0 : 0.0;
            t.Entering = want;
            t.Velocity = 0.0;
            return;
        }
        if (want != t.Entering)
        {
            // Turn around mid-flight from the same spot: find the progress on the other curve with the same eased value.
            double e = Ease(t.Phase, t.Entering);
            t.Entering = want;
            t.Phase = want ? InvEaseOut(e) : InvEaseIn(e);
        }
        t.Phase = Math.Clamp(t.Phase + (t.Entering ? dt : -dt) / animDur, 0.0, 1.0);
        bool atRest = t.Phase <= 0.0 || t.Phase >= 1.0;
        t.Velocity = atRest ? 0.0 : (t.Entering ? 1.0 : -1.0) * EaseSlope(t.Phase, t.Entering) / animDur;
    }

    /// <summary>
    /// Holds a webcam overlay while its camera has no frame, so nothing animates unseen. A pending Preview stays unconsumed
    /// and plays from the first real frame. An overlay with nothing left to show (hidden, or an Interval slot that ended)
    /// snaps out, since there is no picture to animate.
    /// </summary>
    private void WaitForCamera(OverlayState o, double frameSec, bool scheduled)
    {
        if (!_tracks.TryGetValue(o.Id, out var t)) _tracks[o.Id] = t = new Track { PreviewToken = o.PreviewToken };
        t.LastStep = _step;
        t.Velocity = 0.0;
        if (!o.Visible || !scheduled && o.PreviewToken == t.PreviewToken && frameSec >= t.PreviewUntil)
        {
            t.PreviewToken = o.PreviewToken;
            t.PreviewUntil = double.NegativeInfinity;
            t.Phase = 0.0;
            t.Entering = false;
        }
    }

    /// <summary>Whether an Interval overlay's slot is on. It turns off early by the exit time so the exit ends with the slot.</summary>
    private static bool IntervalActive(OverlayState o, double recordingSec, double animDur)
    {
        double interval = Math.Max(1.0, o.IntervalSeconds);
        double dur = Math.Clamp(o.DurationSeconds, 1.0, interval);
        if (dur >= interval) return true;
        double t = ((recordingSec % interval) + interval) % interval;
        double leadOut = o.Animation == OverlayAnimation.None ? 0.0 : Math.Min(animDur, dur * 0.45);
        return t < Math.Max(0.05, dur - leadOut);
    }

    // Enter: quartic ease-out, a quick whip in that settles softly at rest.
    private static double EaseOut(double p) => 1.0 - Math.Pow(1.0 - p, 4);
    private static double EaseOutSlope(double p) => 4.0 * Math.Pow(1.0 - p, 3);
    private static double InvEaseOut(double e) => 1.0 - Math.Pow(1.0 - Math.Clamp(e, 0.0, 1.0), 0.25);

    // Exit (progress runs 1 to 0): cubic, leaves rest with zero speed and accelerates away.
    private static double EaseIn(double p) => 1.0 - Math.Pow(1.0 - p, 3);
    private static double EaseInSlope(double p) => 3.0 * Math.Pow(1.0 - p, 2);
    private static double InvEaseIn(double e) => 1.0 - Math.Cbrt(1.0 - Math.Clamp(e, 0.0, 1.0));

    private static double Ease(double p, bool entering) => entering ? EaseOut(p) : EaseIn(p);
    private static double EaseSlope(double p, bool entering) => entering ? EaseOutSlope(p) : EaseInSlope(p);

    /// <summary>Slide in resolves to the screen edge nearest the overlay's anchor.</summary>
    private static OverlayAnimation ResolveStyle(OverlayState o, Rect r, int outW, int outH)
    {
        if (o.Animation != OverlayAnimation.SlideIn) return o.Animation;
        switch (o.Anchor)
        {
            case OverlayAnchor.TopLeft or OverlayAnchor.MiddleLeft or OverlayAnchor.BottomLeft: return OverlayAnimation.SlideFromLeft;
            case OverlayAnchor.TopRight or OverlayAnchor.MiddleRight or OverlayAnchor.BottomRight: return OverlayAnimation.SlideFromRight;
            case OverlayAnchor.TopCenter: return OverlayAnimation.SlideFromTop;
            case OverlayAnchor.BottomCenter or OverlayAnchor.Center: return OverlayAnimation.SlideFromBottom;
        }
        double left = r.X, right = outW - (r.X + r.Width), top = r.Y, bottom = outH - (r.Y + r.Height);
        double nearest = Math.Min(Math.Min(left, right), Math.Min(top, bottom));
        return nearest == left ? OverlayAnimation.SlideFromLeft
             : nearest == right ? OverlayAnimation.SlideFromRight
             : nearest == top ? OverlayAnimation.SlideFromTop
             : OverlayAnimation.SlideFromBottom;
    }

    /// <summary>Rise and drop distance: about half the overlay's height, kept between 4% and 14% of the frame.</summary>
    private static double Lift(Rect r, int outH) => Math.Clamp(r.Height * 0.45, outH * 0.04, outH * 0.14);

    /// <summary>Starts <paramref name="offset"/> px from rest along x. Streak = velocity × shutter.</summary>
    private static OverlayFrameTransform Horizontal(Rect r, double offset, double rest, double velocity, double shutter, double opacity) =>
        new(r.X + offset * rest, r.Y, r.Width, r.Height, opacity, (float)(-offset * velocity * shutter), 0, 0);

    /// <summary>Starts <paramref name="offset"/> px from rest along y. Streak = velocity × shutter.</summary>
    private static OverlayFrameTransform Vertical(Rect r, double offset, double rest, double velocity, double shutter, double opacity) =>
        new(r.X, r.Y + offset * rest, r.Width, r.Height, opacity, 0, (float)(-offset * velocity * shutter), 0);

    /// <summary>Grows from 78% around its centre; the zoom streak is the relative growth during the shutter, exaggerated 1.6×.</summary>
    private static OverlayFrameTransform PushIn(Rect r, double e, double velocity, double shutter, double opacity)
    {
        double scale = 0.78 + 0.22 * e;
        double w = r.Width * scale, h = r.Height * scale;
        double zoom = 0.22 * velocity / scale * shutter * 1.6;
        return new(r.X + (r.Width - w) * 0.5, r.Y + (r.Height - h) * 0.5, w, h, opacity, 0, 0, (float)zoom);
    }
}
