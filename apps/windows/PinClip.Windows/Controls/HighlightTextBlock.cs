using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace PinClip.Windows.Controls;

/// <summary>
/// TextBlock that renders search-hit keywords in the accent color + semibold.
/// Inlines are rebuilt only when the text or the highlight query changes.
/// </summary>
public sealed class HighlightTextBlock : TextBlock
{
    public static readonly DependencyProperty ContentProperty = DependencyProperty.Register(
        nameof(Content), typeof(string), typeof(HighlightTextBlock),
        new FrameworkPropertyMetadata(string.Empty, OnContentChanged));

    public static readonly DependencyProperty HighlightQueryProperty = DependencyProperty.Register(
        nameof(HighlightQuery), typeof(string), typeof(HighlightTextBlock),
        new FrameworkPropertyMetadata(string.Empty, OnContentChanged));

    public string Content
    {
        get => (string)GetValue(ContentProperty);
        set => SetValue(ContentProperty, value);
    }

    public string HighlightQuery
    {
        get => (string)GetValue(HighlightQueryProperty);
        set => SetValue(HighlightQueryProperty, value);
    }

    public HighlightTextBlock()
    {
        // Resource lookup needs the control to be in the visual tree; rebuild once loaded
        // so the accent brush resolves from the active theme.
        Loaded += (_, _) => Rebuild();
    }

    private static void OnContentChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
        => ((HighlightTextBlock)d).Rebuild();

    /// <summary>Extracts plain keyword terms, skipping type:/kind:/app: filter tokens.</summary>
    public static string[] ExtractTerms(string? query)
    {
        if (string.IsNullOrWhiteSpace(query)) return [];
        return query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
            .Where(t => !t.StartsWith("type:", StringComparison.OrdinalIgnoreCase)
                     && !t.StartsWith("kind:", StringComparison.OrdinalIgnoreCase)
                     && !t.StartsWith("app:", StringComparison.OrdinalIgnoreCase))
            .ToArray();
    }

    private void Rebuild()
    {
        Inlines.Clear();
        string text = Content ?? string.Empty;
        if (text.Length == 0) return;

        string[] terms = ExtractTerms(HighlightQuery);
        if (terms.Length == 0)
        {
            Inlines.Add(new Run(text));
            return;
        }

        Brush? accent = TryFindResource("PinAccentBrush") as Brush;
        int pos = 0;
        while (pos < text.Length)
        {
            int hitIndex = -1;
            int hitLength = 0;
            for (int i = 0; i < terms.Length; i++)
            {
                int idx = text.IndexOf(terms[i], pos, StringComparison.OrdinalIgnoreCase);
                if (idx >= 0 && (hitIndex < 0 || idx < hitIndex))
                {
                    hitIndex = idx;
                    hitLength = terms[i].Length;
                }
            }
            if (hitIndex < 0) break;
            if (hitIndex > pos) Inlines.Add(new Run(text[pos..hitIndex]));
            var hitRun = new Run(text.Substring(hitIndex, hitLength)) { FontWeight = FontWeights.SemiBold };
            if (accent is not null) hitRun.Foreground = accent;
            Inlines.Add(hitRun);
            pos = hitIndex + hitLength;
        }
        if (pos < text.Length) Inlines.Add(new Run(text[pos..]));
    }
}
