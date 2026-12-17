using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace PinClip.Windows.Platform;

/// <summary>
/// Window-level appear / disappear animator.
///
/// Per docs/design-overhaul.md §6:
///  - animates the root content (opacity + scale + 6pt rise) only
///  - NEVER animates the window frame, so the Win11 Mica / Acrylic backdrop keeps rendering
///  - the anchor is the cursor position, so the panel grows out of its trigger
///  - ReduceMotion falls back to a plain fade
/// </summary>
public sealed class WindowAnimator
{
    private readonly Window _window;
    private bool _hidePending;
    private int _generation;
    private FrameworkElement? _animatingRoot;

    public WindowAnimator(Window window)
    {
        _window = window;
    }

    /// <summary>Cancels an in-flight exit animation (the 0ms reopen path must stay instant).</summary>
    public void CancelPendingHide()
    {
        _generation++;
        _hidePending = false;
        if (_animatingRoot is { } root)
        {
            PinMotion.Stop(root);
            _animatingRoot = null;
        }
    }

    /// <summary>
    /// Show: scale 0.96 -> 1 + 6pt rise + fade, anchored at <paramref name="anchor"/>
    /// (coordinates relative to the root element).
    /// </summary>
    public void AnimateIn(FrameworkElement? root, Point? anchor = null)
    {
        CancelPendingHide();

        if (root is null)
        {
            _window.Opacity = 1.0;
            return;
        }

        double width = root.ActualWidth > 0 ? root.ActualWidth : Math.Max(1.0, _window.ActualWidth);
        double height = root.ActualHeight > 0 ? root.ActualHeight : Math.Max(1.0, _window.ActualHeight);

        root.RenderTransformOrigin = anchor is Point p
            ? new Point(
                Math.Clamp(p.X / width, 0.0, 1.0),
                Math.Clamp(p.Y / height, 0.0, 1.0))
            : new Point(0.5, 0.5);

        var (scale, translate) = PinMotion.EnsureTransforms(root);

        // Resting values first, then animate from the "collapsed" pose.
        scale.ScaleX = 1.0;
        scale.ScaleY = 1.0;
        translate.X = 0.0;
        translate.Y = 0.0;
        root.Opacity = 1.0;

        if (PinMotion.IsOff)
        {
            PinMotion.Stop(root);
            return;
        }

        if (PinMotion.AllowsTransform)
        {
            var curve = PinMotion.Bouncy();

            var scaleX = new DoubleAnimation(0.96, 1.0, PinMotion.Normal)
            {
                EasingFunction = curve,
                FillBehavior = FillBehavior.Stop
            };
            var scaleY = new DoubleAnimation(0.96, 1.0, PinMotion.Normal)
            {
                EasingFunction = curve,
                FillBehavior = FillBehavior.Stop
            };
            var rise = new DoubleAnimation(6.0, 0.0, PinMotion.Normal)
            {
                EasingFunction = curve,
                FillBehavior = FillBehavior.Stop
            };

            scale.BeginAnimation(ScaleTransform.ScaleXProperty, scaleX);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, scaleY);
            translate.BeginAnimation(TranslateTransform.YProperty, rise);
        }

        PinMotion.FadeTo(root, 1.0, PinMotion.Normal, PinMotion.Gentle(), from: 0.0);
    }

    /// <summary>
    /// Hide: reverse of <see cref="AnimateIn"/>, then hides the window in the completion.
    /// </summary>
    public void AnimateOut(FrameworkElement? root, Action? completed = null)
    {
        if (_hidePending) return;
        _hidePending = true;
        int gen = ++_generation;

        if (root is null || PinMotion.IsOff)
        {
            if (root is not null) PinMotion.Stop(root);
            _hidePending = false;
            _animatingRoot = null;
            _window.Hide();
            completed?.Invoke();
            return;
        }

        _animatingRoot = root;
        var (scale, translate) = PinMotion.EnsureTransforms(root);
        var duration = PinMotion.Fast;
        var curve = PinMotion.Exit();

        if (PinMotion.AllowsTransform)
        {
            double fromScaleX = scale.ScaleX;
            double fromScaleY = scale.ScaleY;
            double fromY = translate.Y;

            // Resting values of the collapsed pose: FillBehavior.Stop falls back
            // to these, so the window must not snap back to full size on exit.
            scale.ScaleX = 0.96;
            scale.ScaleY = 0.96;
            translate.Y = 6.0;

            var scaleX = new DoubleAnimation(fromScaleX, 0.96, duration)
            {
                EasingFunction = curve,
                FillBehavior = FillBehavior.Stop
            };
            var scaleY = new DoubleAnimation(fromScaleY, 0.96, duration)
            {
                EasingFunction = curve,
                FillBehavior = FillBehavior.Stop
            };
            var sink = new DoubleAnimation(fromY, 6.0, duration)
            {
                EasingFunction = curve,
                FillBehavior = FillBehavior.Stop
            };

            scale.BeginAnimation(ScaleTransform.ScaleXProperty, scaleX);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, scaleY);
            translate.BeginAnimation(TranslateTransform.YProperty, sink);
        }

        PinMotion.FadeTo(root, 0.0, duration, curve, () =>
        {
            if (gen != _generation || !_hidePending) return;
            _hidePending = false;
            _animatingRoot = null;
            _window.Hide();
            completed?.Invoke();
        });
    }
}
