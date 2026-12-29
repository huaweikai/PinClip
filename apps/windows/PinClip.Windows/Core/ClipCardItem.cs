using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using PinClip.Windows.Generated;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Core;

public enum ClipVisualKind
{
    Image,
    File,
    Color,
    Url,
    Code,
    Text
}

/// <summary>
/// Pre-computed presentation model for a clipboard history card.
/// All content classification, formatting, and brush creation happens once on reload
/// so recycled WPF ListBoxItem containers do zero work while scrolling.
/// </summary>
public sealed class ClipCardItem : INotifyPropertyChanged
{
    private static readonly string[] CodePrefixes =
    [
        "func ", "fn ", "const ", "let ", "var ", "import ", "export ",
        "class ", "struct ", "enum ", "def ", "SELECT ", "curl ", "git ",
        "docker ", "cargo ", "swift ", "npm ", "#!/", "using ", "public ",
        "private ", "namespace ", "async ", "await "
    ];

    private BitmapSource? _thumbnail;
    private bool _thumbLoadStarted;

    public event PropertyChangedEventHandler? PropertyChanged;

    public ClipItem Item { get; }
    public long Id => Item.Id;
    public int? QuickIndex { get; }
    public ClipVisualKind VisualKind { get; }
    public string PreviewText { get; }
    public int CharCount { get; }
    public string KindLabel { get; }
    public string MetricText { get; }
    public string RelativeTime { get; }
    public string? UrlHost { get; }
    public Uri? FullUri { get; }
    public SolidColorBrush? ColorSwatchBrush { get; }
    public string? ThumbnailPath { get; }

    private string _highlightQuery = string.Empty;
    private SourceAppCache.Info? _sourceApp;
    private bool _sourceAppResolved;

    /// <summary>Raw search box text; HighlightTextBlock extracts keyword terms from it.</summary>
    public string HighlightQuery
    {
        get => _highlightQuery;
        set
        {
            if (_highlightQuery == value) return;
            _highlightQuery = value ?? string.Empty;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(HighlightQuery)));
        }
    }

    // Visibility / binding helpers (avoids converter overhead inside recycled cells)
    public bool IsPinned => Item.Pinned;
    public bool IsImage => VisualKind == ClipVisualKind.Image;
    public bool IsFile => VisualKind == ClipVisualKind.File;
    public bool IsColor => VisualKind == ClipVisualKind.Color;
    public bool IsUrl => VisualKind == ClipVisualKind.Url;
    public bool IsCode => VisualKind == ClipVisualKind.Code;
    public bool IsMonoText => VisualKind is ClipVisualKind.Code or ClipVisualKind.Color;
    public bool HasQuickIndex => QuickIndex.HasValue;
    public string QuickIndexText => QuickIndex.HasValue ? QuickIndex.Value.ToString(CultureInfo.InvariantCulture) : string.Empty;

    public Visibility ImageVisualVisibility => IsImage ? Visibility.Visible : Visibility.Collapsed;
    public Visibility ColorVisualVisibility => IsColor ? Visibility.Visible : Visibility.Collapsed;
    public Visibility IconVisualVisibility => (!IsImage && !IsColor) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility PinnedVisibility => IsPinned ? Visibility.Visible : Visibility.Collapsed;
    public Visibility QuickIndexVisibility => HasQuickIndex ? Visibility.Visible : Visibility.Collapsed;
    public Visibility OpenUrlVisibility => IsUrl ? Visibility.Visible : Visibility.Collapsed;
    public Visibility PinToScreenVisibility => (IsImage && !string.IsNullOrEmpty(BestImagePath)) ? Visibility.Visible : Visibility.Collapsed;
    public Visibility AnnotateImageVisibility => PinToScreenVisibility;
    public Visibility MetricVisibility => string.IsNullOrEmpty(MetricText) ? Visibility.Collapsed : Visibility.Visible;

    public string TooltipOpenUrl => L10n.ClipboardTooltipOpenUrl;
    public string TooltipPreview => L10n.ClipboardTooltipPreviewWin;
    public string TooltipPinScreen => L10n.ClipboardTooltipPinScreen;
    public string TooltipAnnotateImage => L10n.ClipboardAnnotateImage;
    public string TooltipTranslate => L10n.ClipboardTooltipTranslateWin;
    public string TooltipPin => L10n.ClipboardTooltipPinWin;
    public string TooltipDelete => L10n.ClipboardTooltipDeleteWin;
    public string TooltipEdit => L10n.ClipboardTooltipEditWin;

    public Visibility EditVisibility => Visibility.Visible;

    private SourceAppCache.Info? SourceApp
    {
        get
        {
            if (!_sourceAppResolved)
            {
                _sourceAppResolved = true;
                _sourceApp = SourceAppCache.Resolve(Item);
            }
            return _sourceApp;
        }
    }

    public Visibility SourceAppVisibility => SourceApp is null ? Visibility.Collapsed : Visibility.Visible;
    public BitmapSource? SourceAppIcon => SourceApp?.Icon;
    public string SourceAppLabel => SourceApp?.Name ?? string.Empty;
    public string SourceAppTooltip => SourceApp is { } info ? $"{L10n.ClipboardSourceTooltip}: {info.Name}" : string.Empty;

    public string LeadingIconGlyph => VisualKind switch
    {
        ClipVisualKind.File => PinClipIcons.Folder,
        ClipVisualKind.Url => PinClipIcons.Language,
        ClipVisualKind.Code => PinClipIcons.Code,
        _ => "\uE8A5"
    };

    public string? BestImagePath => !string.IsNullOrWhiteSpace(Item.ImagePath) && File.Exists(Item.ImagePath)
        ? Item.ImagePath
        : (!string.IsNullOrWhiteSpace(Item.ThumbnailPath) && File.Exists(Item.ThumbnailPath) ? Item.ThumbnailPath : null);

    public BitmapSource? Thumbnail
    {
        get => _thumbnail;
        private set
        {
            if (!ReferenceEquals(_thumbnail, value))
            {
                _thumbnail = value;
                PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Thumbnail)));
            }
        }
    }

    private ClipCardItem(
        ClipItem item,
        int? quickIndex,
        ClipVisualKind visualKind,
        string previewText,
        int charCount,
        string kindLabel,
        string metricText,
        string relativeTime,
        string? urlHost,
        Uri? fullUri,
        SolidColorBrush? colorSwatchBrush,
        string? thumbnailPath,
        BitmapSource? cachedThumb)
    {
        Item = item;
        QuickIndex = quickIndex;
        VisualKind = visualKind;
        PreviewText = previewText;
        CharCount = charCount;
        KindLabel = kindLabel;
        MetricText = BuildMetricWithSnippet(item, metricText);
        RelativeTime = relativeTime;
        UrlHost = urlHost;
        FullUri = fullUri;
        ColorSwatchBrush = colorSwatchBrush;
        ThumbnailPath = thumbnailPath;
        _thumbnail = cachedThumb;
        _thumbLoadStarted = cachedThumb is not null;
    }

    private static string BuildMetricWithSnippet(ClipItem item, string baseMetric)
    {
        var parts = new List<string>(3);
        if (!string.IsNullOrWhiteSpace(item.Note))
        {
            parts.Add($"★ {item.Note}");
        }
        if (item.HasPlaceholders)
        {
            parts.Add($"[{L10n.ClipboardSnippetTplBadge}]");
        }
        if (!string.IsNullOrWhiteSpace(baseMetric))
        {
            parts.Add(baseMetric);
        }
        return string.Join(" · ", parts);
    }

    public void EnsureThumbnailLoaded(ThumbnailCache cache, System.Windows.Threading.Dispatcher dispatcher)
    {
        if (!IsImage || _thumbLoadStarted || string.IsNullOrWhiteSpace(ThumbnailPath)) return;
        _thumbLoadStarted = true;

        var cached = cache.TryGet(ThumbnailPath);
        if (cached is not null)
        {
            Thumbnail = cached;
            return;
        }

        _ = cache.LoadAsync(ThumbnailPath).ContinueWith(t =>
        {
            if (t.IsCompletedSuccessfully && t.Result is { } bmp)
            {
                dispatcher.BeginInvoke(() => Thumbnail = bmp);
            }
        }, TaskScheduler.Default);
    }

    public static ClipCardItem Create(ClipItem item, int index, DateTimeOffset now, ThumbnailCache cache)
    {
        int? quickIndex = index < 9 ? index + 1 : null;
        string relTime = FormatRelativeTime(item.UpdatedAt, now);

        if (item.IsImage)
        {
            string? thumbPath = !string.IsNullOrWhiteSpace(item.ThumbnailPath) && File.Exists(item.ThumbnailPath)
                ? item.ThumbnailPath
                : item.ImagePath;
            string dim = (item.ImageWidth.HasValue && item.ImageHeight.HasValue)
                ? $"{item.ImageWidth} × {item.ImageHeight}"
                : string.Empty;
            var cachedThumb = cache.TryGet(thumbPath);

            return new ClipCardItem(
                item: item,
                quickIndex: quickIndex,
                visualKind: ClipVisualKind.Image,
                previewText: !string.IsNullOrWhiteSpace(item.OcrText) ? item.OcrText : L10n.ClipboardKindImage,
                charCount: 0,
                kindLabel: L10n.ClipboardKindImage,
                metricText: dim,
                relativeTime: relTime,
                urlHost: null,
                fullUri: null,
                colorSwatchBrush: null,
                thumbnailPath: thumbPath,
                cachedThumb: cachedThumb);
        }

        if (item.IsFile)
        {
            var paths = item.FilePaths is { Count: > 0 }
                ? item.FilePaths
                : (item.Content ?? string.Empty).Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
            string first = paths.Count > 0 ? paths[0] : (item.Content ?? string.Empty);
            string name = !string.IsNullOrWhiteSpace(item.PreviewText)
                ? item.PreviewText
                : Path.GetFileName(first);
            string dir = Path.GetDirectoryName(first) ?? string.Empty;
            string fileMetric = paths.Count > 0 ? $"{paths.Count} {L10n.ClipboardFileCountUnit}" : string.Empty;
            return new ClipCardItem(
                item: item,
                quickIndex: quickIndex,
                visualKind: ClipVisualKind.File,
                previewText: string.IsNullOrEmpty(dir) ? name : $"{name}  ·  {dir}",
                charCount: paths.Count,
                kindLabel: L10n.ClipboardKindFile,
                metricText: fileMetric,
                relativeTime: relTime,
                urlHost: null,
                fullUri: null,
                colorSwatchBrush: null,
                thumbnailPath: null,
                cachedThumb: null);
        }

        // Fast path: consume pre-computed Rust core classification & summary (zero string scanning on UI thread)
        if (!string.IsNullOrEmpty(item.VisualKind))
        {
            int rustCharCount = item.CharCount > 0 ? (int)item.CharCount : (item.Content?.Length ?? 0);
            string preview = item.PreviewText ?? CollapseWhitespace(item.Content ?? string.Empty);

            if (item.VisualKind == "color" && item.ColorRgba is { Length: 4 } rgba)
            {
                var c = MediaColor.FromArgb(
                    (byte)Math.Clamp(rgba[3], 0, 255),
                    (byte)Math.Clamp(rgba[0], 0, 255),
                    (byte)Math.Clamp(rgba[1], 0, 255),
                    (byte)Math.Clamp(rgba[2], 0, 255));
                var swatch = new SolidColorBrush(c);
                swatch.Freeze();
                return new ClipCardItem(
                    item: item,
                    quickIndex: quickIndex,
                    visualKind: ClipVisualKind.Color,
                    previewText: preview,
                    charCount: rustCharCount,
                    kindLabel: L10n.ClipboardKindColor,
                    metricText: $"#{c.R:X2}{c.G:X2}{c.B:X2}",
                    relativeTime: relTime,
                    urlHost: null,
                    fullUri: null,
                    colorSwatchBrush: swatch,
                    thumbnailPath: null,
                    cachedThumb: null);
            }

            if (item.VisualKind == "url" && !string.IsNullOrWhiteSpace(item.UrlHost))
            {
                Uri.TryCreate((item.Content ?? string.Empty).Trim(), UriKind.Absolute, out var parsedUri);
                return new ClipCardItem(
                    item: item,
                    quickIndex: quickIndex,
                    visualKind: ClipVisualKind.Url,
                    previewText: preview,
                    charCount: rustCharCount,
                    kindLabel: L10n.ClipboardKindLink,
                    metricText: item.UrlHost,
                    relativeTime: relTime,
                    urlHost: item.UrlHost,
                    fullUri: parsedUri,
                    colorSwatchBrush: null,
                    thumbnailPath: null,
                    cachedThumb: null);
            }

            if (item.VisualKind == "code")
            {
                return new ClipCardItem(
                    item: item,
                    quickIndex: quickIndex,
                    visualKind: ClipVisualKind.Code,
                    previewText: preview,
                    charCount: rustCharCount,
                    kindLabel: L10n.ClipboardKindCode,
                    metricText: $"{rustCharCount} {L10n.ClipboardUnitCharShort}",
                    relativeTime: relTime,
                    urlHost: null,
                    fullUri: null,
                    colorSwatchBrush: null,
                    thumbnailPath: null,
                    cachedThumb: null);
            }

            return new ClipCardItem(
                item: item,
                quickIndex: quickIndex,
                visualKind: ClipVisualKind.Text,
                previewText: preview,
                charCount: rustCharCount,
                kindLabel: L10n.ClipboardKindText,
                metricText: $"{rustCharCount} {L10n.ClipboardUnitCharShort}",
                relativeTime: relTime,
                urlHost: null,
                fullUri: null,
                colorSwatchBrush: null,
                thumbnailPath: null,
                cachedThumb: null);
        }

        string raw = item.Content ?? string.Empty;
        string trimmed = raw.Trim();
        int charCount = raw.Length;
        string singleLine = CollapseWhitespace(trimmed);
        if (singleLine.Length > 200)
        {
            singleLine = singleLine[..200] + "…";
        }

        // 1. Color literal (#RGB, #RRGGBB, #RRGGBBAA, rgb(...), rgba(...))
        if (trimmed.Length <= 42 && TryParseColor(trimmed, out var color, out var displayHex))
        {
            var swatch = new SolidColorBrush(color);
            swatch.Freeze();
            return new ClipCardItem(
                item: item,
                quickIndex: quickIndex,
                visualKind: ClipVisualKind.Color,
                previewText: displayHex,
                charCount: charCount,
                kindLabel: L10n.ClipboardKindColor,
                metricText: $"#{color.R:X2}{color.G:X2}{color.B:X2}",
                relativeTime: relTime,
                urlHost: null,
                fullUri: null,
                colorSwatchBrush: swatch,
                thumbnailPath: null,
                cachedThumb: null);
        }

        // 2. Single-line HTTP/HTTPS URL
        if (!trimmed.Contains('\n')
            && !trimmed.Contains('\r')
            && !trimmed.Contains(' ')
            && (trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
                || trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
            && Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)
            && !string.IsNullOrWhiteSpace(uri.Host))
        {
            return new ClipCardItem(
                item: item,
                quickIndex: quickIndex,
                visualKind: ClipVisualKind.Url,
                previewText: singleLine,
                charCount: charCount,
                kindLabel: L10n.ClipboardKindLink,
                metricText: uri.Host,
                relativeTime: relTime,
                urlHost: uri.Host,
                fullUri: uri,
                colorSwatchBrush: null,
                thumbnailPath: null,
                cachedThumb: null);
        }

        // 3. Code / JSON / CLI snippet
        if (LooksLikeCode(trimmed))
        {
            return new ClipCardItem(
                item: item,
                quickIndex: quickIndex,
                visualKind: ClipVisualKind.Code,
                previewText: singleLine,
                charCount: charCount,
                kindLabel: L10n.ClipboardKindCode,
                metricText: $"{charCount} {L10n.ClipboardUnitCharShort}",
                relativeTime: relTime,
                urlHost: null,
                fullUri: null,
                colorSwatchBrush: null,
                thumbnailPath: null,
                cachedThumb: null);
        }

        // 4. Plain text
        return new ClipCardItem(
            item: item,
            quickIndex: quickIndex,
            visualKind: ClipVisualKind.Text,
            previewText: singleLine,
            charCount: charCount,
            kindLabel: L10n.ClipboardKindText,
            metricText: $"{charCount} {L10n.ClipboardUnitCharShort}",
            relativeTime: relTime,
            urlHost: null,
            fullUri: null,
            colorSwatchBrush: null,
            thumbnailPath: null,
            cachedThumb: null);
    }

    private static string CollapseWhitespace(string s)
    {
        if (string.IsNullOrEmpty(s)) return string.Empty;
        var chars = new char[s.Length];
        int outLen = 0;
        bool lastWasSpace = false;
        foreach (char c in s)
        {
            if (char.IsWhiteSpace(c))
            {
                if (!lastWasSpace)
                {
                    chars[outLen++] = ' ';
                    lastWasSpace = true;
                }
            }
            else
            {
                chars[outLen++] = c;
                lastWasSpace = false;
            }
        }
        return new string(chars, 0, outLen);
    }

    private static bool TryParseColor(string s, out MediaColor color, out string display)
    {
        color = default;
        display = s;

        if (s.StartsWith('#'))
        {
            var hex = s[1..];
            if (hex.Length == 3 && uint.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out uint v3))
            {
                byte r = (byte)(((v3 >> 8) & 0xF) * 17);
                byte g = (byte)(((v3 >> 4) & 0xF) * 17);
                byte b = (byte)((v3 & 0xF) * 17);
                color = MediaColor.FromRgb(r, g, b);
                display = s.ToUpperInvariant();
                return true;
            }
            if (hex.Length == 6 && uint.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out uint v6))
            {
                color = MediaColor.FromRgb((byte)((v6 >> 16) & 0xFF), (byte)((v6 >> 8) & 0xFF), (byte)(v6 & 0xFF));
                display = s.ToUpperInvariant();
                return true;
            }
            if (hex.Length == 8 && uint.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out uint v8))
            {
                // CSS #RRGGBBAA
                color = MediaColor.FromArgb((byte)(v8 & 0xFF), (byte)((v8 >> 24) & 0xFF), (byte)((v8 >> 16) & 0xFF), (byte)((v8 >> 8) & 0xFF));
                display = s.ToUpperInvariant();
                return true;
            }
            return false;
        }

        var lower = s.ToLowerInvariant();
        if ((lower.StartsWith("rgb(", StringComparison.Ordinal) || lower.StartsWith("rgba(", StringComparison.Ordinal))
            && lower.EndsWith(')'))
        {
            int open = lower.IndexOf('(');
            var inner = lower[(open + 1)..^1];
            var parts = inner.Split(',', StringSplitOptions.TrimEntries);
            if (parts.Length is 3 or 4
                && double.TryParse(parts[0], NumberStyles.Float, CultureInfo.InvariantCulture, out double r)
                && double.TryParse(parts[1], NumberStyles.Float, CultureInfo.InvariantCulture, out double g)
                && double.TryParse(parts[2], NumberStyles.Float, CultureInfo.InvariantCulture, out double b))
            {
                byte a = 255;
                if (parts.Length == 4)
                {
                    if (!double.TryParse(parts[3], NumberStyles.Float, CultureInfo.InvariantCulture, out double af))
                    {
                        return false;
                    }
                    a = (byte)Math.Clamp(Math.Round(af * 255.0), 0, 255);
                }
                color = MediaColor.FromArgb(
                    a,
                    (byte)Math.Clamp(Math.Round(r), 0, 255),
                    (byte)Math.Clamp(Math.Round(g), 0, 255),
                    (byte)Math.Clamp(Math.Round(b), 0, 255));
                display = s;
                return true;
            }
        }

        return false;
    }

    private static bool LooksLikeCode(string s)
    {
        if (s.Length < 4) return false;
        if ((s.StartsWith('{') && s.EndsWith('}')) || (s.StartsWith('[') && s.EndsWith(']')))
        {
            return s.Contains(':') || s.Contains('"');
        }
        foreach (var prefix in CodePrefixes)
        {
            if (s.StartsWith(prefix, StringComparison.Ordinal)) return true;
        }
        if (s.Contains('\n') && (s.Contains("->", StringComparison.Ordinal)
                                 || s.Contains("=>", StringComparison.Ordinal)
                                 || s.Contains("();", StringComparison.Ordinal)
                                 || s.Contains(" {\n", StringComparison.Ordinal)
                                 || s.Contains(" {\r\n", StringComparison.Ordinal)))
        {
            return true;
        }
        return false;
    }

    private static string FormatRelativeTime(long unixMs, DateTimeOffset now)
    {
        var dt = DateTimeOffset.FromUnixTimeMilliseconds(unixMs).ToLocalTime();
        var span = now - dt;
        if (span.TotalSeconds < 45) return L10n.ClipboardTimeJustNow;
        if (span.TotalMinutes < 60) return $"{(int)span.TotalMinutes}{L10n.ClipboardTimeMinsSuffix}";
        if (span.TotalHours < 24) return $"{(int)span.TotalHours}{L10n.ClipboardTimeHoursSuffix}";
        int days = (int)span.TotalDays;
        if (days == 1) return L10n.ClipboardTimeYesterday;
        if (days < 7) return $"{days}{L10n.ClipboardTimeDaysSuffix}";
        return dt.ToString("MM-dd");
    }
}
