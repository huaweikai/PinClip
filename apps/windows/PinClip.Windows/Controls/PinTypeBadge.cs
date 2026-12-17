using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using PinClip.Windows.Platform;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Controls;

/// <summary>
/// 18x18 content-type badge (type color soft background + type color glyph).
/// Spec: docs/design-overhaul.md §3 — <c>PinTypeBadge</c>.
/// </summary>
public sealed class PinTypeBadge : Border
{
    private readonly TextBlock _glyph;

    public PinTypeBadge(MediaColor color, string glyph)
    {
        _glyph = new TextBlock
        {
            Text = glyph,
            FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"),
            FontSize = 10,
            Foreground = PinBrushes.Soft(color, 1.0),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };

        Width = 18;
        Height = 18;
        CornerRadius = new CornerRadius(6);
        Background = PinBrushes.Soft(color, 0.14);
        BorderBrush = PinBrushes.Soft(color, 0.38);
        BorderThickness = new Thickness(1);
        Child = _glyph;
    }

    public string Glyph
    {
        get => _glyph.Text;
        set => _glyph.Text = value;
    }
}
