using Framelock.Core;

namespace Framelock.Ui;

/// <summary>An overlay animation style with its label in the overlay editor.</summary>
public sealed record OverlayAnimationChoice(OverlayAnimation Value, string Label)
{
    public static readonly OverlayAnimationChoice[] All =
    {
        new(OverlayAnimation.None, "None"),
        new(OverlayAnimation.Fade, "Fade"),
        new(OverlayAnimation.RiseUp, "Rise up"),
        new(OverlayAnimation.DropDown, "Drop down"),
        new(OverlayAnimation.SlideIn, "Slide in (nearest edge)"),
        new(OverlayAnimation.SlideFromLeft, "Slide from left"),
        new(OverlayAnimation.SlideFromRight, "Slide from right"),
        new(OverlayAnimation.SlideFromBottom, "Slide from bottom"),
        new(OverlayAnimation.SlideFromTop, "Slide from top"),
        new(OverlayAnimation.PushIn, "Push in (zoom)"),
    };
}
