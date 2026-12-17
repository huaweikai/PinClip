using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Effects;
using PinClip.Windows.Platform;

namespace PinClip.Windows.Controls;

/// <summary>
/// Empty / no-result state: big line icon with an aurora halo, a title and an
/// optional keycap hint.
/// Spec: docs/design-overhaul.md §1.6 + §3 — <c>PinEmptyState</c>.
/// </summary>
public sealed class PinEmptyState : StackPanel
{
    private readonly Border _iconHalo;
    private readonly TextBlock _icon;
    private readonly TextBlock _title;
    private readonly TextBlock _hint;
    private readonly StackPanel _keycapRow;

    public PinEmptyState()
    {
        _icon = new TextBlock
        {
            FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"),
            FontSize = 22,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        _icon.Foreground = PinBrushes.Aurora();

        _iconHalo = new Border
        {
            Width = 58,
            Height = 58,
            CornerRadius = new CornerRadius(29),
            Background = PinBrushes.AuroraSoft(0.16),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Effect = new DropShadowEffect
            {
                BlurRadius = 22,
                ShadowDepth = 0,
                Opacity = 0.30,
                Color = Colors.Black
            },
            Child = _icon
        };

        _title = new TextBlock
        {
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center,
            Margin = new Thickness(0, 12, 0, 0)
        };
        _title.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");

        _hint = new TextBlock
        {
            FontSize = 12.5,
            HorizontalAlignment = HorizontalAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center,
            Margin = new Thickness(0, 4, 0, 0)
        };
        _hint.SetResourceReference(TextBlock.ForegroundProperty, "PinTextSecondaryBrush");

        _keycapRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 10, 0, 0)
        };

        Orientation = Orientation.Vertical;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        MaxWidth = 280;

        Children.Add(_iconHalo);
        Children.Add(_title);
        Children.Add(_hint);
        Children.Add(_keycapRow);

        Loaded += (_, _) =>
        {
            RefreshAuroraBrushes();
            ThemeService.ThemeChanged += RefreshAuroraBrushes;
        };
        Unloaded += (_, _) => ThemeService.ThemeChanged -= RefreshAuroraBrushes;
    }

    private void RefreshAuroraBrushes()
    {
        _icon.Foreground = PinBrushes.Aurora();
        _iconHalo.Background = PinBrushes.AuroraSoft(0.16);
    }

    public void SetContent(string glyph, string title, string? hint = null, string? keycapHint = null)
    {
        _icon.Text = glyph;
        _title.Text = title;
        _hint.Text = hint ?? string.Empty;
        _hint.Visibility = string.IsNullOrEmpty(hint) ? Visibility.Collapsed : Visibility.Visible;

        _keycapRow.Children.Clear();
        if (!string.IsNullOrEmpty(keycapHint))
        {
            _keycapRow.Children.Add(new PinKeycap { Key = keycapHint });
            _keycapRow.Visibility = Visibility.Visible;
        }
        else
        {
            _keycapRow.Visibility = Visibility.Collapsed;
        }
    }

    /// <summary>Gentle fade + 6pt rise.</summary>
    public void PlayEntrance()
    {
        Opacity = 1.0;
        PinMotion.SlideIn(this, 0, 6, PinMotion.Normal, PinMotion.Gentle());
    }
}
