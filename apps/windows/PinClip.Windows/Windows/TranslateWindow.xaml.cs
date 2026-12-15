using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;

namespace PinClip.Windows.Windows;

public partial class TranslateWindow : Window
{
    private sealed record LangOption(string Code, string ZhLabel, string EnLabel)
    {
        public override string ToString() => I18n.T(ZhLabel, EnLabel);
    }

    private sealed record ProviderOption(string Id, string Label)
    {
        public override string ToString() => Label;
    }

    private static readonly LangOption[] TargetLanguages =
    [
        new("auto", "自动 (中⇄英)", "Auto (ZH ⇄ EN)"),
        new("zh-CN", "简体中文", "Simplified Chinese"),
        new("en", "English", "English"),
        new("ja", "日本語", "Japanese"),
        new("ko", "한국어", "Korean"),
        new("fr", "Français", "French"),
        new("de", "Deutsch", "German"),
        new("es", "Español", "Spanish")
    ];

    private readonly PinClipClient _core;
    private bool _isImageMode;
    private bool _suppressSelectionEvents;
    private long _activeJobId;
    private string? _currentImagePath;
    private uint _currentImageWidth;
    private uint _currentImageHeight;
    private List<TranslatedBlock> _currentBlocks = [];

    public TranslateWindow(PinClipClient core)
    {
        InitializeComponent();
        Tag = Win32Interop.DWMSBT_MAINWINDOW;
        _core = core;
        _core.PluginsChanged += RefreshProviders;

        PopulateTargetLanguages();
        RefreshProviders();
        RefreshLocalizedText();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_MAINWINDOW);
    }

    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    public void RefreshLocalizedText()
    {
        Title = I18n.T("PinClip 翻译", "PinClip Translate");
        TitleHeaderText.Text = Title;
        SourceHeading.Text = I18n.T("原文 · Ctrl+Enter 翻译", "Source · Ctrl+Enter to translate");
        ResultHeading.Text = I18n.T("译文", "Translation");
        ClearSourceBtn.Content = I18n.T("清空", "Clear");
        CopyResultLabel.Text = I18n.T("复制译文", "Copy");
        RetranslateBtnLabel.Text = I18n.T("翻译", "Translate");
        ViewOverlayBtn.Content = I18n.T("原位覆盖", "Overlay");
        ViewOriginalBtn.Content = I18n.T("原图选字", "Live-Text");
        ViewBilingualBtn.Content = I18n.T("双语对照", "Bilingual");
        CopyAllImageTextBtn.Content = I18n.T("复制全部译文", "Copy All");
        ImageLoadingText.Text = I18n.T("正在本地 OCR 识别并翻译...", "Running local OCR & translating...");

        var selectedIdx = TargetLangCombo.SelectedIndex;
        PopulateTargetLanguages();
        TargetLangCombo.SelectedIndex = Math.Max(0, selectedIdx);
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

    public void ShowEmpty()
    {
        SwitchToTextMode();
        SourceTextBox.Text = string.Empty;
        ResultTextBox.Text = string.Empty;
        ClearError();
        StatusLabel.Text = string.Empty;
        ShowAndActivate();
        SourceTextBox.Focus();
    }

    public void ShowWithText(string text)
    {
        SwitchToTextMode();
        SourceTextBox.Text = text;
        ResultTextBox.Text = string.Empty;
        ClearError();
        ShowAndActivate();
        _ = RunTextTranslationAsync();
    }

    public void ShowWithImageFile(string pngPath, uint width, uint height)
    {
        _isImageMode = true;
        TextModePanel.Visibility = Visibility.Collapsed;
        ImageModePanel.Visibility = Visibility.Visible;
        ClearError();

        _currentImagePath = pngPath;
        _currentImageWidth = width;
        _currentImageHeight = height;
        _currentBlocks = [];
        OverlayCanvas.Children.Clear();
        BilingualListPanel.Children.Clear();

        LoadPreviewImage(pngPath);
        ViewOverlayBtn.IsChecked = true;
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
        Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
    }

    private string? SelectedProviderId => (ProviderCombo.SelectedItem as ProviderOption)?.Id;
    private string SelectedTargetLang => (TargetLangCombo.SelectedItem as LangOption)?.Code ?? "auto";

    private async Task RunTextTranslationAsync()
    {
        var text = SourceTextBox.Text.Trim();
        if (string.IsNullOrEmpty(text)) return;

        long jobId = ++_activeJobId;
        ClearError();
        StatusLabel.Text = I18n.T("正在翻译...", "Translating...");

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
            ResultTextBox.Text = resp.TranslatedText;
            var src = string.IsNullOrEmpty(resp.DetectedSourceLang) ? "auto" : resp.DetectedSourceLang;
            StatusLabel.Text = $"{resp.ProviderId}  ·  {src} → {resp.ResolvedTargetLang}";
        }
        catch (Exception ex)
        {
            if (jobId != _activeJobId) return;
            StatusLabel.Text = string.Empty;
            ShowError(ex.Message);
        }
    }

    private async Task RunImageTranslationAsync(string pngPath)
    {
        long jobId = ++_activeJobId;
        ClearError();
        ImageLoadingOverlay.Visibility = Visibility.Visible;
        StatusLabel.Text = I18n.T("OCR 识别中...", "Running OCR...");

        try
        {
            var result = await _core.TranslateImageFileAsync(pngPath, SelectedProviderId, SelectedTargetLang);
            if (jobId != _activeJobId) return;

            _currentBlocks = result.Blocks;
            _currentImageWidth = result.ImageWidth;
            _currentImageHeight = result.ImageHeight;
            ImageLoadingOverlay.Visibility = Visibility.Collapsed;
            StatusLabel.Text = $"{result.ProviderId}  ·  {result.Blocks.Count} {I18n.T("段文字", "blocks")}  ·  → {result.ResolvedTargetLang}";

            RenderOverlayBlocks();
            RenderBilingualList();
        }
        catch (Exception ex)
        {
            if (jobId != _activeJobId) return;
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
        ImageLoadingOverlay.Visibility = Visibility.Visible;
        StatusLabel.Text = I18n.T("正在重新翻译...", "Retranslating...");

        try
        {
            var res = await _core.RetranslateBlocksAsync(_currentBlocks, SelectedProviderId, SelectedTargetLang);
            if (jobId != _activeJobId) return;

            _currentBlocks = res.Blocks;
            ImageLoadingOverlay.Visibility = Visibility.Collapsed;
            StatusLabel.Text = $"{res.ProviderId}  ·  {res.Blocks.Count} {I18n.T("段文字", "blocks")}  ·  → {res.ResolvedTargetLang}";
            RenderOverlayBlocks();
            RenderBilingualList();
        }
        catch (Exception ex)
        {
            if (jobId != _activeJobId) return;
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
        RenderOverlayBlocks();
    }

    private void RenderOverlayBlocks()
    {
        OverlayCanvas.Children.Clear();
        if (_currentBlocks.Count == 0 || OverlayCanvas.Width <= 0 || OverlayCanvas.Height <= 0) return;

        bool isOriginalLiveText = ViewOriginalBtn.IsChecked == true;
        double cw = OverlayCanvas.Width;
        double ch = OverlayCanvas.Height;

        foreach (var blk in _currentBlocks)
        {
            double bx = blk.X * cw;
            double by = blk.Y * ch;
            double bw = Math.Max(18, blk.Width * cw);
            double bh = Math.Max(14, blk.Height * ch);

            if (isOriginalLiveText)
            {
                // Live-Text transparent selectable overlay
                var tb = new System.Windows.Controls.TextBox
                {
                    Text = blk.Original,
                    IsReadOnly = true,
                    Background = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0x28, 0x3B, 0x82, 0xF6)),
                    Foreground = System.Windows.Media.Brushes.Transparent,
                    SelectionBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0x70, 0x25, 0x63, 0xEB)),
                    BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0x55, 0x60, 0xA5, 0xFA)),
                    BorderThickness = new Thickness(0.8),
                    Padding = new Thickness(1, 0, 1, 0),
                    FontSize = Math.Clamp(bh * 0.72, 9, 28),
                    Width = bw,
                    Height = bh,
                    ToolTip = blk.Original
                };
                Canvas.SetLeft(tb, bx);
                Canvas.SetTop(tb, by);
                OverlayCanvas.Children.Add(tb);
            }
            else
            {
                // In-place translated overlay box with sampled background & high-contrast foreground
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
        bool bilingual = ViewBilingualBtn.IsChecked == true;
        BilingualScroll.Visibility = bilingual ? Visibility.Visible : Visibility.Collapsed;
        ImageStageBorder.Visibility = bilingual ? Visibility.Collapsed : Visibility.Visible;
        if (!bilingual)
        {
            RenderOverlayBlocks();
        }
    }

    private void ImgViewMode_Checked(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) UpdateImageViewVisibility();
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
        if (e.Key == Key.Enter && Keyboard.Modifiers == ModifierKeys.Control)
        {
            e.Handled = true;
            _ = RunTextTranslationAsync();
        }
    }

    private void ClearSourceBtn_Click(object sender, RoutedEventArgs e)
    {
        SourceTextBox.Text = string.Empty;
        ResultTextBox.Text = string.Empty;
        SourceTextBox.Focus();
    }

    private void CopyResultBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrEmpty(ResultTextBox.Text))
        {
            System.Windows.Clipboard.SetText(ResultTextBox.Text);
            StatusLabel.Text = I18n.T("已复制译文", "Copied translation");
        }
    }

    private void CopyAllImageTextBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentBlocks.Count == 0) return;
        var all = string.Join(Environment.NewLine, _currentBlocks.Select(b => b.Translated));
        System.Windows.Clipboard.SetText(all);
        StatusLabel.Text = I18n.T("已复制全部译文", "Copied all translations");
    }

    private void PinTopBtn_Changed(object sender, RoutedEventArgs e)
    {
        Topmost = PinTopBtn.IsChecked == true;
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
    }

    private void ShowError(string msg)
    {
        ErrorBanner.Text = msg;
        ErrorBannerBorder.Visibility = Visibility.Visible;
    }

    private void ClearError()
    {
        ErrorBanner.Text = string.Empty;
        ErrorBannerBorder.Visibility = Visibility.Collapsed;
    }
}
