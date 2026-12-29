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

    private sealed record ProviderOption(string Id, string Label, bool Configured, bool IsLlm)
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
    private ulong? _activeStreamJobId;
    private bool _isStreaming;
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
    private string _activeScene = "standard";
    private bool _compareMode;
    private bool _canCompare;
    private bool _suppressSegmentEvents;
    private bool _suppressSceneEvents;
    private bool _suppressCompareEvents;
    private List<TranslatorPluginView> _enabledPlugins = [];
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
        _core.TranslateStreamUpdated += OnTranslateStreamUpdated;

        ImageViewSegment.SelectionChanged += key =>
        {
            if (_suppressSegmentEvents) return;
            _activeImageView = key;
            if (IsLoaded) UpdateImageViewVisibility();
        };

        SceneSegment.SelectionChanged += key =>
        {
            if (_suppressSceneEvents) return;
            _activeScene = key;
            UpdateSceneHintUi();
            if (IsLoaded && !_isImageMode && !string.IsNullOrWhiteSpace(SourceTextBox.Text))
            {
                _ = RunTextTranslationAsync();
            }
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
        CancelActiveStream();
        _speech.Dispose();
        CancelAutoCloseAfterCopy();
        _core.PluginsChanged -= RefreshProviders;
        _core.TranslateStreamUpdated -= OnTranslateStreamUpdated;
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
        CompareToggleLabel.Text = L10n.TranslateCompareToggle;
        SceneLlmHintText.Text = L10n.TranslateSceneLlmHint;
        _suppressSceneEvents = true;
        SceneSegment.SetItems([
            new PinSegmentItem("standard", L10n.TranslateSceneStandard),
            new PinSegmentItem("polish", L10n.TranslateScenePolish),
            new PinSegmentItem("tech_doc", L10n.TranslateSceneTechDoc),
            new PinSegmentItem("explain_code", L10n.TranslateSceneExplainCode),
        ]);
        SceneSegment.SelectedKey = _activeScene;
        _suppressSceneEvents = false;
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
        _enabledPlugins = plugins;
        _canCompare = plugins.Count(p => p.Configured) >= 2;
        if (!_canCompare && _compareMode)
        {
            _compareMode = false;
            _suppressCompareEvents = true;
            CompareToggleBtn.IsChecked = false;
            _suppressCompareEvents = false;
        }

        int selectIdx = 0;
        for (int i = 0; i < plugins.Count; i++)
        {
            var p = plugins[i];
            var badge = p.IsDefault ? " ★" : string.Empty;
            ProviderCombo.Items.Add(new ProviderOption(p.Id, $"{p.Name}{badge}", p.Configured, p.IsLlm));
            if (prevId is not null && p.Id == prevId) selectIdx = i;
            else if (prevId is null && p.IsDefault) selectIdx = i;
        }

        if (ProviderCombo.Items.Count > 0)
        {
            ProviderCombo.SelectedIndex = selectIdx;
        }
        _suppressSelectionEvents = false;
        UpdateCompareControlState();
        UpdateSceneHintUi();
    }

    private void UpdateCompareControlState()
    {
        if (CompareToggleBtn is null) return;
        CompareToggleBtn.Visibility = _isImageMode ? Visibility.Collapsed : Visibility.Visible;
        CompareToggleBtn.IsEnabled = _canCompare;
        CompareToggleBtn.ToolTip = _canCompare ? L10n.TranslateCompareTooltip : L10n.TranslateCompareNeedTwo;
        ProviderCombo.IsEnabled = _isImageMode || !_compareMode;
        SingleResultCard.Visibility = (!_isImageMode && _compareMode && _canCompare) ? Visibility.Collapsed : Visibility.Visible;
        CompareResultsScroll.Visibility = (!_isImageMode && _compareMode && _canCompare) ? Visibility.Visible : Visibility.Collapsed;
    }

    private void UpdateSceneHintUi()
    {
        if (SceneLlmHintText is null) return;
        bool show = false;
        if (_activeScene != "standard" && !_isImageMode)
        {
            if (_compareMode && _canCompare)
            {
                show = !_enabledPlugins.Where(p => p.Configured).Take(3).Any(p => p.IsLlm);
            }
            else if (ProviderCombo.SelectedItem is ProviderOption opt)
            {
                show = !opt.IsLlm;
            }
        }
        SceneLlmHintText.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
    }

    private void CompareToggleBtn_Changed(object sender, RoutedEventArgs e)
    {
        if (_suppressCompareEvents) return;
        _compareMode = CompareToggleBtn.IsChecked == true && _canCompare;
        UpdateCompareControlState();
        UpdateSceneHintUi();
        if (IsLoaded && !_isImageMode && !string.IsNullOrWhiteSpace(SourceTextBox.Text))
        {
            _ = RunTextTranslationAsync();
        }
    }

    private void CancelActiveStream()
    {
        _activeStreamJobId = null;
        _isStreaming = false;
        try { _core.CancelTranslateStream(); } catch { /* ignore */ }
    }

    private void ResetTranslationMeta()
    {
        CancelActiveStream();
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
        UpdateCompareControlState();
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
        UpdateCompareControlState();
        UpdateSceneHintUi();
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
            if (_isStreaming)
            {
                StatusLabel.Text = string.IsNullOrEmpty(ResultTextBox.Text)
                    ? L10n.TranslateLoadingText
                    : L10n.TranslateStreaming;
            }
            return;
        }

        string srcName = string.IsNullOrWhiteSpace(_detectedSourceLang)
            ? L10n.TranslateSourceAuto
            : LocalizedLangName(_detectedSourceLang);
        string tgtName = string.IsNullOrWhiteSpace(_resolvedTargetLang)
            ? SelectedTargetLang
            : LocalizedLangName(_resolvedTargetLang);

        if (!_isImageMode && _compareMode && CompareResultsPanel.Children.Count > 0)
        {
            StatusLabel.Text = $"{L10n.TranslateCompareToggle} ({CompareResultsPanel.Children.Count})  ·  {srcName} → {tgtName}";
            return;
        }

        if (string.IsNullOrWhiteSpace(_lastProviderId))
        {
            StatusLabel.Text = string.Empty;
            return;
        }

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
        CancelActiveStream();
        ClearError();
        _statusNoticeProvider = null;
        _isBusy = true;
        _currentHistoryId = null;
        _isCurrentStarred = false;
        UpdateStarButtonUi();
        ClearDictionaryUi();
        ClearNamingChips();
        CompareResultsPanel.Children.Clear();
        bool useCompare = _compareMode && _canCompare;
        UpdateCompareControlState();
        if (useCompare)
        {
            StatusLabel.Text = L10n.TranslateLoadingText;
            try
            {
                var multi = await _core.TranslateTextMultiAsync(new MultiTranslateRequest
                {
                    Text = text,
                    SourceLang = "auto",
                    TargetLang = SelectedTargetLang,
                    Scene = _activeScene,
                });
                if (jobId != _activeJobId) return;
                _isBusy = false;
                _lastProviderId = null;
                _fallbackFromProviderId = null;
                _detectedSourceLang = multi.DetectedSourceLang;
                _resolvedTargetLang = multi.ResolvedTargetLang;
                ResultTextBox.Text = multi.Results.FirstOrDefault(r => !string.IsNullOrEmpty(r.TranslatedText))?.TranslatedText ?? string.Empty;
                RenderCompareCards(multi.Results);
                UpdateDetectionAndStatusUi();
            }
            catch (Exception ex)
            {
                if (jobId != _activeJobId) return;
                _isBusy = false;
                StatusLabel.Text = string.Empty;
                ShowError(ex.Message);
            }
            return;
        }

        ResultTextBox.Text = string.Empty;
        ResultTextBox.Visibility = Visibility.Collapsed;
        ResultSkeletonPanel.Visibility = Visibility.Visible;
        StatusLabel.Text = L10n.TranslateLoadingText;

        try
        {
            ulong streamId = _core.StartTranslateStream(new TranslateRequest
            {
                Text = text,
                SourceLang = "auto",
                TargetLang = SelectedTargetLang,
                ProviderId = SelectedProviderId,
                Scene = _activeScene,
            });
            _activeStreamJobId = streamId;
            _isStreaming = true;
        }
        catch (Exception ex)
        {
            _isBusy = false;
            _isStreaming = false;
            ResultSkeletonPanel.Visibility = Visibility.Collapsed;
            ResultTextBox.Visibility = Visibility.Visible;
            StatusLabel.Text = string.Empty;
            ShowError(ex.Message);
        }
    }

    private void OnTranslateStreamUpdated()
    {
        if (_activeStreamJobId is not { } streamId) return;
        TranslateStreamSnapshot? snap;
        try
        {
            snap = _core.GetTranslateStreamState(streamId);
        }
        catch (Exception ex)
        {
            _activeStreamJobId = null;
            _isBusy = false;
            _isStreaming = false;
            ResultSkeletonPanel.Visibility = Visibility.Collapsed;
            ResultTextBox.Visibility = Visibility.Visible;
            StatusLabel.Text = string.Empty;
            ShowError(ex.Message);
            return;
        }
        if (snap is null || snap.JobId != streamId) return;

        if (snap.Status == "streaming")
        {
            if (!string.IsNullOrEmpty(snap.Text))
            {
                ResultSkeletonPanel.Visibility = Visibility.Collapsed;
                ResultTextBox.Visibility = Visibility.Visible;
                ResultTextBox.Text = snap.Text;
            }
            if (!string.IsNullOrWhiteSpace(snap.ProviderId)) _lastProviderId = snap.ProviderId;
            if (!string.IsNullOrWhiteSpace(snap.DetectedSourceLang)) _detectedSourceLang = snap.DetectedSourceLang;
            if (!string.IsNullOrWhiteSpace(snap.ResolvedTargetLang)) _resolvedTargetLang = snap.ResolvedTargetLang;
            UpdateDetectionAndStatusUi();
            return;
        }

        if (snap.Status == "done")
        {
            long capturedJobId = _activeJobId;
            _activeStreamJobId = null;
            _isBusy = false;
            _isStreaming = false;
            bool wasHidden = ResultTextBox.Visibility != Visibility.Visible;
            ResultSkeletonPanel.Visibility = Visibility.Collapsed;
            ResultTextBox.Visibility = Visibility.Visible;
            ResultTextBox.Text = snap.Text;
            if (wasHidden)
            {
                PinMotion.SlideIn(ResultTextBox, 0, 4, PinMotion.Normal, PinMotion.Gentle());
            }
            _lastProviderId = snap.ProviderId;
            _fallbackFromProviderId = snap.FallbackFrom;
            _detectedSourceLang = snap.DetectedSourceLang;
            _resolvedTargetLang = snap.ResolvedTargetLang;
            _currentHistoryId = snap.HistoryId;
            _isCurrentStarred = snap.HistoryStarred;
            UpdateStarButtonUi();
            RenderDictionaryUi(snap.Dictionary);
            UpdateDetectionAndStatusUi();

            var finalText = snap.Text;
            _ = Task.Run(async () =>
            {
                try
                {
                    var variants = await _core.DevIdentifierCasesAsync(finalText);
                    await Dispatcher.InvokeAsync(() =>
                    {
                        if (capturedJobId == _activeJobId)
                        {
                            RenderNamingChips(variants);
                        }
                    });
                }
                catch { /* Naming suggestions are best-effort. */ }
            });
            return;
        }

        if (snap.Status == "error")
        {
            _activeStreamJobId = null;
            _isBusy = false;
            _isStreaming = false;
            ResultSkeletonPanel.Visibility = Visibility.Collapsed;
            ResultTextBox.Visibility = Visibility.Visible;
            StatusLabel.Text = string.Empty;
            ShowError(snap.Error ?? "Translation failed");
            return;
        }

        _activeStreamJobId = null;
        _isBusy = false;
        _isStreaming = false;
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
        UpdateSceneHintUi();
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

    private void RenderCompareCards(List<MultiTranslateItem> items)
    {
        CompareResultsPanel.Children.Clear();
        var secondaryStyle = TryFindResource("SecondaryButtonStyle") as Style;
        var seamlessStyle = TryFindResource("SeamlessTextBoxStyle") as Style;
        var monoFont = TryFindResource("PinMonoFont") as System.Windows.Media.FontFamily;
        var iconFont = TryFindResource("PinIconFont") as System.Windows.Media.FontFamily;

        foreach (var item in items)
        {
            var card = new Border
            {
                CornerRadius = new CornerRadius(10),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(12, 9, 12, 10),
                Margin = new Thickness(0, 0, 0, 8),
            };
            card.SetResourceReference(Border.BackgroundProperty, "PinCardBrush");
            card.SetResourceReference(Border.BorderBrushProperty, "PinBorderBrush");

            var stack = new StackPanel();
            var header = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };

            var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var nameBlock = new TextBlock
            {
                Text = item.ProviderName,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            };
            nameBlock.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");
            left.Children.Add(nameBlock);

            var msBadge = new Border
            {
                CornerRadius = new CornerRadius(4),
                Padding = new Thickness(5, 1, 5, 1),
                Margin = new Thickness(7, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = $"{item.DurationMs}ms",
                    FontSize = 10.5,
                    FontFamily = monoFont ?? FontFamily,
                }
            };
            msBadge.SetResourceReference(Border.BackgroundProperty, "PinKeycapBrush");
            ((TextBlock)msBadge.Child).SetResourceReference(TextBlock.ForegroundProperty, "PinTextSecondaryBrush");
            left.Children.Add(msBadge);

            if (!string.IsNullOrEmpty(item.TranslatedText))
            {
                var capturedText = item.TranslatedText!;
                var capturedLang = item.ResolvedTargetLang;
                var btns = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
                DockPanel.SetDock(btns, Dock.Right);

                var speakBtn = new System.Windows.Controls.Button
                {
                    Padding = new Thickness(6, 2, 6, 2),
                    Margin = new Thickness(0, 0, 5, 0),
                    ToolTip = L10n.TranslateSpeakResult,
                    Content = new TextBlock { Text = PinClipIcons.Speak, FontFamily = iconFont ?? FontFamily, FontSize = 11 }
                };
                if (secondaryStyle is not null) speakBtn.Style = secondaryStyle;
                speakBtn.Click += (_, _) => _speech.ToggleSpeak(capturedText, capturedLang, SpeechService.Target.Result);
                btns.Children.Add(speakBtn);

                var pinBtn = new System.Windows.Controls.Button
                {
                    Padding = new Thickness(6, 2, 6, 2),
                    Margin = new Thickness(0, 0, 5, 0),
                    ToolTip = L10n.TranslatePinTooltip,
                    Content = new TextBlock { Text = PinClipIcons.Pin, FontFamily = iconFont ?? FontFamily, FontSize = 11 }
                };
                if (secondaryStyle is not null) pinBtn.Style = secondaryStyle;
                pinBtn.Click += (_, _) =>
                {
                    bool isCode = capturedText.Contains('\n') && (capturedText.Contains('{') || capturedText.Contains("func "));
                    PinTextRequested?.Invoke(capturedText, isCode);
                    HudLayer.Show(L10n.TranslatePinnedToast, "\uE718");
                };
                btns.Children.Add(pinBtn);

                var replaceBtn = new System.Windows.Controls.Button
                {
                    Content = L10n.TranslateReplaceOriginal,
                    ToolTip = L10n.TranslateReplaceTooltipWin,
                    FontSize = 11,
                    Padding = new Thickness(7, 2, 7, 2),
                    Margin = new Thickness(0, 0, 5, 0),
                };
                if (secondaryStyle is not null) replaceBtn.Style = secondaryStyle;
                replaceBtn.Click += (_, _) =>
                {
                    _speech.Stop();
                    CancelAutoCloseAfterCopy();
                    Close();
                    _ = Task.Run(() => { try { _core.CopyClipboardText(capturedText, autoPaste: true); } catch { } });
                };
                btns.Children.Add(replaceBtn);

                var copyBtn = new System.Windows.Controls.Button
                {
                    Content = L10n.CommonCopy,
                    FontSize = 11,
                    Padding = new Thickness(7, 2, 7, 2),
                };
                if (secondaryStyle is not null) copyBtn.Style = secondaryStyle;
                copyBtn.Click += (_, _) =>
                {
                    try
                    {
                        System.Windows.Clipboard.SetText(capturedText);
                        HudLayer.Show(L10n.TranslateCopiedSingle, "\uE73E");
                        ScheduleAutoCloseAfterCopy();
                    }
                    catch { }
                };
                btns.Children.Add(copyBtn);

                header.Children.Add(btns);
            }

            header.Children.Add(left);
            stack.Children.Add(header);

            if (!string.IsNullOrEmpty(item.Error))
            {
                var errBlock = new TextBlock
                {
                    Text = item.Error,
                    FontSize = 12,
                    TextWrapping = TextWrapping.Wrap,
                };
                errBlock.SetResourceReference(TextBlock.ForegroundProperty, "PinDangerBrush");
                stack.Children.Add(errBlock);
            }
            else if (!string.IsNullOrEmpty(item.TranslatedText))
            {
                var body = new System.Windows.Controls.TextBox
                {
                    Text = item.TranslatedText,
                    IsReadOnly = true,
                    TextWrapping = TextWrapping.Wrap,
                    FontSize = 13.5,
                };
                if (seamlessStyle is not null) body.Style = seamlessStyle;
                stack.Children.Add(body);
            }

            card.Child = stack;
            CompareResultsPanel.Children.Add(card);
        }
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
        CancelActiveStream();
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
