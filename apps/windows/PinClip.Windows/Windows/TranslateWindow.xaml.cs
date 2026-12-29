using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Controls;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;

namespace PinClip.Windows.Windows;

public partial class TranslateWindow : Window
{
    private sealed record LangOption(string Code, Func<string> LabelProvider)
    {
        public override string ToString() => LabelProvider();
    }

    private sealed record ProviderOption(string Id, string Label)
    {
        public override string ToString() => Label;
    }

    private static readonly LangOption[] TargetLanguages =
    [
        new("auto", () => L10n.TranslateTargetAuto),
        new("zh-CN", () => "简体中文"),
        new("en", () => "English"),
        new("ja", () => "日本語"),
        new("ko", () => "한국어"),
        new("fr", () => "Français"),
        new("de", () => "Deutsch"),
        new("es", () => "Español")
    ];

    private readonly PinClipClient _core;
    private bool _isImageMode;
    private bool _suppressSelectionEvents;
    private long _activeJobId;
    private string? _currentImagePath;
    private bool _ownsCurrentImageFile;
    private uint _currentImageWidth;
    private uint _currentImageHeight;
    private List<TranslatedBlock> _currentBlocks = [];

    private string? _lastProviderId;
    private string? _fallbackFromProviderId;
    private string? _detectedSourceLang;
    private string? _resolvedTargetLang;
    private long? _currentHistoryId;
    private bool _isCurrentStarred;
    private Func<string>? _statusNoticeProvider;
    private bool _isBusy;
    private string _activeImageView = "overlay";
    private bool _suppressSegmentEvents;
    private readonly WindowAnimator _animator;
    private readonly SpeechService _speech = new();
    private DispatcherTimer? _autoCloseAfterCopyTimer;

    public event Action<string, bool>? PinTextRequested;

    public TranslateWindow(PinClipClient core)
    {
        InitializeComponent();
        Win32Interop.ConfigureCustomChrome(this, Win32Interop.DWMSBT_MAINWINDOW);
        _core = core;
        _animator = new WindowAnimator(this);
        _core.PluginsChanged += RefreshProviders;

        ImageViewSegment.SelectionChanged += key =>
        {
            if (_suppressSegmentEvents) return;
            _activeImageView = key;
            if (IsLoaded) UpdateImageViewVisibility();
        };

        PopulateTargetLanguages();
        RefreshProviders();
        RefreshLocalizedText();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_MAINWINDOW);
    }

    protected override void OnClosed(EventArgs e)
    {
        _speech.Dispose();
        CancelAutoCloseAfterCopy();
        _core.PluginsChanged -= RefreshProviders;
        ImageScanBeam.Stop();
        HudLayer.Teardown();
        ReleaseOwnedTempImage();
        PreviewImage.Source = null;
        base.OnClosed(e);
    }

    private void ReleaseOwnedTempImage()
    {
        if (_ownsCurrentImageFile && !string.IsNullOrWhiteSpace(_currentImagePath))
        {
            Win32Interop.TryDeleteFile(_currentImagePath);
        }
        _currentImagePath = null;
        _ownsCurrentImageFile = false;
    }

    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    public void RefreshLocalizedText()
    {
        Title = L10n.TranslateWindowTitle;
        TitleHeaderText.Text = Title;
        SourceHeading.Text = L10n.TranslateSourceHeadingWin;
        ResultHeading.Text = L10n.TranslateResultLabel;
        NamingLabel.Text = L10n.TranslateNamingLabel;
        ClearSourceBtn.Content = L10n.TranslateClear;
        SpeakSourceBtn.ToolTip = L10n.TranslateSpeakSource;
        SpeakResultBtn.ToolTip = L10n.TranslateSpeakResult;
        UpdateStarButtonUi();
        PinResultLabel.Text = L10n.TranslatePinResult;
        PinResultBtn.ToolTip = L10n.TranslatePinTooltip;
        ReplaceResultLabel.Text = L10n.TranslateReplaceOriginal;
        ReplaceResultBtn.ToolTip = L10n.TranslateReplaceTooltipWin;
        CopyResultLabel.Text = L10n.TranslateCopyAll;
        RetranslateBtnLabel.Text = L10n.TranslateAction;
        _suppressSegmentEvents = true;
        ImageViewSegment.SetItems([
            new PinSegmentItem("overlay", L10n.TranslateModeOverlay),
            new PinSegmentItem("original", L10n.TranslateModeLivetext),
            new PinSegmentItem("bilingual", L10n.TranslateModeBilingual),
        ]);
        ImageViewSegment.SelectedKey = _activeImageView;
        _suppressSegmentEvents = false;
        PinImageResultBtn.Content = L10n.TranslatePinResult;
        PinImageResultBtn.ToolTip = L10n.TranslatePinTooltip;
        CopyOrigImageTextBtn.Content = L10n.TranslateCopyOrig;
        CopyAllImageTextBtn.Content = L10n.TranslateCopyAll;
        ImageLoadingText.Text = L10n.TranslateLoadingOcr;

        var selectedIdx = TargetLangCombo.SelectedIndex;
        PopulateTargetLanguages();
        TargetLangCombo.SelectedIndex = Math.Max(0, selectedIdx);

        UpdateDetectionAndStatusUi();
    }

    private void PopulateTargetLanguages()
    {
        _suppressSelectionEvents = true;
        TargetLangCombo.Items.Clear();
        foreach (var lang in TargetLanguages)
        {
            TargetLangCombo.Items.Add(lang);
        }
        TargetLangCombo.SelectedIndex = 0;
        _suppressSelectionEvents = false;
    }

    private void RefreshProviders()
    {
        _suppressSelectionEvents = true;
        var prevId = (ProviderCombo.SelectedItem as ProviderOption)?.Id;
        ProviderCombo.Items.Clear();

        var plugins = _core.ListTranslatorPlugins().Where(p => p.Enabled).ToList();
        if (plugins.Count == 0)
        {
            plugins = _core.ListTranslatorPlugins();
        }

        int selectIdx = 0;
        for (int i = 0; i < plugins.Count; i++)
        {
            var p = plugins[i];
            var badge = p.IsDefault ? " ★" : string.Empty;
            ProviderCombo.Items.Add(new ProviderOption(p.Id, $"{p.Name}{badge}"));
            if (prevId is not null && p.Id == prevId) selectIdx = i;
            else if (prevId is null && p.IsDefault) selectIdx = i;
        }

        if (ProviderCombo.Items.Count > 0)
        {
            ProviderCombo.SelectedIndex = selectIdx;
        }
        _suppressSelectionEvents = false;
    }

    private void ResetTranslationMeta()
    {
        _speech.Stop();
        _lastProviderId = null;
        _fallbackFromProviderId = null;
        _detectedSourceLang = null;
        _resolvedTargetLang = null;
        _currentHistoryId = null;
        _isCurrentStarred = false;
        _statusNoticeProvider = null;
        _isBusy = false;
        ClearDictionaryUi();
        ClearNamingChips();
        UpdateStarButtonUi();
        UpdateDetectionAndStatusUi();
    }

    public void ShowEmpty()
    {
        CancelAutoCloseAfterCopy();
        ReleaseOwnedTempImage();
        PreviewImage.Source = null;
        SwitchToTextMode();
        SourceTextBox.Text = string.Empty;
        ResultTextBox.Text = string.Empty;
        ClearError();
        ResetTranslationMeta();
        ShowAndActivate();
        SourceTextBox.Focus();
    }

    public void ShowWithText(string text)
    {
        CancelAutoCloseAfterCopy();
        ReleaseOwnedTempImage();
        PreviewImage.Source = null;
        SwitchToTextMode();
        SourceTextBox.Text = text;
        ResultTextBox.Text = string.Empty;
        ClearError();
        ResetTranslationMeta();
        ShowAndActivate();
        if (!string.IsNullOrWhiteSpace(text))
        {
            _ = RunTextTranslationAsync();
        }
        else
        {
            SourceTextBox.Focus();
        }
    }

    public void ShowWithImageFile(string pngPath, uint width, uint height, bool ownsTempFile = false)
    {
        CancelAutoCloseAfterCopy();
        if (!string.Equals(_currentImagePath, pngPath, StringComparison.OrdinalIgnoreCase))
        {
            ReleaseOwnedTempImage();
        }

        _isImageMode = true;
        TextModePanel.Visibility = Visibility.Collapsed;
        ImageModePanel.Visibility = Visibility.Visible;
        ClearError();
        ResetTranslationMeta();

        _currentImagePath = pngPath;
        _ownsCurrentImageFile = ownsTempFile;
        _currentImageWidth = width;
        _currentImageHeight = height;
        _currentBlocks = [];
        OverlayCanvas.Children.Clear();
        BilingualListPanel.Children.Clear();

        LoadPreviewImage(pngPath);
        _activeImageView = "overlay";
        _suppressSegmentEvents = true;
        ImageViewSegment.SelectedKey = "overlay";
        _suppressSegmentEvents = false;
        UpdateImageViewVisibility();

        // Size comfortably for image viewing
        Width = Math.Clamp(Math.Max(Width, 680), 560, 1080);
        Height = Math.Clamp(Math.Max(Height, 560), 460, 820);
        ShowAndActivate();

        _ = RunImageTranslationAsync(pngPath);
    }

    private void SwitchToTextMode()
    {
        _isImageMode = false;
        TextModePanel.Visibility = Visibility.Visible;
        ImageModePanel.Visibility = Visibility.Collapsed;
    }

    private void ShowAndActivate()
    {
        bool wasVisible = IsVisible;
        Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
        if (!wasVisible)
        {
            _animator.AnimateIn(RootGrid);
        }
    }

    private string? SelectedProviderId => (ProviderCombo.SelectedItem as ProviderOption)?.Id;
    private string SelectedTargetLang => (TargetLangCombo.SelectedItem as LangOption)?.Code ?? "auto";

    private void UpdateDetectionAndStatusUi()
    {
        SourceDetectText.Text = string.IsNullOrWhiteSpace(_detectedSourceLang)
            ? L10n.TranslateSourceAuto
            : $"{L10n.TranslateSourceAuto} · {LocalizedLangName(_detectedSourceLang)}";

        if (_statusNoticeProvider is not null)
        {
            StatusLabel.Text = _statusNoticeProvider();
            return;
        }

        if (_isBusy)
        {
            return;
        }

        if (string.IsNullOrWhiteSpace(_lastProviderId))
        {
            StatusLabel.Text = string.Empty;
            return;
        }

        string srcName = string.IsNullOrWhiteSpace(_detectedSourceLang)
            ? L10n.TranslateSourceAuto
            : LocalizedLangName(_detectedSourceLang);
        string tgtName = string.IsNullOrWhiteSpace(_resolvedTargetLang)
            ? SelectedTargetLang
            : LocalizedLangName(_resolvedTargetLang);

        string providerDisplay = string.IsNullOrWhiteSpace(_fallbackFromProviderId)
            ? ProviderDisplayName(_lastProviderId)
            : $"{L10n.TranslateFallbackPrefix}{ProviderDisplayName(_fallbackFromProviderId)} → {ProviderDisplayName(_lastProviderId)}";

        StatusLabel.Text = _isImageMode
            ? $"{providerDisplay}  ·  {_currentBlocks.Count} {L10n.TranslateBlocksUnit}  ·  {srcName} → {tgtName}"
            : $"{providerDisplay}  ·  {srcName} → {tgtName}";
    }

    private string ProviderDisplayName(string id)
    {
        foreach (var item in ProviderCombo.Items)
        {
            if (item is ProviderOption opt && opt.Id == id)
            {
                return opt.Label.Replace(" ★", string.Empty);
            }
        }
        return id;
    }

    private static string LocalizedLangName(string code)
    {
        var lower = code.Trim().ToLowerInvariant();
        return lower switch
        {
            "zh" or "zh-cn" or "zh-hans" => L10n.TranslateLangZhCn,
            "zh-tw" or "zh-hk" or "zh-hant" => L10n.TranslateLangZhTw,
            _ when lower.StartsWith("en", StringComparison.Ordinal) => L10n.TranslateLangEn,
            _ when lower.StartsWith("ja", StringComparison.Ordinal) => L10n.TranslateLangJa,
            _ when lower.StartsWith("ko", StringComparison.Ordinal) => L10n.TranslateLangKo,
            _ when lower.StartsWith("fr", StringComparison.Ordinal) => L10n.TranslateLangFr,
            _ when lower.StartsWith("de", StringComparison.Ordinal) => L10n.TranslateLangDe,
            _ when lower.StartsWith("es", StringComparison.Ordinal) => L10n.TranslateLangEs,
            _ when lower.StartsWith("ru", StringComparison.Ordinal) => L10n.TranslateLangRu,
            _ => code
        };
    }

    private async Task RunTextTranslationAsync()
    {
        var text = SourceTextBox.Text.Trim();
        if (string.IsNullOrEmpty(text)) return;
        CancelAutoCloseAfterCopy();

        long jobId = ++_activeJobId;
        ClearError();
        _statusNoticeProvider = null;
        _isBusy = true;
        _currentHistoryId = null;
        _isCurrentStarred = false;
        UpdateStarButtonUi();
        ClearDictionaryUi();
        ClearNamingChips();
        ResultTextBox.Visibility = Visibility.Collapsed;
        ResultSkeletonPanel.Visibility = Visibility.Visible;
        StatusLabel.Text = L10n.TranslateLoadingText;

        try
        {
            var resp = await _core.TranslateTextAsync(new TranslateRequest
            {
                Text = text,
                SourceLang = "auto",
                TargetLang = SelectedTargetLang,
                ProviderId = SelectedProviderId
            });

            if (jobId != _activeJobId) return;
            _isBusy = false;
            ResultSkeletonPanel.Visibility = Visibility.Collapsed;
            ResultTextBox.Visibility = Visibility.Visible;
            ResultTextBox.Text = resp.TranslatedText;
            PinMotion.SlideIn(ResultTextBox, 0, 4, PinMotion.Normal, PinMotion.Gentle());
            _lastProviderId = resp.ProviderId;
            _fallbackFromProviderId = resp.FallbackFrom;
            _detectedSourceLang = resp.DetectedSourceLang;
            _resolvedTargetLang = resp.ResolvedTargetLang;
            _currentHistoryId = resp.HistoryId;
            _isCurrentStarred = resp.HistoryStarred;
            UpdateStarButtonUi();
            RenderDictionaryUi(resp.Dictionary);
            UpdateDetectionAndStatusUi();

            try
            {
                var variants = await _core.DevIdentifierCasesAsync(resp.TranslatedText);
                if (jobId == _activeJobId)
                {
                    RenderNamingChips(variants);
                }
            }
            catch
            {
                // Naming suggestions are best-effort.
            }
        }
        catch (Exception ex)
        {
            if (jobId != _activeJobId) return;
            _isBusy = false;
            ResultSkeletonPanel.Visibility = Visibility.Collapsed;
            ResultTextBox.Visibility = Visibility.Visible;
            StatusLabel.Text = string.Empty;
            ShowError(ex.Message);
        }
    }

    private async Task RunImageTranslationAsync(string pngPath)
    {
        long jobId = ++_activeJobId;
        ClearError();
        _statusNoticeProvider = null;
        _isBusy = true;
        ImageScanBeam.Start();
        ImageLoadingOverlay.Visibility = Visibility.Visible;
        StatusLabel.Text = L10n.TranslateLoadingOcrShort;

        try
        {
            var result = await _core.TranslateImageFileAsync(pngPath, SelectedProviderId, SelectedTargetLang);
            if (jobId != _activeJobId) return;

            _isBusy = false;
            _currentBlocks = result.Blocks;
            _currentImageWidth = result.ImageWidth;
            _currentImageHeight = result.ImageHeight;
            _lastProviderId = result.ProviderId;
            _fallbackFromProviderId = result.FallbackFrom;
            _detectedSourceLang = result.DetectedSourceLang;
            _resolvedTargetLang = result.ResolvedTargetLang;
            ImageScanBeam.Stop();
            ImageLoadingOverlay.Visibility = Visibility.Collapsed;
            UpdateDetectionAndStatusUi();

            RenderOverlayBlocks(animate: true);
            RenderBilingualList();
        }
        catch (Exception ex)
        {
            if (jobId != _activeJobId) return;
            _isBusy = false;
            ImageScanBeam.Stop();
            ImageLoadingOverlay.Visibility = Visibility.Collapsed;
            StatusLabel.Text = string.Empty;
            ShowError(ex.Message);
        }
    }

    private async Task RetranslateCurrentBlocksAsync()
    {
        if (_currentBlocks.Count == 0)
        {
            if (!string.IsNullOrEmpty(_currentImagePath))
            {
                await RunImageTranslationAsync(_currentImagePath);
            }
            return;
        }

        long jobId = ++_activeJobId;
        ClearError();
        _statusNoticeProvider = null;
        _isBusy = true;
        ImageScanBeam.Start();
        ImageLoadingOverlay.Visibility = Visibility.Visible;
        StatusLabel.Text = L10n.TranslateRetranslating;

        try
        {
            var res = await _core.RetranslateBlocksAsync(_currentBlocks, SelectedProviderId, SelectedTargetLang);
            if (jobId != _activeJobId) return;

            _isBusy = false;
            _currentBlocks = res.Blocks;
            _lastProviderId = res.ProviderId;
            _fallbackFromProviderId = res.FallbackFrom;
            _detectedSourceLang = res.DetectedSourceLang;
            _resolvedTargetLang = res.ResolvedTargetLang;
            ImageScanBeam.Stop();
            ImageLoadingOverlay.Visibility = Visibility.Collapsed;
            UpdateDetectionAndStatusUi();

            RenderOverlayBlocks(animate: true);
            RenderBilingualList();
        }
        catch (Exception ex)
        {
            if (jobId != _activeJobId) return;
            _isBusy = false;
            ImageScanBeam.Stop();
            ImageLoadingOverlay.Visibility = Visibility.Collapsed;
            ShowError(ex.Message);
        }
    }

    private void LoadPreviewImage(string pngPath)
    {
        if (!File.Exists(pngPath)) return;
        var bmp = new BitmapImage();
        bmp.BeginInit();
        bmp.CacheOption = BitmapCacheOption.OnLoad;
        bmp.UriSource = new Uri(pngPath);
        bmp.EndInit();
        bmp.Freeze();
        PreviewImage.Source = bmp;
        LayoutImageStage();
    }

    private void LayoutImageStage()
    {
        if (_currentImageWidth == 0 || _currentImageHeight == 0) return;
        double availW = Math.Max(100, ImageStageBorder.ActualWidth - 16);
        double availH = Math.Max(100, ImageStageBorder.ActualHeight - 16);
        double scale = Math.Min(availW / _currentImageWidth, availH / _currentImageHeight);
        scale = Math.Min(scale, 1.5);

        double dispW = Math.Max(60, _currentImageWidth * scale);
        double dispH = Math.Max(40, _currentImageHeight * scale);
        ImageCanvasContainer.Width = dispW;
        ImageCanvasContainer.Height = dispH;
        OverlayCanvas.Width = dispW;
        OverlayCanvas.Height = dispH;
        RenderOverlayBlocks(animate: false);
    }

    private void RenderOverlayBlocks(bool animate = false)
    {
        OverlayCanvas.Children.Clear();
        if (_currentBlocks.Count == 0 || OverlayCanvas.Width <= 0 || OverlayCanvas.Height <= 0) return;

        double cw = OverlayCanvas.Width;
        double ch = OverlayCanvas.Height;

        if (_activeImageView == "original")
        {
            // Original-image Live Text: merge OCR lines into paragraphs so dragging selects across lines.
            var seamlessStyle = TryFindResource("SeamlessTextBoxStyle") as Style;
            var selBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0xFF, 0x3B, 0x82, 0xF6));
            selBrush.Freeze();
            var lines = new List<LiveTextLine>(_currentBlocks.Count);
            foreach (var blk in _currentBlocks)
            {
                lines.Add(new LiveTextLine(blk.Original, blk.X, blk.Y, blk.Width, blk.Height));
            }
            var paragraphs = LiveTextParagraphs.Group(lines);
            for (int i = 0; i < paragraphs.Count; i++)
            {
                var paragraph = paragraphs[i];
                var tb = PinLiveTextBox.Create(paragraph, cw, ch, seamlessStyle, selBrush, maxFontSize: 28);
                Canvas.SetLeft(tb, paragraph.X * cw);
                Canvas.SetTop(tb, paragraph.Y * ch);
                OverlayCanvas.Children.Add(tb);
                if (animate && i < 20)
                {
                    PinMotion.FadeInDelayed(tb, TimeSpan.FromMilliseconds(i * DesignTokens.Motion.StaggerMs), PinMotion.Fast);
                }
            }
            return;
        }

        for (int i = 0; i < _currentBlocks.Count; i++)
        {
            var blk = _currentBlocks[i];
            double bx = blk.X * cw;
            double by = blk.Y * ch;
            double bw = Math.Max(18, blk.Width * cw);
            double bh = Math.Max(14, blk.Height * ch);

            var bg = ColorParser.ParseCssBrush(blk.BgColor, new SolidColorBrush(System.Windows.Media.Color.FromArgb(0xEB, 0x18, 0x18, 0x1B)));
            var fg = ColorParser.ParseCssBrush(blk.TextColor, System.Windows.Media.Brushes.White);

            var border = new Border
            {
                Width = bw + 4,
                MinHeight = bh + 2,
                Background = bg,
                CornerRadius = new CornerRadius(3),
                Padding = new Thickness(3, 1, 3, 1),
                ToolTip = $"{blk.Original}\n→ {blk.Translated}",
                Child = new System.Windows.Controls.TextBox
                {
                    Style = (Style)FindResource("SeamlessTextBoxStyle"),
                    Text = blk.Translated,
                    IsReadOnly = true,
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = fg,
                    FontSize = Math.Clamp(bh * 0.65, 10, 22),
                    VerticalContentAlignment = VerticalAlignment.Center
                }
            };
            Canvas.SetLeft(border, Math.Max(0, bx - 2));
            Canvas.SetTop(border, Math.Max(0, by - 1));
            OverlayCanvas.Children.Add(border);

            if (animate && i < 20)
            {
                PinMotion.FadeInDelayed(border, TimeSpan.FromMilliseconds(i * DesignTokens.Motion.StaggerMs), PinMotion.Fast);
            }
        }
    }

    private void RenderBilingualList()
    {
        BilingualListPanel.Children.Clear();
        foreach (var blk in _currentBlocks)
        {
            var card = new Border
            {
                CornerRadius = new CornerRadius(9),
                Background = (System.Windows.Media.Brush)FindResource("PinCardBrush"),
                BorderBrush = (System.Windows.Media.Brush)FindResource("PinBorderBrush"),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(12, 8, 12, 8),
                Margin = new Thickness(0, 0, 0, 8)
            };

            var stack = new StackPanel();
            stack.Children.Add(new System.Windows.Controls.TextBox
            {
                Style = (Style)FindResource("SeamlessTextBoxStyle"),
                Text = blk.Original,
                IsReadOnly = true,
                TextWrapping = TextWrapping.Wrap,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush"),
                FontSize = 12.5
            });
            stack.Children.Add(new System.Windows.Controls.TextBox
            {
                Style = (Style)FindResource("SeamlessTextBoxStyle"),
                Text = blk.Translated,
                IsReadOnly = true,
                TextWrapping = TextWrapping.Wrap,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush"),
                FontSize = 14,
                Margin = new Thickness(0, 4, 0, 0)
            });

            card.Child = stack;
            BilingualListPanel.Children.Add(card);
        }
    }

    private void UpdateImageViewVisibility()
    {
        if (BilingualScroll is null || ImageStageBorder is null) return;
        bool bilingual = _activeImageView == "bilingual";
        BilingualScroll.Visibility = bilingual ? Visibility.Visible : Visibility.Collapsed;
        ImageStageBorder.Visibility = bilingual ? Visibility.Collapsed : Visibility.Visible;
        if (!bilingual)
        {
            RenderOverlayBlocks(animate: false);
        }
    }

    private void ImageStageBorder_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        LayoutImageStage();
    }

    private void ProviderCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSelectionEvents || !IsLoaded) return;
        TriggerCurrentTranslation();
    }

    private void TargetLangCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSelectionEvents || !IsLoaded) return;
        TriggerCurrentTranslation();
    }

    private void RetranslateBtn_Click(object sender, RoutedEventArgs e) => TriggerCurrentTranslation();

    private void TriggerCurrentTranslation()
    {
        if (_isImageMode)
        {
            _ = RetranslateCurrentBlocksAsync();
        }
        else
        {
            _ = RunTextTranslationAsync();
        }
    }

    private void SourceTextBox_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift))
        {
            e.Handled = true;
            ReplaceOriginalWithTranslated();
        }
        else if (e.Key == Key.Enter && Keyboard.Modifiers == ModifierKeys.Control)
        {
            e.Handled = true;
            _ = RunTextTranslationAsync();
        }
    }

    private void ClearSourceBtn_Click(object sender, RoutedEventArgs e)
    {
        SourceTextBox.Text = string.Empty;
        ResultTextBox.Text = string.Empty;
        ResetTranslationMeta();
        SourceTextBox.Focus();
    }

    private void SpeakSourceBtn_Click(object sender, RoutedEventArgs e)
    {
        var text = SourceTextBox.Text.Trim();
        if (string.IsNullOrEmpty(text)) return;
        _speech.ToggleSpeak(text, _detectedSourceLang, SpeechService.Target.Source);
    }

    private void SpeakResultBtn_Click(object sender, RoutedEventArgs e)
    {
        var text = ResultTextBox.Text.Trim();
        if (string.IsNullOrEmpty(text)) return;
        _speech.ToggleSpeak(text, _resolvedTargetLang ?? SelectedTargetLang, SpeechService.Target.Result);
    }

    private void StarResultBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentHistoryId is not { } id) return;
        try
        {
            _isCurrentStarred = _core.ToggleTranslateHistoryStar(id);
            UpdateStarButtonUi();
            string msg = _isCurrentStarred ? L10n.TranslateStarredToast : L10n.TranslateUnstarredToast;
            HudLayer.Show(msg, _isCurrentStarred ? "\uE735" : "\uE734");
            _statusNoticeProvider = () => msg;
            UpdateDetectionAndStatusUi();
        }
        catch (Exception ex)
        {
            ShowError(ex.Message);
        }
    }

    private void UpdateStarButtonUi()
    {
        if (StarResultBtn is null) return;
        StarResultBtn.Visibility = _currentHistoryId.HasValue ? Visibility.Visible : Visibility.Collapsed;
        StarResultIcon.Text = _isCurrentStarred ? PinClipIcons.StarFilled : PinClipIcons.Star;
        StarResultIcon.SetResourceReference(
            TextBlock.ForegroundProperty,
            _isCurrentStarred ? "PinWarningBrush" : "PinTextSecondaryBrush");
        StarResultBtn.ToolTip = _isCurrentStarred ? L10n.TranslateStarRemove : L10n.TranslateStarAdd;
    }

    private void ClearDictionaryUi()
    {
        if (PhoneticBadge is not null)
        {
            PhoneticBadge.Visibility = Visibility.Collapsed;
            PhoneticText.Text = string.Empty;
        }
        if (DictGroupsPanel is not null)
        {
            DictGroupsPanel.Children.Clear();
            DictBarBorder.Visibility = Visibility.Collapsed;
        }
    }

    private void RenderDictionaryUi(DictionaryEntry? dict)
    {
        ClearDictionaryUi();
        if (dict is null || dict.IsEmpty) return;

        if (!string.IsNullOrWhiteSpace(dict.Phonetic))
        {
            PhoneticText.Text = $"/{dict.Phonetic}/";
            PhoneticBadge.Visibility = Visibility.Visible;
        }

        if (dict.Groups.Count == 0) return;

        var chipStyle = TryFindResource("SecondaryButtonStyle") as Style;
        foreach (var group in dict.Groups)
        {
            var row = new DockPanel { Margin = new Thickness(0, 0, 0, 5) };
            var posBadge = new Border
            {
                CornerRadius = new CornerRadius(4),
                Padding = new Thickness(6, 2, 6, 2),
                Margin = new Thickness(0, 0, 8, 0),
                VerticalAlignment = VerticalAlignment.Top,
                Child = new TextBlock
                {
                    Text = group.Pos,
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                }
            };
            posBadge.SetResourceReference(Border.BackgroundProperty, "PinAccentSoftBrush");
            ((TextBlock)posBadge.Child).SetResourceReference(TextBlock.ForegroundProperty, "PinAccentBrush");
            DockPanel.SetDock(posBadge, Dock.Left);
            row.Children.Add(posBadge);

            var wrap = new WrapPanel { Orientation = Orientation.Horizontal };
            foreach (var term in group.Terms)
            {
                var captured = term;
                var btn = new System.Windows.Controls.Button
                {
                    Content = captured,
                    FontSize = 11.5,
                    Padding = new Thickness(7, 2, 7, 2),
                    Margin = new Thickness(0, 0, 5, 4),
                    Cursor = System.Windows.Input.Cursors.Hand,
                };
                if (chipStyle is not null) btn.Style = chipStyle;
                btn.Click += (_, _) =>
                {
                    try
                    {
                        System.Windows.Clipboard.SetText(captured);
                        HudLayer.Show(L10n.TranslateDictCopied, "\uE73E");
                    }
                    catch { /* ignore transient clipboard lock */ }
                };
                wrap.Children.Add(btn);
            }
            row.Children.Add(wrap);
            DictGroupsPanel.Children.Add(row);
        }

        DictBarBorder.Visibility = Visibility.Visible;
    }

    private void PinResultBtn_Click(object sender, RoutedEventArgs e)
    {
        string text = _isImageMode
            ? string.Join(Environment.NewLine, _currentBlocks.Select(b => b.Translated))
            : ResultTextBox.Text;
        if (string.IsNullOrWhiteSpace(text)) return;
        CancelAutoCloseAfterCopy();
        bool isCode = text.Contains('\n') && (text.Contains('{') || text.Contains("func ") || text.Contains("const ") || text.Contains("def "));
        PinTextRequested?.Invoke(text, isCode);
        HudLayer.Show(L10n.TranslatePinnedToast, "\uE718");
        _statusNoticeProvider = () => L10n.TranslatePinnedToast;
        UpdateDetectionAndStatusUi();
    }

    private void ReplaceResultBtn_Click(object sender, RoutedEventArgs e)
    {
        ReplaceOriginalWithTranslated();
    }

    private void ReplaceOriginalWithTranslated()
    {
        if (_isImageMode) return;
        string text = ResultTextBox.Text;
        if (string.IsNullOrWhiteSpace(text)) return;
        _speech.Stop();
        CancelAutoCloseAfterCopy();
        Close();
        _ = Task.Run(() =>
        {
            try { _core.CopyClipboardText(text, autoPaste: true); }
            catch { /* ignore transient clipboard lock */ }
        });
    }

    private void CopyResultBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(ResultTextBox.Text))
        {
            try
            {
                System.Windows.Clipboard.SetText(ResultTextBox.Text);
            }
            catch (Exception ex)
            {
                ShowError(ex.Message);
                return;
            }
            CheckMorph.Play(CopyResultBtn, CopyResultIcon, PinVectorIcons.Copy, CopyResultLabel, L10n.TranslateCopyAll, L10n.ClipboardCopied);
            HudLayer.Show(L10n.TranslateCopiedSingle, "\uE73E");
            _statusNoticeProvider = () => L10n.TranslateCopiedSingle;
            UpdateDetectionAndStatusUi();
            ScheduleAutoCloseAfterCopy();
        }
    }

    /// <summary>Dismisses the translate window shortly after copying the translated text,
    /// leaving enough time for the check-mark morph + HUD feedback to read.</summary>
    private void ScheduleAutoCloseAfterCopy()
    {
        CancelAutoCloseAfterCopy();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(700) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            if (ReferenceEquals(_autoCloseAfterCopyTimer, timer))
            {
                _autoCloseAfterCopyTimer = null;
            }
            Close();
        };
        _autoCloseAfterCopyTimer = timer;
        timer.Start();
    }

    private void CancelAutoCloseAfterCopy()
    {
        _autoCloseAfterCopyTimer?.Stop();
        _autoCloseAfterCopyTimer = null;
    }

    private void CopyOrigImageTextBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentBlocks.Count == 0) return;
        var all = string.Join(Environment.NewLine, _currentBlocks.Select(b => b.Original));
        System.Windows.Clipboard.SetText(all);
        PinMotion.Pop(CopyOrigImageTextBtn, 1.08, PinMotion.Instant, PinMotion.Snappy());
        HudLayer.Show(L10n.TranslateCopiedOrig, "\uE73E");
        _statusNoticeProvider = () => L10n.TranslateCopiedOrig;
        UpdateDetectionAndStatusUi();
    }

    private void CopyAllImageTextBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentBlocks.Count == 0) return;
        var all = string.Join(Environment.NewLine, _currentBlocks.Select(b => b.Translated));
        System.Windows.Clipboard.SetText(all);
        PinMotion.Pop(CopyAllImageTextBtn, 1.08, PinMotion.Instant, PinMotion.Snappy());
        HudLayer.Show(L10n.TranslateCopiedTrans, "\uE73E");
        _statusNoticeProvider = () => L10n.TranslateCopiedTrans;
        UpdateDetectionAndStatusUi();
    }

    private void PinTopBtn_Changed(object sender, RoutedEventArgs e)
    {
        Topmost = PinTopBtn.IsChecked == true;
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift) && !_isImageMode)
        {
            e.Handled = true;
            ReplaceOriginalWithTranslated();
            return;
        }
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
    }

    private void ClearNamingChips()
    {
        NamingChipsPanel.Children.Clear();
        NamingBarBorder.Visibility = Visibility.Collapsed;
    }

    private void RenderNamingChips(List<IdentifierVariant> variants)
    {
        NamingChipsPanel.Children.Clear();
        if (variants.Count == 0)
        {
            NamingBarBorder.Visibility = Visibility.Collapsed;
            return;
        }

        NamingLabel.Text = L10n.TranslateNamingLabel;
        var chipStyle = TryFindResource("SecondaryButtonStyle") as Style;
        var monoFont = TryFindResource("PinMonoFont") as System.Windows.Media.FontFamily;

        foreach (var variant in variants)
        {
            var captured = variant;
            var btn = new System.Windows.Controls.Button
            {
                Content = captured.Value,
                ToolTip = captured.Style,
                FontSize = 11.5,
                Padding = new Thickness(8, 3, 8, 3),
                Margin = new Thickness(0, 0, 6, 0),
                Cursor = System.Windows.Input.Cursors.Hand,
            };
            if (chipStyle is not null) btn.Style = chipStyle;
            if (monoFont is not null) btn.FontFamily = monoFont;
            btn.Click += (_, _) =>
            {
                try
                {
                    System.Windows.Clipboard.SetText(captured.Value);
                }
                catch (Exception ex)
                {
                    ShowError(ex.Message);
                    return;
                }
                HudLayer.Show(L10n.TranslateNamingCopied, "\uE73E");
                _statusNoticeProvider = () => L10n.TranslateNamingCopied;
                UpdateDetectionAndStatusUi();
                ScheduleAutoCloseAfterCopy();
            };
            NamingChipsPanel.Children.Add(btn);
        }

        NamingBarBorder.Visibility = Visibility.Visible;
    }

    private void ShowError(string msg)
    {
        ErrorBanner.Text = msg;
        ErrorBannerBorder.Visibility = Visibility.Visible;
        PinMotion.FadeTo(ErrorBannerBorder, 1.0, PinMotion.Fast, PinMotion.Gentle(), from: 0.0);
        PinMotion.Shake(ErrorBannerBorder, 5.0);
    }

    private void ClearError()
    {
        ErrorBanner.Text = string.Empty;
        ErrorBannerBorder.Visibility = Visibility.Collapsed;
    }
}
