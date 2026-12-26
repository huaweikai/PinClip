using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using PinClip.Windows.Core;

namespace PinClip.Windows.Controls;

/// <summary>
/// Builds the invisible, selectable TextBox used by Windows Live Text overlays.
/// A paragraph block renders as one multi-line TextBox so WPF supports dragging across lines natively.
/// </summary>
internal static class PinLiveTextBox
{
    public static TextBox Create(
        LiveTextParagraph paragraph,
        double canvasWidth,
        double canvasHeight,
        Style? seamlessStyle,
        Brush selectionBrush,
        double maxFontSize = 26)
    {
        double boxWidth = Math.Max(16, paragraph.Width * canvasWidth);
        double boxHeight = Math.Max(12, paragraph.Height * canvasHeight);
        double perLineHeight = boxHeight / Math.Max(1, paragraph.LineCount);

        var tb = new TextBox
        {
            Text = paragraph.Text,
            IsReadOnly = true,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.NoWrap,
            VerticalContentAlignment = VerticalAlignment.Top,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Background = System.Windows.Media.Brushes.Transparent,
            Foreground = System.Windows.Media.Brushes.Transparent,
            CaretBrush = System.Windows.Media.Brushes.Transparent,
            SelectionBrush = selectionBrush,
            SelectionOpacity = 0.30,
            BorderBrush = System.Windows.Media.Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0),
            Cursor = System.Windows.Input.Cursors.IBeam,
            FontSize = Math.Clamp(perLineHeight * 0.72, 9, maxFontSize),
            Width = boxWidth,
            Height = boxHeight,
        };
        TextBlock.SetLineHeight(tb, Math.Max(1.0, perLineHeight));
        TextBlock.SetLineStackingStrategy(tb, LineStackingStrategy.BlockLineHeight);
        if (seamlessStyle is not null) tb.Style = seamlessStyle;
        return tb;
    }
}
