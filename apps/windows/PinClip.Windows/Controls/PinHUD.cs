using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Threading;
using PinClip.Windows.Platform;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Controls;

/// <summary>
/// Screen-centre-bottom toast (icon + text).
/// Spec: docs/design-overhaul.md §3 — <c>PinHUD</c>: springs in from 8pt below,
/// fades out after a short dwell.
/// </summary>
public sealed class PinHUD : Border
{
    private readonly TextBlock _icon;
    private readonly TextBlock _label;
    private readonly DispatcherTimer _dismissTimer;
    private bool _visible;

    public PinHUD()
    {
        _icon = new TextBlock
        {
            FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"),
            FontSize = 12,
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Center
        };
        _icon.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");

        _label = new TextBlock
        {
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        };
        _label.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");

        var content = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center
        };
        content.Children.Add(_icon);
        content.Children.Add(_label);

        // WPF scales oversized CornerRadius values into an eye/lens shape (pointed left/right),
        // so derive the real pill radius (half the rendered height) once layout is known.
        CornerRadius = new CornerRadius(0);
        SizeChanged += (_, _) => UpdateCapsuleRadius();
        Padding = new Thickness(16, 9, 16, 9);
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Bottom;
        Margin = new Thickness(0, 0, 0, 28);
        IsHitTestVisible = false;
        Opacity = 0.0;
        Child = content;

        SetResourceReference(BackgroundProperty, "PinSurfaceOverlayBrush");
        SetResourceReference(BorderBrushProperty, "PinBorderStrongBrush");
        BorderThickness = new Thickness(1);
        Effect = new DropShadowEffect
        {
            BlurRadius = 30,
            ShadowDepth = 10,
            Opacity = 0.22,
            Color = Colors.Black
        };

        _dismissTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1400) };
        _dismissTimer.Tick += (_, _) =>
        {
            _dismissTimer.Stop();
            Dismiss();
        };
    }

    /// <summary>Shows a toast. Re-showing restarts the dwell timer.</summary>
    public void Show(string message, string glyph = "", MediaColor? iconColor = null)
    {
        UpdateCapsuleRadius();
        _label.Text = message;
        _icon.Text = glyph;
        _icon.Visibility = string.IsNullOrEmpty(glyph) ? Visibility.Collapsed : Visibility.Visible;
        if (iconColor is Color color)
        {
            _icon.Foreground = PinBrushes.Soft(color, 1.0);
        }
        else
        {
            _icon.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");
        }

        _dismissTimer.Stop();
        _dismissTimer.Start();

        if (!_visible)
        {
            _visible = true;
            // Spring in from 8pt below.
            var (_, translate) = PinMotion.EnsureTransforms(this);
            translate.X = 0;
            translate.Y = 8;
            PinMotion.SlideIn(this, 0, 8, PinMotion.Normal, PinMotion.Bouncy());
        }
        else
        {
            PinMotion.FadeTo(this, 1.0, PinMotion.Instant);
        }
    }

    private void UpdateCapsuleRadius()
    {
        var radius = ActualHeight / 2.0;
        if (double.IsNaN(radius) || radius <= 0) return;
        CornerRadius = new CornerRadius(radius);
    }

    /// <summary>Fades the toast out.</summary>
    public void Dismiss()
    {
        _dismissTimer.Stop();
        if (!_visible) return;
        _visible = false;
        PinMotion.FadeTo(this, 0.0, PinMotion.Fast, PinMotion.Exit());
    }

    /// <summary>Stops every timer/animation — used when the host window goes idle.</summary>
    public void Teardown()
    {
        _dismissTimer.Stop();
        PinMotion.Stop(this);
        _visible = false;
        Opacity = 0.0;
    }
}
