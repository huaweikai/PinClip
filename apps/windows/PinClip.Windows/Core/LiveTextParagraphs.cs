using System.Text;

namespace PinClip.Windows.Core;

/// <summary>One OCR line in normalized (0..1) top-left image coordinates.</summary>
internal readonly record struct LiveTextLine(string Text, double X, double Y, double Width, double Height);

/// <summary>Consecutive OCR lines merged into a selectable paragraph block.</summary>
internal sealed class LiveTextParagraph
{
    public string Text { get; init; } = string.Empty;
    public int LineCount { get; init; }
    public double X { get; init; }
    public double Y { get; init; }
    public double Width { get; init; }
    public double Height { get; init; }
}

/// <summary>
/// Groups OCR lines into paragraphs using the same reading-order heuristic as macOS Live Text:
/// consecutive lines merge when they are vertically close, horizontally overlapping and similarly sized.
/// </summary>
internal static class LiveTextParagraphs
{
    private const double MaxVerticalGapRatio = 0.65;
    private const double MinVerticalGapRatio = -0.35;
    private const double MinHorizontalOverlapRatio = 0.5;
    private const double MaxHeightRatio = 1.6;

    public static List<LiveTextLine> FromOcrBlocks(IEnumerable<OcrBlock> blocks)
    {
        var lines = new List<LiveTextLine>();
        foreach (var b in blocks)
        {
            if (string.IsNullOrWhiteSpace(b.Text)) continue;
            lines.Add(new LiveTextLine(b.Text, b.X, b.Y, b.Width, b.Height));
        }
        return lines;
    }

    public static List<LiveTextParagraph> Group(IReadOnlyList<LiveTextLine> lines)
    {
        var paragraphs = new List<LiveTextParagraph>();
        var current = new List<LiveTextLine>();

        foreach (var line in lines)
        {
            if (string.IsNullOrWhiteSpace(line.Text) || line.Width <= 0 || line.Height <= 0) continue;
            if (current.Count > 0 && CanMerge(current[^1], line))
            {
                current.Add(line);
            }
            else
            {
                if (current.Count > 0) paragraphs.Add(Build(current));
                current.Clear();
                current.Add(line);
            }
        }

        if (current.Count > 0) paragraphs.Add(Build(current));
        return paragraphs;
    }

    private static bool CanMerge(LiveTextLine prev, LiveTextLine next)
    {
        double maxH = Math.Max(prev.Height, next.Height);
        double minH = Math.Min(prev.Height, next.Height);
        if (maxH <= 0 || minH <= 0) return false;
        if (maxH / minH > MaxHeightRatio) return false;

        // The next line must sit below (with a normal line gap), never beside on the same row.
        double gap = next.Y - (prev.Y + prev.Height);
        if (gap < MinVerticalGapRatio * maxH || gap > MaxVerticalGapRatio * maxH) return false;

        double overlapX = Math.Min(prev.X + prev.Width, next.X + next.Width) - Math.Max(prev.X, next.X);
        double minWidth = Math.Min(prev.Width, next.Width);
        return overlapX >= minWidth * MinHorizontalOverlapRatio;
    }

    private static LiveTextParagraph Build(List<LiveTextLine> lines)
    {
        double left = lines[0].X;
        double top = lines[0].Y;
        double right = lines[0].X + lines[0].Width;
        double bottom = lines[0].Y + lines[0].Height;

        var sb = new StringBuilder();
        for (int i = 0; i < lines.Count; i++)
        {
            var line = lines[i];
            if (i > 0) sb.Append('\n');
            sb.Append(line.Text.Trim());
            left = Math.Min(left, line.X);
            top = Math.Min(top, line.Y);
            right = Math.Max(right, line.X + line.Width);
            bottom = Math.Max(bottom, line.Y + line.Height);
        }

        return new LiveTextParagraph
        {
            Text = sb.ToString(),
            LineCount = lines.Count,
            X = left,
            Y = top,
            Width = Math.Max(0.001, right - left),
            Height = Math.Max(0.001, bottom - top),
        };
    }
}
