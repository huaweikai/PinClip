using System.Globalization;
using System.Windows.Media;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Platform;

public static class ColorParser
{
    public static SolidColorBrush ParseCssBrush(string? css, SolidColorBrush fallback)
    {
        if (string.IsNullOrWhiteSpace(css)) return fallback;
        var s = css.Trim();

        if (s.Equals("transparent", StringComparison.OrdinalIgnoreCase))
        {
            return System.Windows.Media.Brushes.Transparent;
        }

        if (s.StartsWith("rgba(", StringComparison.OrdinalIgnoreCase) && s.EndsWith(')'))
        {
            var parts = s[5..^1].Split(',');
            if (parts.Length == 4
                && byte.TryParse(parts[0].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var r)
                && byte.TryParse(parts[1].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var g)
                && byte.TryParse(parts[2].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var b)
                && double.TryParse(parts[3].Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var a))
            {
                var alpha = (byte)Math.Clamp(Math.Round(a * 255.0), 0, 255);
                var brush = new SolidColorBrush(MediaColor.FromArgb(alpha, r, g, b));
                brush.Freeze();
                return brush;
            }
        }

        if (s.StartsWith('#'))
        {
            try
            {
                var color = (MediaColor)System.Windows.Media.ColorConverter.ConvertFromString(s);
                var brush = new SolidColorBrush(color);
                brush.Freeze();
                return brush;
            }
            catch
            {
                // Fall back below.
            }
        }

        return fallback;
    }
}
