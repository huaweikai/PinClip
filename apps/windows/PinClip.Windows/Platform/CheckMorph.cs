using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using PinClip.Windows.Controls;
using PinClip.Windows.Generated;

namespace PinClip.Windows.Platform;

/// <summary>
/// ⭐5 Check Morph: swaps a copy button's icon to a green checkmark with a
/// bouncy 0.6 -> 1.15 -> 1 pop, then restores the original icon after 1.2s.
/// Spec: docs/design-overhaul.md §2.3 (⭐5).
/// </summary>
public static class CheckMorph
{
    private sealed class MorphState
    {
        public required DispatcherTimer Timer;
        public required Action Restore;
    }

    private static readonly Dictionary<FrameworkElement, MorphState> Active = new();

    public static void Play(
        FrameworkElement host,
        TextBlock? iconBlock,
        string originalGlyph,
        TextBlock? labelBlock = null,
        string? originalLabel = null,
        string? copiedLabel = null)
    {
        if (Active.TryGetValue(host, out var existing))
        {
            existing.Timer.Stop();
            existing.Restore();
        }
        else
        {
            host.Unloaded += Host_Unloaded;
        }

        object? prevFg = iconBlock?.ReadLocalValue(TextBlock.ForegroundProperty);

        if (iconBlock is not null)
        {
            iconBlock.Text = "\uE73E";
            iconBlock.SetResourceReference(TextBlock.ForegroundProperty, "PinSuccessBrush");
        }

        if (labelBlock is not null && !string.IsNullOrEmpty(copiedLabel))
        {
            labelBlock.Text = copiedLabel;
        }

        if (PinMotion.AllowsTransform)
        {
            var animTarget = (FrameworkElement?)iconBlock ?? host;
            var (scale, _) = PinMotion.EnsureTransforms(animTarget);
            animTarget.RenderTransformOrigin = new Point(0.5, 0.5);
            scale.ScaleX = 1.0;
            scale.ScaleY = 1.0;

            var curve = PinMotion.Bouncy();
            var kfX = BuildMorphKeyframes(curve);
            var kfY = BuildMorphKeyframes(curve);
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, kfX);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, kfY);
        }

        void Restore()
        {
            if (iconBlock is not null)
            {
                iconBlock.Text = originalGlyph;
                if (prevFg == DependencyProperty.UnsetValue)
                {
                    iconBlock.ClearValue(TextBlock.ForegroundProperty);
                }
                else if (prevFg is Brush b)
                {
                    iconBlock.Foreground = b;
                }
            }

            if (labelBlock is not null && originalLabel is not null)
            {
                labelBlock.Text = originalLabel;
            }
        }

        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1200) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            Active.Remove(host);
            host.Unloaded -= Host_Unloaded;
            Restore();
        };

        Active[host] = new MorphState { Timer = timer, Restore = Restore };
        timer.Start();
    }

    /// <summary>Vector icon overload of ⭐5 Check Morph for <see cref="PinVectorIcon"/>.</summary>
    public static void Play(
        FrameworkElement host,
        PinVectorIcon? vectorIcon,
        PinVectorIconSpec originalSpec,
        TextBlock? labelBlock = null,
        string? originalLabel = null,
        string? copiedLabel = null)
    {
        if (Active.TryGetValue(host, out var existing))
        {
            existing.Timer.Stop();
            existing.Restore();
        }
        else
        {
            host.Unloaded += Host_Unloaded;
        }

        object? prevBrush = vectorIcon?.ReadLocalValue(PinVectorIcon.IconBrushProperty);

        if (vectorIcon is not null)
        {
            vectorIcon.IconSpec = PinVectorIcons.Check;
            vectorIcon.SetResourceReference(PinVectorIcon.IconBrushProperty, "PinSuccessBrush");
        }

        if (labelBlock is not null && !string.IsNullOrEmpty(copiedLabel))
        {
            labelBlock.Text = copiedLabel;
        }

        if (PinMotion.AllowsTransform)
        {
            var animTarget = (FrameworkElement?)vectorIcon ?? host;
            var (scale, _) = PinMotion.EnsureTransforms(animTarget);
            animTarget.RenderTransformOrigin = new Point(0.5, 0.5);
            scale.ScaleX = 1.0;
            scale.ScaleY = 1.0;

            var curve = PinMotion.Bouncy();
            var kfX = BuildMorphKeyframes(curve);
            var kfY = BuildMorphKeyframes(curve);
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, kfX);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, kfY);
        }

        void Restore()
        {
            if (vectorIcon is not null)
            {
                vectorIcon.IconSpec = originalSpec;
                if (prevBrush == DependencyProperty.UnsetValue)
                {
                    vectorIcon.ClearValue(PinVectorIcon.IconBrushProperty);
                }
                else if (prevBrush is Brush b)
                {
                    vectorIcon.IconBrush = b;
                }
            }

            if (labelBlock is not null && originalLabel is not null)
            {
                labelBlock.Text = originalLabel;
            }
        }

        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1200) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            Active.Remove(host);
            host.Unloaded -= Host_Unloaded;
            Restore();
        };

        Active[host] = new MorphState { Timer = timer, Restore = Restore };
        timer.Start();
    }

    private static void Host_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement host) return;
        host.Unloaded -= Host_Unloaded;
        if (Active.Remove(host, out var state))
        {
            state.Timer.Stop();
            state.Restore();
        }
    }

    private static DoubleAnimationUsingKeyFrames BuildMorphKeyframes(IEasingFunction easing)
    {
        var kf = new DoubleAnimationUsingKeyFrames
        {
            Duration = PinMotion.Normal,
            FillBehavior = FillBehavior.Stop
        };
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(0.6, KeyTime.FromPercent(0.0)));
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(1.15, KeyTime.FromPercent(0.45), easing));
        kf.KeyFrames.Add(new EasingDoubleKeyFrame(1.0, KeyTime.FromPercent(1.0), easing));
        return kf;
    }
}
