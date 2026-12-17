using System;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Animation;
using PinClip.Windows.Generated;

namespace PinClip.Windows.Platform;

/// <summary>User-facing motion intensity (full / simplified / off).</summary>
public enum PinMotionLevel
{
    Full,
    Simplified,
    Off,
}

/// <summary>
/// Motion facade over the generated <c>DesignTokens.Motion</c> values.
/// Every animation in the app takes its parameters from here — never hardcoded durations.
/// Mirrors the macOS <c>PinMotion</c> facade so both platforms behave alike.
/// </summary>
public static class PinMotion
{
    public static PinMotionLevel Level { get; set; } = PinMotionLevel.Full;

    /// <summary>Parses a persisted setting ("full" | "simplified" | "off") into <see cref="Level"/>.</summary>
    public static void ApplyLevel(string? setting)
    {
        Level = setting?.Trim().ToLowerInvariant() switch
        {
            "simplified" or "reduced" => PinMotionLevel.Simplified,
            "off" or "none" => PinMotionLevel.Off,
            _ => PinMotionLevel.Full
        };
    }

    /// <summary>Windows "Show animations in Windows" accessibility switch.</summary>
    public static bool SystemReduceMotion => !SystemParameters.ClientAreaAnimation;

    /// <summary>Displacement / scale animations are allowed.</summary>
    public static bool AllowsTransform => Level == PinMotionLevel.Full && !SystemReduceMotion;

    /// <summary>Looping animations (skeleton shimmer) are allowed.</summary>
    public static bool AllowsLoops => Level == PinMotionLevel.Full && !SystemReduceMotion;

    public static bool IsOff => Level == PinMotionLevel.Off;

    // MARK: - Durations (tokens.json -> motion.duration)

    public static Duration Instant => TimeSpan.FromMilliseconds(DesignTokens.Motion.InstantMs);
    public static Duration Fast => TimeSpan.FromMilliseconds(DesignTokens.Motion.FastMs);
    public static Duration Normal => TimeSpan.FromMilliseconds(DesignTokens.Motion.NormalMs);
    public static Duration Slow => TimeSpan.FromMilliseconds(DesignTokens.Motion.SlowMs);
    public static Duration Signature => TimeSpan.FromMilliseconds(DesignTokens.Motion.SignatureMs);

    /// <summary>Skeleton shimmer sweep period (tokens.json -> motion.duration.skeleton).</summary>
    public static Duration Skeleton => TimeSpan.FromMilliseconds(DesignTokens.Motion.SkeletonMs);

    /// <summary>Interval between staggered items (motion.stagger token).</summary>
    public static TimeSpan StaggerStep => TimeSpan.FromMilliseconds(DesignTokens.Motion.StaggerMs);

    /// <summary>Stagger delay for item <paramref name="index"/> (capped by the token).</summary>
    public static Duration StaggerDelay(int index) => TimeSpan.FromMilliseconds(DesignTokens.Motion.StaggerMs * Math.Clamp(index, 0, DesignTokens.Motion.StaggerMax));

    // MARK: - Easings (tokens.json -> motion.spring / motion.ease_exit)

    public static IEasingFunction Snappy() => Bezier(DesignTokens.Motion.Spring.SnappyBezier);
    public static IEasingFunction Gentle() => Bezier(DesignTokens.Motion.Spring.GentleBezier);
    public static IEasingFunction Exit() => Bezier(DesignTokens.Motion.EaseExit);

    public static IEasingFunction Bouncy() => new SpringEasingFunction(
        DesignTokens.Motion.Spring.BouncyResponse,
        DesignTokens.Motion.Spring.BouncyDamping,
        DesignTokens.Motion.Spring.BouncyBackAmplitude);

    private static IEasingFunction Bezier(double[] points) => new CubicBezierEasingFunction(
        points[0], points[1], points[2], points[3]);

    // MARK: - Transforms

    /// <summary>
    /// Returns (creating if needed) the scale + translate pair used by the
    /// animation helpers. Only <c>RenderTransform</c> is ever touched — layout is never animated.
    /// </summary>
    public static (ScaleTransform Scale, TranslateTransform Translate) EnsureTransforms(FrameworkElement element)
    {
        ScaleTransform? scale = null;
        TranslateTransform? translate = null;

        if (element.RenderTransform is TransformGroup group)
        {
            foreach (Transform child in group.Children)
            {
                if (child is ScaleTransform s) scale = s;
                else if (child is TranslateTransform t) translate = t;
            }
        }

        if (scale is null || translate is null)
        {
            var rebuilt = new TransformGroup();
            scale = new ScaleTransform(1.0, 1.0);
            translate = new TranslateTransform(0.0, 0.0);
            rebuilt.Children.Add(scale);
            rebuilt.Children.Add(translate);
            element.RenderTransform = rebuilt;
        }

        return (scale, translate);
    }

    // MARK: - Primitives

    /// <summary>Fades to <paramref name="to"/>; the resting value is persisted (FillBehavior.Stop).</summary>
    public static void FadeTo(
        FrameworkElement element,
        double to,
        Duration? duration = null,
        IEasingFunction? easing = null,
        Action? completed = null,
        double? from = null)
    {
        if (IsOff)
        {
            element.BeginAnimation(UIElement.OpacityProperty, null);
            element.Opacity = to;
            completed?.Invoke();
            return;
        }

        double start = from ?? element.Opacity;
        element.Opacity = to;

        var anim = new DoubleAnimation(start, to, duration ?? Fast)
        {
            EasingFunction = easing,
            FillBehavior = FillBehavior.Stop
        };
        if (completed is not null) anim.Completed += (_, _) => completed();

        element.BeginAnimation(UIElement.OpacityProperty, anim);
    }

    public static void FadeIn(FrameworkElement element, Duration? duration = null, IEasingFunction? easing = null)
        => FadeTo(element, 1.0, duration ?? Normal, easing ?? Gentle());

    /// <summary>Holds opacity at 0 during <paramref name="delay"/>, then fades 0 -> 1 cleanly (no pre-delay blink).</summary>
    public static void FadeInDelayed(FrameworkElement element, TimeSpan delay, Duration? duration = null, IEasingFunction? easing = null)
    {
        element.Opacity = 1.0;
        if (IsOff)
        {
            element.BeginAnimation(UIElement.OpacityProperty, null);
            return;
        }

        var dur = (duration ?? Fast).TimeSpan;
        var kf = new DoubleAnimationUsingKeyFrames { FillBehavior = FillBehavior.Stop };
        kf.KeyFrames.Add(new DiscreteDoubleKeyFrame(0.0, KeyTime.FromTimeSpan(TimeSpan.Zero)));
        if (delay > TimeSpan.Zero)
        {
            kf.KeyFrames.Add(new DiscreteDoubleKeyFrame(0.0, KeyTime.FromTimeSpan(delay)));
        }
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(1.0, KeyTime.FromTimeSpan(delay + dur), easing ?? Gentle()));
        element.BeginAnimation(UIElement.OpacityProperty, kf);
    }

    public static void FadeOut(FrameworkElement element, Duration? duration = null, IEasingFunction? easing = null, Action? completed = null)
        => FadeTo(element, 0.0, duration ?? Fast, easing ?? Exit(), completed);

    /// <summary>Slides in from an offset while fading in (degrades to fade under ReduceMotion).</summary>
    public static void SlideIn(
        FrameworkElement element,
        double dx,
        double dy,
        Duration? duration = null,
        IEasingFunction? easing = null,
        Action? completed = null)
    {
        var (_, translate) = EnsureTransforms(element);
        translate.X = 0.0;
        translate.Y = 0.0;

        if (!AllowsTransform)
        {
            translate.BeginAnimation(TranslateTransform.XProperty, null);
            translate.BeginAnimation(TranslateTransform.YProperty, null);
            FadeTo(element, 1.0, duration ?? Normal, Gentle(), completed, from: 0.0);
            return;
        }

        var dur = duration ?? Normal;
        var curve = easing ?? Bouncy();

        // Resting opacity must be the target: the fade uses FillBehavior.Stop,
        // so the element falls back to this value when the animation ends.
        element.Opacity = 1.0;

        var animX = new DoubleAnimation(dx, 0.0, dur) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
        var animY = new DoubleAnimation(dy, 0.0, dur) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
        var fade = new DoubleAnimation(0.0, 1.0, dur) { FillBehavior = FillBehavior.Stop };
        if (completed is not null) fade.Completed += (_, _) => completed();

        translate.BeginAnimation(TranslateTransform.XProperty, animX);
        translate.BeginAnimation(TranslateTransform.YProperty, animY);
        element.BeginAnimation(UIElement.OpacityProperty, fade);
    }

    /// <summary>Slides out to an offset while fading out; degrades to fade under ReduceMotion.</summary>
    public static void SlideOut(
        FrameworkElement element,
        double dx,
        double dy,
        Duration? duration = null,
        IEasingFunction? easing = null,
        Action? completed = null)
    {
        if (!AllowsTransform)
        {
            FadeTo(element, 0.0, duration ?? Fast, easing ?? Exit(), completed);
            return;
        }

        var (_, translate) = EnsureTransforms(element);
        var dur = duration ?? Fast;
        var curve = easing ?? Exit();

        double fromX = translate.X;
        double fromY = translate.Y;
        double fromOpacity = element.Opacity;

        translate.X = dx;
        translate.Y = dy;
        element.Opacity = 0.0;

        var animX = new DoubleAnimation(fromX, dx, dur) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
        var animY = new DoubleAnimation(fromY, dy, dur) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
        var fade = new DoubleAnimation(fromOpacity, 0.0, dur) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
        if (completed is not null) fade.Completed += (_, _) => completed();

        translate.BeginAnimation(TranslateTransform.XProperty, animX);
        translate.BeginAnimation(TranslateTransform.YProperty, animY);
        element.BeginAnimation(UIElement.OpacityProperty, fade);
    }

    /// <summary>One-shot pop: scale up and settle back to 1 (bouncy spring).</summary>
    public static void Pop(
        FrameworkElement element,
        double peak = 1.18,
        Duration? duration = null,
        IEasingFunction? easing = null,
        Action? completed = null)
    {
        if (!AllowsTransform)
        {
            completed?.Invoke();
            return;
        }

        var (scale, _) = EnsureTransforms(element);
        element.RenderTransformOrigin = new Point(0.5, 0.5);

        double from = scale.ScaleX;
        scale.ScaleX = 1.0;
        scale.ScaleY = 1.0;

        var curve = easing ?? Bouncy();
        var dur = duration ?? Normal;

        var animX = BuildPopKeyframes(from, peak, dur, curve);
        var animY = BuildPopKeyframes(from, peak, dur, curve);
        if (completed is not null) animX.Completed += (_, _) => completed();

        scale.BeginAnimation(ScaleTransform.ScaleXProperty, animX);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, animY);
    }

    private static DoubleAnimationUsingKeyFrames BuildPopKeyframes(
        double from,
        double peak,
        Duration duration,
        IEasingFunction easing)
    {
        var kf = new DoubleAnimationUsingKeyFrames { Duration = duration, FillBehavior = FillBehavior.Stop };
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(from, KeyTime.FromPercent(0.0)));
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(peak, KeyTime.FromPercent(0.45), easing));
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(1.0, KeyTime.FromPercent(1.0), easing));
        return kf;
    }

    /// <summary>Soft one-shot glow pulse (used for the aurora flash on freshly captured items).</summary>
    public static void Pulse(FrameworkElement element, double peak = 1.0, Duration? duration = null)
    {
        if (IsOff) return;

        double from = element.Opacity;

        var kf = new DoubleAnimationUsingKeyFrames { Duration = duration ?? Signature, FillBehavior = FillBehavior.Stop };
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(from, KeyTime.FromPercent(0.0)));
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(peak, KeyTime.FromPercent(0.25), Gentle()));
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(from, KeyTime.FromPercent(1.0)));

        element.BeginAnimation(UIElement.OpacityProperty, kf);
    }

    /// <summary>Short horizontal shake (invalid action feedback).</summary>
    public static void Shake(FrameworkElement element, double amplitude = 6.0)
    {
        if (!AllowsTransform) return;

        var (_, translate) = EnsureTransforms(element);
        double baseX = translate.X;

        var kf = new DoubleAnimationUsingKeyFrames { Duration = Instant, FillBehavior = FillBehavior.Stop };
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(baseX, KeyTime.FromPercent(0.0)));
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(baseX - amplitude, KeyTime.FromPercent(0.2)));
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(baseX + amplitude, KeyTime.FromPercent(0.5)));
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(baseX - amplitude * 0.6, KeyTime.FromPercent(0.75)));
        kf.KeyFrames.Add(new LinearDoubleKeyFrame(baseX, KeyTime.FromPercent(1.0)));

        translate.BeginAnimation(TranslateTransform.XProperty, kf);
    }

    /// <summary>Drops every running animation on an element and resets it to its resting state.</summary>
    public static void Stop(FrameworkElement element)
    {
        element.BeginAnimation(UIElement.OpacityProperty, null);
        var (scale, translate) = EnsureTransforms(element);
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
        translate.BeginAnimation(TranslateTransform.XProperty, null);
        translate.BeginAnimation(TranslateTransform.YProperty, null);
    }
}
