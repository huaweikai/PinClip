using System.Windows;
using System.Windows.Media;
using PinClip.Windows.Generated;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Platform;

/// <summary>
/// Brush helpers built from the generated design tokens.
/// Theme-dependent surfaces resolve through <c>DynamicResource</c> so the
/// light/dark swap performed by <see cref="ThemeService"/> is picked up live.
/// </summary>
public static class PinBrushes
{
    /// <summary>Brand aurora gradient (start -> mid -> end) for the current appearance.</summary>
    public static LinearGradientBrush Aurora()
    {
        bool dark = ThemeService.IsDark;
        var brush = new LinearGradientBrush
        {
            StartPoint = new Point(0, 0),
            EndPoint = new Point(1, 1),
            GradientStops = new GradientStopCollection
            {
                new GradientStop(Pick(DesignTokens.Aurora.StartLight, DesignTokens.Aurora.StartDark, dark), 0.0),
                new GradientStop(Pick(DesignTokens.Aurora.MidLight, DesignTokens.Aurora.MidDark, dark), 0.55),
                new GradientStop(Pick(DesignTokens.Aurora.EndLight, DesignTokens.Aurora.EndDark, dark), 1.0),
            }
        };
        brush.Freeze();
        return brush;
    }

    /// <summary>
    /// Unfrozen aurora gradient — animatable (Opacity / Color).
    /// Use this when the brush itself has to fade, e.g. the card outline flash.
    /// </summary>
    public static LinearGradientBrush AuroraAnimatable()
    {
        bool dark = ThemeService.IsDark;
        return new LinearGradientBrush
        {
            StartPoint = new Point(0, 0),
            EndPoint = new Point(1, 1),
            GradientStops = new GradientStopCollection
            {
                new GradientStop(Pick(DesignTokens.Aurora.StartLight, DesignTokens.Aurora.StartDark, dark), 0.0),
                new GradientStop(Pick(DesignTokens.Aurora.MidLight, DesignTokens.Aurora.MidDark, dark), 0.55),
                new GradientStop(Pick(DesignTokens.Aurora.EndLight, DesignTokens.Aurora.EndDark, dark), 1.0),
            }
        };
    }

    /// <summary>Aurora gradient at low opacity — used for glow backdrops.</summary>
    public static LinearGradientBrush AuroraSoft(double alpha = 0.18)
    {
        var source = Aurora();
        var stops = new GradientStopCollection();
        foreach (GradientStop stop in source.GradientStops)
        {
            stops.Add(new GradientStop(
                Color.FromArgb((byte)Math.Round(stop.Color.A * alpha), stop.Color.R, stop.Color.G, stop.Color.B),
                stop.Offset));
        }
        var soft = new LinearGradientBrush
        {
            StartPoint = source.StartPoint,
            EndPoint = source.EndPoint,
            GradientStops = stops
        };
        soft.Freeze();
        return soft;
    }

    private static Color Pick(Color light, Color dark, bool isDark) => isDark ? dark : light;

    /// <summary>Solid brush with an explicit alpha, used for soft semantic backgrounds.</summary>
    public static SolidColorBrush Soft(MediaColor color, double alpha)
    {
        var brush = new SolidColorBrush(Color.FromArgb(
            (byte)Math.Round(255 * Math.Clamp(alpha, 0, 1)),
            color.R, color.G, color.B));
        brush.Freeze();
        return brush;
    }
}
