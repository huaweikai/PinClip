using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Controls;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MediaColor = System.Windows.Media.Color;
using MouseEventArgs = System.Windows.Input.MouseEventArgs;

namespace PinClip.Windows.Windows;

public partial class PinWindow : Window
{
    private const double HaloPadding = 24.0;
    private const double HaloPadTotal = HaloPadding * 2.0;
    private const double MaxZoom = 3.0;
    private const double EdgeSnapThreshold = 14.0;

    /// <summary>Global preference synced from Rust settings (settings.pin_focus_glow).</summary>
    public static bool FocusGlowEnabled { get; set; } = true;

    private static readonly SolidColorBrush CalmBorderBrush = CreateFrozenBrush(MediaColor.FromArgb(0x44, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush OcrSelectionBrush = CreateFrozenBrush(MediaColor.FromArgb(0xFF, 0x3B, 0x82, 0xF6));

    private static SolidColorBrush CreateFrozenBrush(MediaColor c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    private readonly PinClipClient _core;
    private string _pngPath;
    private bool _ownsTempFile;
    private double _baseImgWidth;
    private double _baseImgHeight;
    private readonly double _minZoom;
    private uint _imageWidth;
    private uint _imageHeight;
    private readonly DispatcherTimer _hoverLeaveTimer;
    private readonly DispatcherTimer _liveTextHoverTimer;
    private readonly DispatcherTimer _pinBadgeTimer;

    private double _zoom = 1.0;
    private bool _semiTransparent;
    private bool _autoDimmedForClickThrough;
    private bool _clickThrough;
    private HwndSource? _hwndSource;
    private bool _ocrActive;
    private bool _isHovered;
    private bool _isClosing;
    private List<OcrBlock>? _cachedOcr;
    private Task<List<OcrBlock>>? _ocrTask;
    private bool _isRescanningOcr;
    private readonly bool _initialOcrMode;

    public event Action<string, uint, uint, bool>? TranslateRequested;
    public event Action<string, uint, uint>? EditRequested;
    public event Action<PinWindow, bool>? ClickThroughChanged;

    public PinWindow(
        PinClipClient core,
        string pngPath,
        double fallbackDisplayWidth = 0,
        double fallbackDisplayHeight = 0,
        bool ownsTempFile = true,
        Rect? sourceScreenRect = null,
        bool initialOcrMode = false)
    {
        InitializeComponent();
        _core = core;
        _pngPath = pngPath;
        _ownsTempFile = ownsTempFile;
        _initialOcrMode = initialOcrMode;

        // 400ms grace period on mouse leave so moving across hover buttons never flickers (§4.3).
        _hoverLeaveTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(400) };
        _hoverLeaveTimer.Tick += (_, _) =>
        {
            _hoverLeaveTimer.Stop();
            if (!_isHovered && !_isClosing)
            {
                PinMotion.FadeOut(HoverToolbar, PinMotion.Fast, PinMotion.Exit(), () =>
                {
                    if (!_isHovered) HoverToolbar.Visibility = Visibility.Collapsed;
                });
            }
        };

        // Defer silent Live Text until the cursor actually dwells on the pin so plain reference pins
        // never wake up WinRT OCR or map/load the PP-OCR ONNX pack unnecessarily.
        _liveTextHoverTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        _liveTextHoverTimer.Tick += (_, _) =>
        {
            _liveTextHoverTimer.Stop();
            if (_isHovered && !_isClosing && !_clickThrough)
            {
                _ = StartSilentLiveTextAsync();
            }
        };

        _pinBadgeTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(650) };
        _pinBadgeTimer.Tick += (_, _) =>
        {
            _pinBadgeTimer.Stop();
            PinMotion.FadeOut(PinDropBadge, PinMotion.Fast, PinMotion.Exit(), () =>
            {
                PinDropBadge.Visibility = Visibility.Collapsed;
            });
        };

        if (File.Exists(pngPath))
        {
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.UriSource = new Uri(pngPath);
            bmp.EndInit();
            bmp.Freeze();
            PinImage.Source = bmp;
            _imageWidth = (uint)bmp.PixelWidth;
            _imageHeight = (uint)bmp.PixelHeight;
        }

        // Exact 1:1 logical display size (real pixel dims / monitor DPI);
        // only scale down proportionally if exceeding 88% of current monitor work area.
        var (workArea, dpiX, dpiY) = Win32Interop.GetMonitorInfoAtCursor(this);
        double logicalW = _imageWidth > 0 ? _imageWidth / dpiX : Math.Max(60, fallbackDisplayWidth);
        double logicalH = _imageHeight > 0 ? _imageHeight / dpiY : Math.Max(40, fallbackDisplayHeight);

        double maxInitialW = Math.Max(200, workArea.Width * 0.88);
        double maxInitialH = Math.Max(150, workArea.Height * 0.88);
        double fitScale = Math.Min(1.0, Math.Min(maxInitialW / Math.Max(logicalW, 1), maxInitialH / Math.Max(logicalH, 1)));

        _baseImgWidth = Math.Max(16, Math.Round(logicalW * fitScale));
        _baseImgHeight = Math.Max(16, Math.Round(logicalH * fitScale));

        // Prevent shrinking into an unusable speck while preserving exact aspect ratio
        double minZoomByW = Math.Min(1.0, 200.0 / Math.Max(_baseImgWidth, 1));
        double minZoomByH = Math.Min(1.0, 120.0 / Math.Max(_baseImgHeight, 1));
        _minZoom = Math.Min(1.0, Math.Max(0.35, Math.Max(minZoomByW, minZoomByH)));

        RefreshLocalizedText();
        ApplySize();

        // Spatial continuity (§2.2): spawn directly at the screenshot selection rect when available.
        if (sourceScreenRect is { IsEmpty: false } src)
        {
            double targetLeft = src.X - HaloPadding;
            double targetTop = src.Y - HaloPadding;
            double minLeft = workArea.Left - HaloPadding;
            double maxLeft = Math.Max(minLeft, workArea.Right - Width + HaloPadding);
            double minTop = workArea.Top - HaloPadding;
            double maxTop = Math.Max(minTop, workArea.Bottom - Height + HaloPadding);
            Left = Math.Round(Math.Clamp(targetLeft, minLeft, maxLeft));
            Top = Math.Round(Math.Clamp(targetTop, minTop, maxTop));
        }
        else
        {
            Left = Math.Round(workArea.Left + (workArea.Width - Width) / 2.0);
            Top = Math.Round(workArea.Top + (workArea.Height - Height) / 2.0);
        }

        Loaded += (_, _) =>
        {
            _hwndSource = PresentationSource.FromVisual(this) as HwndSource;
            _hwndSource?.AddHook(WndProc);
            ThemeService.ThemeChanged += RefreshFocusGlow;
            RefreshFocusGlow();
            PlayPinDropEntrance();
            if (_initialOcrMode)
            {
                _ = ToggleOcrAsync();
            }
        };

        Activated += (_, _) => RefreshFocusGlow();
        Deactivated += (_, _) => RefreshFocusGlow();
    }

    internal void TakeOwnershipOfImage() => _ownsTempFile = true;

    protected override void OnClosed(EventArgs e)
    {
        _isClosing = true;
        _hwndSource?.RemoveHook(WndProc);
        _hwndSource = null;
        if (_clickThrough)
        {
            _clickThrough = false;
            ClickThroughChanged?.Invoke(this, false);
        }
        ThemeService.ThemeChanged -= RefreshFocusGlow;
        _hoverLeaveTimer.Stop();
        _liveTextHoverTimer.Stop();
        _pinBadgeTimer.Stop();
        OcrScanBeam.Stop();
        HudToast.Teardown();
        PinMotion.Stop(RootGrid);
        OcrOverlayCanvas.Children.Clear();
        _cachedOcr = null;
        _ocrTask = null;
        PinContentGrid.Clip = null;
        PinImage.Source = null;
        if (_ownsTempFile)
        {
            Win32Interop.TryDeleteFile(_pngPath);
        }
        base.OnClosed(e);
    }

    public void RefreshLocalizedText()
    {
        OpacityBtn.ToolTip = L10n.PinToggleOpacity;
        ClickThroughBtn.ToolTip = L10n.PinClickThrough;
        UnlockClickThroughBtn.ToolTip = L10n.PinUnlockClickThrough;
        ClickThroughCloseBtn.ToolTip = L10n.PinClose;
        OcrBtn.ToolTip = $"{L10n.PinToggleOcr}\n{L10n.PinOcrRescanHelp}";
        OcrRescanMenuItem.Header = L10n.PinOcrRescan;
        OcrCopyTableTsvMenuItem.Header = L10n.PinCopyTableTsv;
        OcrCopyTableMdMenuItem.Header = L10n.PinCopyTableMd;
        TranslateBtn.ToolTip = L10n.PinTranslate;
        EditBtn.ToolTip = L10n.PinAnnotate;
        CopyBtn.ToolTip = L10n.PinCopyWin;
        SaveBtn.ToolTip = L10n.PinSaveWin;
        CloseBtn.ToolTip = L10n.PinClose;

        CtxRotateMenuItem.Header = L10n.PinRotate;
        CtxFlipHMenuItem.Header = L10n.PinFlipH;
        CtxEditMenuItem.Header = L10n.PinAnnotate;
        CtxOcrRescanMenuItem.Header = L10n.PinOcrRescan;
        CtxCopyTableTsvMenuItem.Header = L10n.PinCopyTableTsv;
        CtxCopyTableMdMenuItem.Header = L10n.PinCopyTableMd;
        CtxCopyMenuItem.Header = L10n.PinCopyWin;
        CtxSaveMenuItem.Header = L10n.PinSaveWin;
        CtxCloseMenuItem.Header = L10n.PinClose;
    }

    private void PinContentGrid_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width <= 0 || e.NewSize.Height <= 0) return;
        double r = DesignTokens.Radius.PinWindow;
        var clip = new RectangleGeometry(new Rect(0, 0, e.NewSize.Width, e.NewSize.Height), r, r);
        clip.Freeze();
        PinContentGrid.Clip = clip;
    }

    /// <summary>Updates the aurora focus/hover border and luminous halo per user preference.</summary>
    public void RefreshFocusGlow()
    {
        bool auroraActive = FocusGlowEnabled && (IsActive || _isHovered);
        if (auroraActive)
        {
            GlowRingBorder.BorderBrush = PinBrushes.Aurora();
            GlowRingBorder.BorderThickness = new Thickness(1.5);
            HaloEffect.Color = ThemeService.IsDark ? DesignTokens.Aurora.GlowDark : DesignTokens.Aurora.GlowLight;
            HaloEffect.BlurRadius = _isHovered ? 16 : 14;
            HaloEffect.Opacity = _isHovered ? 0.58 : 0.45;
        }
        else
        {
            GlowRingBorder.BorderBrush = CalmBorderBrush;
            GlowRingBorder.BorderThickness = new Thickness(1.0);
            HaloEffect.Color = Colors.Black;
            HaloEffect.BlurRadius = 11;
            HaloEffect.Opacity = 0.28;
        }
    }

    /// <summary>⭐1 Pin Drop: lifted landing settle (scale 1.04 -> 1 + bouncy) and corner pin pop.</summary>
    private void PlayPinDropEntrance()
    {
        if (PinMotion.IsOff) return;

        RootGrid.RenderTransformOrigin = new Point(0.5, 0.5);
        var (scale, translate) = PinMotion.EnsureTransforms(RootGrid);
        scale.ScaleX = 1.0;
        scale.ScaleY = 1.0;
        translate.X = 0.0;
        translate.Y = 0.0;

        if (PinMotion.AllowsTransform)
        {
            var curve = PinMotion.Bouncy();
            var sx = new DoubleAnimation(1.045, 1.0, PinMotion.Normal) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
            var sy = new DoubleAnimation(1.045, 1.0, PinMotion.Normal) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
            var dropY = new DoubleAnimation(-6.0, 0.0, PinMotion.Normal) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };

            scale.BeginAnimation(ScaleTransform.ScaleXProperty, sx);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, sy);
            translate.BeginAnimation(TranslateTransform.YProperty, dropY);
        }

        PinMotion.FadeTo(RootGrid, 1.0, PinMotion.Fast, PinMotion.Gentle(), from: 0.0);

        // Corner pin icon pops in briefly to reinforce the signature "pinned" feel.
        PinDropGlyph.Foreground = PinBrushes.Aurora();
        PinDropBadge.Visibility = Visibility.Visible;
        PinDropBadge.Opacity = 1.0;
        PinMotion.Pop(PinDropBadge, 1.22, PinMotion.Normal, PinMotion.Bouncy());
        _pinBadgeTimer.Stop();
        _pinBadgeTimer.Start();
    }

    /// <summary>Scale 0.92 + fast fade out, then close and release image/temp file immediately.</summary>
    private void CloseAnimated()
    {
        if (_isClosing) return;
        _isClosing = true;
        _hoverLeaveTimer.Stop();
        _liveTextHoverTimer.Stop();
        _pinBadgeTimer.Stop();
        OcrScanBeam.Stop();

        if (PinMotion.IsOff)
        {
            Close();
            return;
        }

        if (PinMotion.AllowsTransform)
        {
            RootGrid.RenderTransformOrigin = new Point(0.5, 0.5);
            var (scale, _) = PinMotion.EnsureTransforms(RootGrid);
            scale.ScaleX = 0.92;
            scale.ScaleY = 0.92;
            var curve = PinMotion.Exit();
            var sx = new DoubleAnimation(1.0, 0.92, PinMotion.Fast) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
            var sy = new DoubleAnimation(1.0, 0.92, PinMotion.Fast) { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, sx);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, sy);
        }

        PinMotion.FadeOut(RootGrid, PinMotion.Fast, PinMotion.Exit(), Close);
    }

    private void ApplySize()
    {
        double innerW = Math.Round(_baseImgWidth * _zoom);
        double innerH = Math.Round(_baseImgHeight * _zoom);
        Width = innerW + HaloPadTotal;
        Height = innerH + HaloPadTotal;

        // Compact hover toolbar for narrow pinned images so pills never clip
        bool compact = innerW < 210;
        bool ultraCompact = innerW < 130;
        TranslateBtn.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
        SaveBtn.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
        OpacityBtn.Visibility = ultraCompact ? Visibility.Collapsed : Visibility.Visible;
        HoverToolbar.Padding = compact ? new Thickness(3, 2, 3, 2) : new Thickness(4, 3, 4, 3);

        if (_ocrActive)
        {
            RenderOcrBlocks(animate: false);
        }
    }

    private void ShowToast(string message, string glyph = "")
    {
        HudToast.Show(message, glyph);
    }

    private void FrameBorder_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_ocrActive && e.OriginalSource is System.Windows.Controls.TextBox)
        {
            return;
        }
        if (e.ClickCount == 2)
        {
            CloseAnimated();
            return;
        }
        if (e.LeftButton == MouseButtonState.Pressed)
        {
            // Lift slightly while dragging (§4.3), then snap magnetically to edges & bounce down.
            if (PinMotion.AllowsTransform)
            {
                RootGrid.RenderTransformOrigin = new Point(0.5, 0.5);
                var (scale, _) = PinMotion.EnsureTransforms(RootGrid);
                scale.ScaleX = 1.012;
                scale.ScaleY = 1.012;
                HaloEffect.BlurRadius = 20;
                HaloEffect.Opacity = Math.Min(0.68, HaloEffect.Opacity + 0.12);
            }

            try
            {
                DragMove();
            }
            catch
            {
                // Ignore if mouse button released before modal drag started.
            }

            SnapToMonitorEdges();
            RefreshFocusGlow();

            if (PinMotion.AllowsTransform)
            {
                var (scale, _) = PinMotion.EnsureTransforms(RootGrid);
                scale.ScaleX = 1.0;
                scale.ScaleY = 1.0;
                var curve = PinMotion.Bouncy();
                scale.BeginAnimation(ScaleTransform.ScaleXProperty, new DoubleAnimation(1.012, 1.0, PinMotion.Fast) { EasingFunction = curve, FillBehavior = FillBehavior.Stop });
                scale.BeginAnimation(ScaleTransform.ScaleYProperty, new DoubleAnimation(1.012, 1.0, PinMotion.Fast) { EasingFunction = curve, FillBehavior = FillBehavior.Stop });
            }
        }
    }

    /// <summary>Soft magnetic snap when released within 14pt of the current monitor's work area edges.</summary>
    private void SnapToMonitorEdges()
    {
        var (workArea, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
        double imgLeft = Left + HaloPadding;
        double imgTop = Top + HaloPadding;
        double imgRight = Left + Width - HaloPadding;
        double imgBottom = Top + Height - HaloPadding;

        if (Math.Abs(imgLeft - workArea.Left) <= EdgeSnapThreshold)
        {
            Left = workArea.Left - HaloPadding;
        }
        else if (Math.Abs(imgRight - workArea.Right) <= EdgeSnapThreshold)
        {
            Left = workArea.Right - Width + HaloPadding;
        }

        if (Math.Abs(imgTop - workArea.Top) <= EdgeSnapThreshold)
        {
            Top = workArea.Top - HaloPadding;
        }
        else if (Math.Abs(imgBottom - workArea.Bottom) <= EdgeSnapThreshold)
        {
            Top = workArea.Bottom - Height + HaloPadding;
        }
    }

    private void Window_PreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        double step = e.Delta > 0 ? 0.08 : -0.08;
        double nextZoom = Math.Clamp(_zoom + step, _minZoom, MaxZoom);
        if (Math.Abs(nextZoom - _zoom) < 0.001) return;

        double oldW = Width;
        double oldH = Height;
        _zoom = nextZoom;
        ApplySize();
        Left = Math.Round(Left - (Width - oldW) / 2.0);
        Top = Math.Round(Top - (Height - oldH) / 2.0);
        ShowToast($"{(int)Math.Round(_zoom * 100)}%", "\uE8A3");
    }

    private void Window_MouseEnter(object sender, MouseEventArgs e)
    {
        if (_clickThrough) return;
        _isHovered = true;
        _hoverLeaveTimer.Stop();
        HoverToolbar.Visibility = Visibility.Visible;
        PinMotion.FadeIn(HoverToolbar, PinMotion.Fast, PinMotion.Gentle());
        RefreshFocusGlow();
        if (!_isClosing && _cachedOcr is null && _ocrTask is null && !_isRescanningOcr)
        {
            _liveTextHoverTimer.Stop();
            _liveTextHoverTimer.Start();
        }
    }

    private void Window_MouseLeave(object sender, MouseEventArgs e)
    {
        _isHovered = false;
        _liveTextHoverTimer.Stop();
        _hoverLeaveTimer.Stop();
        _hoverLeaveTimer.Start();
        RefreshFocusGlow();
    }

    private void OpacityBtn_Click(object sender, RoutedEventArgs e)
    {
        _autoDimmedForClickThrough = false;
        _semiTransparent = !_semiTransparent;
        Opacity = _semiTransparent ? 0.62 : 1.0;
        OpacityBtn.Foreground = _semiTransparent
            ? (System.Windows.Media.Brush)FindResource("PinAccentBrush")
            : System.Windows.Media.Brushes.White;
        ShowToast(_semiTransparent ? "62%" : "100%", "\uE793");
    }

    private async void OcrBtn_Click(object sender, RoutedEventArgs e)
    {
        await ToggleOcrAsync();
    }

    private async void OcrRescanMenuItem_Click(object sender, RoutedEventArgs e)
    {
        await RescanOcrAsync();
    }

    private async Task StartSilentLiveTextAsync()
    {
        try
        {
            await EnsureOcrAsync();
        }
        catch
        {
            // Silent background Live Text best-effort; explicit OCR button will retry and surface errors.
        }
    }

    private async Task ToggleOcrAsync()
    {
        if (_isClosing || _isRescanningOcr) return;
        string path = _pngPath;
        bool needsScan = _cachedOcr is null;
        if (needsScan) OcrScanBeam.Start();

        try
        {
            await EnsureOcrAsync();
            if (!IsCurrentOcrImage(path) || _isRescanningOcr || _cachedOcr is null) return;
            ShowOcrFeedback(_cachedOcr.Count);
        }
        catch
        {
            if (IsCurrentOcrImage(path) && !_isRescanningOcr) ShowToast(L10n.PinToastOcrFailed, "\uE783");
        }
        finally
        {
            if (needsScan && IsCurrentOcrImage(path) && !_isRescanningOcr) OcrScanBeam.Stop();
        }
    }

    private async Task RescanOcrAsync()
    {
        if (_isClosing || _clickThrough || _isRescanningOcr) return;
        string path = _pngPath;
        _isRescanningOcr = true;
        OcrScanBeam.Start();

        try
        {
            if (_ocrTask is { } pending)
            {
                try { await pending; }
                catch { /* A failed background scan can still be retried in detailed mode. */ }
            }
            if (!IsCurrentOcrImage(path)) return;

            var blocks = await _core.OcrImageFileAsync(path, detailed: true);
            if (!IsCurrentOcrImage(path)) return;
            if (blocks.Count > 0 || _cachedOcr is null) ShowOcrBlocks(blocks);
            ShowOcrFeedback(blocks.Count);
        }
        catch
        {
            if (IsCurrentOcrImage(path)) ShowToast(L10n.PinToastOcrFailed, "\uE783");
        }
        finally
        {
            if (IsCurrentOcrImage(path))
            {
                _isRescanningOcr = false;
                OcrScanBeam.Stop();
            }
        }
    }

    private async Task EnsureOcrAsync()
    {
        if (_isClosing || _isRescanningOcr || _cachedOcr is not null) return;
        string path = _pngPath;
        var task = _ocrTask ??= _core.OcrImageFileAsync(path);
        try
        {
            var blocks = await task;
            if (!IsCurrentOcrImage(path) || _cachedOcr is not null) return;
            ShowOcrBlocks(blocks);
        }
        finally
        {
            if (ReferenceEquals(_ocrTask, task)) _ocrTask = null;
        }
    }

    private bool IsCurrentOcrImage(string path) => !_isClosing && _pngPath == path;

    private void ShowOcrBlocks(List<OcrBlock> blocks)
    {
        _cachedOcr = blocks;
        _ocrActive = true;
        OcrOverlayCanvas.Visibility = Visibility.Visible;
        RenderOcrBlocks(animate: false);
    }

    private void ShowOcrFeedback(int count)
    {
        if (count == 0)
            ShowToast(L10n.PinOcrEmpty, "\uE783");
        else
            ShowToast(L10n.PinOcrReady, "\uE73E");
    }

    private void RenderOcrBlocks(bool animate)
    {
        OcrOverlayCanvas.Children.Clear();
        if (_cachedOcr is null) return;
        double cw = Math.Max(1, Width - HaloPadTotal);
        double ch = Math.Max(1, Height - HaloPadTotal);
        var seamlessStyle = TryFindResource("SeamlessTextBoxStyle") as Style;

        var paragraphs = LiveTextParagraphs.Group(LiveTextParagraphs.FromOcrBlocks(_cachedOcr));
        foreach (var paragraph in paragraphs)
        {
            var tb = PinLiveTextBox.Create(paragraph, cw, ch, seamlessStyle, OcrSelectionBrush);
            Canvas.SetLeft(tb, paragraph.X * cw);
            Canvas.SetTop(tb, paragraph.Y * ch);
            OcrOverlayCanvas.Children.Add(tb);
        }
    }

    private void CopyBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (PinImage.Source is BitmapSource bmp && Win32Interop.TrySetClipboardImage(bmp))
            {
                CheckMorph.Play(CopyBtn, CopyBtnIcon, PinVectorIcons.Copy);
                ShowToast(L10n.PinToastCopied, "\uE73E");
                return;
            }
            _core.CopyImageFileToClipboard(_pngPath);
            CheckMorph.Play(CopyBtn, CopyBtnIcon, PinVectorIcons.Copy);
            ShowToast(L10n.PinToastCopied, "\uE73E");
        }
        catch
        {
            ShowToast(L10n.PinToastCopyFailed, "\uE783");
        }
    }

    private void SaveBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            _ = _core.SaveImageFileToDesktop(_pngPath);
            ShowToast(L10n.PinToastSaved, "\uE74E");
        }
        catch
        {
            ShowToast(L10n.PinToastSaveFailed, "\uE783");
        }
    }

    private void TranslateBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            // Clone to an independent temp file so closing this PinWindow won't delete TranslateWindow's image
            var copyPath = Path.Combine(
                Path.GetTempPath(),
                $"pinclip_pin_tr_{Guid.NewGuid():N}.png");
            File.Copy(_pngPath, copyPath, overwrite: true);
            TranslateRequested?.Invoke(copyPath, _imageWidth, _imageHeight, true);
        }
        catch
        {
            ShowToast(L10n.PinToastTranslateFailed, "\uE783");
        }
    }

    private async void CopyTableTsvMenuItem_Click(object sender, RoutedEventArgs e) => await CopyAsTableAsync(markdown: false);
    private async void CopyTableMdMenuItem_Click(object sender, RoutedEventArgs e) => await CopyAsTableAsync(markdown: true);

    private async Task CopyAsTableAsync(bool markdown)
    {
        if (_isClosing) return;
        string path = _pngPath;
        string label = markdown ? "Markdown" : "TSV";
        try
        {
            OcrTableResult table;
            if (_cachedOcr is { Count: > 0 })
            {
                table = _core.OcrBlocksToTable(_cachedOcr);
            }
            else
            {
                OcrScanBeam.Start();
                try
                {
                    table = await _core.OcrTableFromImageFileAsync(path);
                }
                finally
                {
                    if (IsCurrentOcrImage(path)) OcrScanBeam.Stop();
                }
            }

            if (!IsCurrentOcrImage(path)) return;
            string output = markdown ? table.Markdown : table.Tsv;
            if (table.Rows == 0 || string.IsNullOrEmpty(output))
            {
                ShowToast(L10n.PinTableEmpty, "\uE783");
                return;
            }
            System.Windows.Clipboard.SetText(output);
            ShowToast($"{L10n.PinTableCopiedPrefix}{table.Rows}×{table.Cols} ({label})", "\uE73E");
        }
        catch
        {
            if (IsCurrentOcrImage(path)) ShowToast(L10n.PinToastOcrFailed, "\uE783");
        }
    }

    private void RotateMenuItem_Click(object sender, RoutedEventArgs e) => RotateClockwise90();
    private void FlipHMenuItem_Click(object sender, RoutedEventArgs e) => FlipHorizontal();

    private void RotateClockwise90() => ApplyImageTransform(rotate90CW: true);
    private void FlipHorizontal() => ApplyImageTransform(rotate90CW: false);

    private void ApplyImageTransform(bool rotate90CW)
    {
        if (PinImage.Source is not BitmapSource currentBmp) return;
        try
        {
            Transform transform = rotate90CW
                ? new RotateTransform(90)
                : new ScaleTransform(-1, 1);
            var transformed = new TransformedBitmap(currentBmp, transform);
            transformed.Freeze();

            var nextPath = Path.Combine(
                Path.GetTempPath(),
                $"pinclip_pin_xf_{Guid.NewGuid():N}.png");
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(transformed));
            using (var fs = File.Create(nextPath))
            {
                encoder.Save(fs);
            }

            string oldPath = _pngPath;
            bool oldOwned = _ownsTempFile;
            _pngPath = nextPath;
            _ownsTempFile = true;
            if (oldOwned)
            {
                Win32Interop.TryDeleteFile(oldPath);
            }

            PinImage.Source = transformed;
            _imageWidth = (uint)transformed.PixelWidth;
            _imageHeight = (uint)transformed.PixelHeight;
            if (rotate90CW)
            {
                (_baseImgWidth, _baseImgHeight) = (_baseImgHeight, _baseImgWidth);
                double centerX = Left + Width / 2.0;
                double centerY = Top + Height / 2.0;
                ApplySize();
                var (workArea, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
                double minLeft = workArea.Left - HaloPadding;
                double maxLeft = Math.Max(minLeft, workArea.Right - Width + HaloPadding);
                double minTop = workArea.Top - HaloPadding;
                double maxTop = Math.Max(minTop, workArea.Bottom - Height + HaloPadding);
                Left = Math.Round(Math.Clamp(centerX - Width / 2.0, minLeft, maxLeft));
                Top = Math.Round(Math.Clamp(centerY - Height / 2.0, minTop, maxTop));
            }

            // Invalidate cached OCR so subsequent selection/rescan matches transformed geometry
            bool wasRescanning = _isRescanningOcr;
            bool hadPendingOcr = _ocrTask is not null;
            _isRescanningOcr = false;
            _cachedOcr = null;
            _ocrTask = null;
            OcrScanBeam.Stop();
            OcrOverlayCanvas.Children.Clear();
            if (wasRescanning && !_clickThrough)
            {
                _ = RescanOcrAsync();
            }
            else if ((_ocrActive || hadPendingOcr) && !_clickThrough)
            {
                _ = StartSilentLiveTextAsync();
            }

            ShowToast(rotate90CW ? L10n.PinToastRotated : L10n.PinToastFlipped, "\uE73E");
        }
        catch
        {
            // Keep existing image intact on transform/IO error.
        }
    }

    private void EditBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            EditRequested?.Invoke(_pngPath, _imageWidth, _imageHeight);
        }
        catch
        {
            ShowToast(L10n.PinToastEditFailed, "\uE783");
        }
    }

    public void SetClickThrough(bool enabled)
    {
        if (_clickThrough == enabled) return;
        _clickThrough = enabled;
        if (enabled)
        {
            _liveTextHoverTimer.Stop();
            if (!_semiTransparent)
            {
                _semiTransparent = true;
                _autoDimmedForClickThrough = true;
                Opacity = 0.62;
            }
            HoverToolbar.Visibility = Visibility.Collapsed;
            ClickThroughPill.Visibility = Visibility.Visible;
        }
        else
        {
            ClickThroughPill.Visibility = Visibility.Collapsed;
            if (_autoDimmedForClickThrough)
            {
                _autoDimmedForClickThrough = false;
                _semiTransparent = false;
                Opacity = 1.0;
            }
        }
        ClickThroughBtn.Background = enabled
            ? new SolidColorBrush(MediaColor.FromArgb(0x55, 0x3B, 0x82, 0xF6))
            : System.Windows.Media.Brushes.Transparent;
        ClickThroughChanged?.Invoke(this, enabled);
        ShowToast(enabled ? L10n.PinClickThroughOnWin : L10n.PinClickThroughOff, "\uE8B0");
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        const int WmNcHitTest = 0x0084;
        if (msg == WmNcHitTest && _clickThrough && ClickThroughPill.Visibility == Visibility.Visible)
        {
            long lp = lParam.ToInt64();
            int screenX = (short)(lp & 0xFFFF);
            int screenY = (short)((lp >> 16) & 0xFFFF);
            try
            {
                var local = ClickThroughPill.PointFromScreen(new System.Windows.Point(screenX, screenY));
                if (local.X >= 0 && local.Y >= 0 && local.X <= ClickThroughPill.ActualWidth && local.Y <= ClickThroughPill.ActualHeight)
                {
                    return IntPtr.Zero;
                }
            }
            catch
            {
                // Fall through to transparent if visual is not yet connected.
            }
            handled = true;
            return new IntPtr(-1); // HTTRANSPARENT
        }
        return IntPtr.Zero;
    }

    private void ClickThroughBtn_Click(object sender, RoutedEventArgs e) => SetClickThrough(!_clickThrough);

    private void CloseBtn_Click(object sender, RoutedEventArgs e) => CloseAnimated();

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            CloseAnimated();
        }
        else if (e.Key == Key.O && Keyboard.Modifiers == ModifierKeys.Shift)
        {
            e.Handled = true;
            if (!e.IsRepeat) await RescanOcrAsync();
        }
        else if (e.Key == Key.O && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            await ToggleOcrAsync();
        }
        else if (e.Key == Key.E && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            EditBtn_Click(sender, e);
        }
        else if (e.Key == Key.R && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            RotateClockwise90();
        }
        else if (e.Key == Key.H && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            FlipHorizontal();
        }
        else if (e.Key == Key.X && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            SetClickThrough(!_clickThrough);
        }
        else if (e.Key == Key.C && Keyboard.Modifiers == ModifierKeys.Control)
        {
            bool hasTextSelection = Keyboard.FocusedElement is System.Windows.Controls.TextBox focusedTb
                && focusedTb.SelectionLength > 0;
            if (!hasTextSelection)
            {
                e.Handled = true;
                CopyBtn_Click(sender, e);
            }
        }
        else if (e.Key == Key.S && Keyboard.Modifiers == ModifierKeys.Control)
        {
            e.Handled = true;
            SaveBtn_Click(sender, e);
        }
    }
}
