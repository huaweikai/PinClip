using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using PinClip.Windows.Platform;

namespace PinClip.Windows.Controls;

/// <summary>
/// ⭐3 Scan Beam: an aurora gradient light band sweeping top-to-bottom over an
/// image while local OCR or image translation is running.
/// Stops automatically when hidden or unloaded so idle CPU returns to 0%.
/// Spec: docs/design-overhaul.md §2.3 (⭐3) + §4.5.
/// </summary>
public sealed class PinScanBeam : Grid
{
    private const double BeamHeight = 44.0;

    private readonly Border _beam = new();
    private readonly Border _coreLine = new();
    private TranslateTransform _translate = new();
    private bool _running;

    public PinScanBeam()
    {
        ClipToBounds = true;
        IsHitTestVisible = false;
        Visibility = Visibility.Collapsed;

        _coreLine.Height = 2.0;
        _coreLine.VerticalAlignment = VerticalAlignment.Bottom;
        _coreLine.Background = PinBrushes.Aurora();

        _beam.Height = BeamHeight;
        _beam.VerticalAlignment = VerticalAlignment.Top;
        _beam.Child = _coreLine;
        _beam.RenderTransform = _translate;

        RefreshAuroraBrushes();
        Children.Add(_beam);

        SizeChanged += (_, _) =>
        {
            if (!_running) return;
            StopAnimationOnly();
            StartAnimationOnly();
        };

        IsVisibleChanged += (_, _) =>
        {
            if (!IsVisible) StopAnimationOnly();
            else if (_running) StartAnimationOnly();
        };

        Loaded += (_, _) =>
        {
            RefreshAuroraBrushes();
            ThemeService.ThemeChanged += RefreshAuroraBrushes;
            if (_running && IsVisible) StartAnimationOnly();
        };

        Unloaded += (_, _) =>
        {
            ThemeService.ThemeChanged -= RefreshAuroraBrushes;
            StopAnimationOnly();
        };
    }

    public void Start()
    {
        _running = true;
        Visibility = Visibility.Visible;
        StartAnimationOnly();
    }

    public void Stop()
    {
        _running = false;
        StopAnimationOnly();
        Visibility = Visibility.Collapsed;
    }

    private void StartAnimationOnly()
    {
        if (!IsVisible) return;

        if (!PinMotion.AllowsLoops)
        {
            // Static top aurora hairline under ReduceMotion / Simplified / Off.
            _translate.BeginAnimation(TranslateTransform.YProperty, null);
            _translate.Y = 0;
            _beam.Opacity = 0.55;
            return;
        }

        double h = ActualHeight > 0 ? ActualHeight : 220.0;
        _translate = new TranslateTransform();
        _beam.RenderTransform = _translate;
        _beam.Opacity = 1.0;

        var anim = new DoubleAnimation
        {
            From = -BeamHeight,
            To = h,
            Duration = PinMotion.Skeleton,
            RepeatBehavior = RepeatBehavior.Forever
        };
        _translate.BeginAnimation(TranslateTransform.YProperty, anim);
    }

    private void StopAnimationOnly()
    {
        _translate.BeginAnimation(TranslateTransform.YProperty, null);
    }

    private void RefreshAuroraBrushes()
    {
        var aurora = PinBrushes.Aurora();
        _coreLine.Background = aurora;

        var midColor = aurora.GradientStops.Count > 1
            ? aurora.GradientStops[1].Color
            : Color.FromRgb(0x4F, 0x66, 0xF2);

        var glow = new LinearGradientBrush
        {
            StartPoint = new Point(0.5, 0),
            EndPoint = new Point(0.5, 1),
            GradientStops = new GradientStopCollection
            {
                new GradientStop(Color.FromArgb(0, midColor.R, midColor.G, midColor.B), 0.0),
                new GradientStop(Color.FromArgb(64, midColor.R, midColor.G, midColor.B), 0.78),
                new GradientStop(Color.FromArgb(145, midColor.R, midColor.G, midColor.B), 1.0)
            }
        };
        glow.Freeze();
        _beam.Background = glow;
    }
}
