using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using PinClip.Windows.Platform;

namespace PinClip.Windows.Controls;

/// <summary>
/// Shortcut keycap (⌘1 / Esc / ↵ …).
/// Spec: docs/design-overhaul.md §3 — <c>PinKeycap</c>.
/// </summary>
public sealed class PinKeycap : Border
{
    private readonly TextBlock _label;
    private bool _pulsing;

    public PinKeycap()
    {
        _label = new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono, Consolas, Microsoft YaHei UI"),
            FontSize = 10.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center
        };
        _label.SetResourceReference(TextBlock.ForegroundProperty, "PinTextSecondaryBrush");

        CornerRadius = new CornerRadius(4);
        Padding = new Thickness(6, 1, 6, 1);
        SetResourceReference(BackgroundProperty, "PinKeycapBrush");
        SetResourceReference(BorderBrushProperty, "PinBorderBrush");
        BorderThickness = new Thickness(1);
        Child = _label;

        IsVisibleChanged += (_, _) =>
        {
            if (!IsVisible && _pulsing) StopPulse();
        };
        Unloaded += (_, _) =>
        {
            if (_pulsing) StopPulse();
        };
    }

    public string Key
    {
        get => _label.Text;
        set => _label.Text = value;
    }

    /// <summary>Breathing pulse used while a shortcut is being recorded.</summary>
    public void PlayPulse()
    {
        if (!PinMotion.AllowsLoops) return;
        _pulsing = true;
        Opacity = 1.0;
        var anim = new DoubleAnimationUsingKeyFrames
        {
            Duration = PinMotion.Skeleton,
            RepeatBehavior = RepeatBehavior.Forever
        };
        anim.KeyFrames.Add(new EasingDoubleKeyFrame(0.45, KeyTime.FromPercent(0.0)));
        anim.KeyFrames.Add(new EasingDoubleKeyFrame(1.0, KeyTime.FromPercent(0.5)));
        anim.KeyFrames.Add(new EasingDoubleKeyFrame(0.45, KeyTime.FromPercent(1.0)));
        BeginAnimation(OpacityProperty, anim);
    }

    public void StopPulse()
    {
        _pulsing = false;
        BeginAnimation(OpacityProperty, null);
        Opacity = 1.0;
    }
}
