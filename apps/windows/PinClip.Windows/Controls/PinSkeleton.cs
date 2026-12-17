using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using PinClip.Windows.Platform;

namespace PinClip.Windows.Controls;

/// <summary>
/// Skeleton placeholder bar with a looping shimmer.
/// The shimmer stops as soon as the element leaves the visual tree, so idle
/// windows cost nothing (docs/design-overhaul.md §2.2 rule 6).
/// Spec: docs/design-overhaul.md §3 — <c>PinSkeleton</c>.
/// </summary>
public sealed class PinSkeleton : Grid
{
    private readonly Border _base = new();
    private readonly Border _shimmer = new();
    private TranslateTransform _translate = new();
    private bool _shimmerRunning;

    public PinSkeleton()
    {
        ClipToBounds = true;

        var defaultRadius = new CornerRadius(6);
        _base.CornerRadius = defaultRadius;
        _base.SetResourceReference(Border.BackgroundProperty, "PinSurfaceRaisedBrush");

        _shimmer.CornerRadius = defaultRadius;

        _shimmer.Background = new LinearGradientBrush
        {
            StartPoint = new Point(0, 0.5),
            EndPoint = new Point(1, 0.5),
            GradientStops = new GradientStopCollection
            {
                new GradientStop(Color.FromArgb(0, 255, 255, 255), 0.0),
                new GradientStop(Color.FromArgb(90, 255, 255, 255), 0.5),
                new GradientStop(Color.FromArgb(0, 255, 255, 255), 1.0)
            }
        };
        _shimmer.RenderTransform = _translate;

        Children.Add(_base);
        Children.Add(_shimmer);

        // A resize changes the sweep range — restart the shimmer with the new width.
        SizeChanged += (_, _) =>
        {
            if (!_shimmerRunning) return;
            StopShimmer();
            StartShimmer();
        };
        IsVisibleChanged += (_, _) =>
        {
            if (IsVisible) StartShimmer();
            else StopShimmer();
        };
        Unloaded += (_, _) => StopShimmer();
    }

    public double BarHeight
    {
        get => _base.Height;
        set => _base.Height = value;
    }

    public CornerRadius BarRadius
    {
        get => _base.CornerRadius;
        set
        {
            _base.CornerRadius = value;
            _shimmer.CornerRadius = value;
        }
    }

    private void StartShimmer()
    {
        if (_shimmerRunning || !PinMotion.AllowsLoops) return;
        _shimmerRunning = true;

        double width = ActualWidth > 0 ? ActualWidth : 120;
        _translate = new TranslateTransform();
        _shimmer.RenderTransform = _translate;

        var anim = new DoubleAnimation
        {
            From = -width,
            To = width,
            Duration = PinMotion.Skeleton,
            RepeatBehavior = RepeatBehavior.Forever
        };
        _translate.BeginAnimation(TranslateTransform.XProperty, anim);
    }

    private void StopShimmer()
    {
        if (!_shimmerRunning) return;
        _shimmerRunning = false;
        _translate.BeginAnimation(TranslateTransform.XProperty, null);
    }
}
