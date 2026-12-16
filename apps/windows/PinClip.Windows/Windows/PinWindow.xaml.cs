using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MouseEventArgs = System.Windows.Input.MouseEventArgs;

namespace PinClip.Windows.Windows;

public partial class PinWindow : Window
{
    private const double HaloPadding = 24.0;
    private const double HaloPadTotal = HaloPadding * 2.0;
    private const double MaxZoom = 3.0;

    private readonly PinClipClient _core;
    private readonly string _pngPath;
    private readonly bool _ownsTempFile;
    private readonly double _baseImgWidth;
    private readonly double _baseImgHeight;
    private readonly double _minZoom;
    private readonly uint _imageWidth;
    private readonly uint _imageHeight;
    private readonly DispatcherTimer _toastTimer;

    private double _zoom = 1.0;
    private bool _semiTransparent;
    private bool _ocrActive;
    private List<OcrBlock>? _cachedOcr;

    public event Action<string, uint, uint, bool>? TranslateRequested;

    public PinWindow(
        PinClipClient core,
        string pngPath,
        double fallbackDisplayWidth = 0,
        double fallbackDisplayHeight = 0,
        bool ownsTempFile = true)
    {
        InitializeComponent();
        _core = core;
        _pngPath = pngPath;
        _ownsTempFile = ownsTempFile;

        _toastTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1400) };
        _toastTimer.Tick += (_, _) =>
        {
            _toastTimer.Stop();
            ToastBadge.Visibility = Visibility.Collapsed;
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

        // Center cleanly on the monitor under the cursor
        Left = Math.Round(workArea.Left + (workArea.Width - Width) / 2.0);
        Top = Math.Round(workArea.Top + (workArea.Height - Height) / 2.0);
    }

    protected override void OnClosed(EventArgs e)
    {
        _toastTimer.Stop();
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
        OcrBtn.ToolTip = L10n.PinToggleOcr;
        TranslateBtn.ToolTip = L10n.PinTranslate;
        CopyBtn.ToolTip = L10n.PinCopyWin;
        SaveBtn.ToolTip = L10n.PinSaveWin;
        CloseBtn.ToolTip = L10n.PinClose;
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
            RenderOcrBlocks();
        }
    }

    private void ShowToast(string message)
    {
        ToastText.Text = message;
        ToastBadge.Visibility = Visibility.Visible;
        _toastTimer.Stop();
        _toastTimer.Start();
    }

    private void FrameBorder_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_ocrActive && e.OriginalSource is System.Windows.Controls.TextBox)
        {
            return;
        }
        if (e.ClickCount == 2)
        {
            Close();
            return;
        }
        if (e.LeftButton == MouseButtonState.Pressed)
        {
            DragMove();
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
        ShowToast($"{(int)Math.Round(_zoom * 100)}%");
    }

    private void Window_MouseEnter(object sender, MouseEventArgs e)
    {
        HoverToolbar.Visibility = Visibility.Visible;
        HaloEffect.Opacity = 0.58;
        HaloEffect.BlurRadius = 16;
    }

    private void Window_MouseLeave(object sender, MouseEventArgs e)
    {
        HoverToolbar.Visibility = Visibility.Collapsed;
        HaloEffect.Opacity = 0.42;
        HaloEffect.BlurRadius = 13;
    }

    private void OpacityBtn_Click(object sender, RoutedEventArgs e)
    {
        _semiTransparent = !_semiTransparent;
        Opacity = _semiTransparent ? 0.62 : 1.0;
        OpacityBtn.Foreground = _semiTransparent
            ? (System.Windows.Media.Brush)FindResource("PinAccentBrush")
            : System.Windows.Media.Brushes.White;
    }

    private async void OcrBtn_Click(object sender, RoutedEventArgs e)
    {
        await ToggleOcrAsync();
    }

    private async Task ToggleOcrAsync()
    {
        if (_ocrActive)
        {
            _ocrActive = false;
            OcrOverlayCanvas.Visibility = Visibility.Collapsed;
            OcrBtn.Foreground = System.Windows.Media.Brushes.White;
            return;
        }

        try
        {
            _cachedOcr ??= await _core.OcrImageFileAsync(_pngPath);
            _ocrActive = true;
            OcrOverlayCanvas.Visibility = Visibility.Visible;
            OcrBtn.Foreground = (System.Windows.Media.Brush)FindResource("PinAccentBrush");
            RenderOcrBlocks();
        }
        catch
        {
            _ocrActive = false;
            OcrBtn.Foreground = System.Windows.Media.Brushes.White;
            ShowToast(L10n.PinToastOcrFailed);
        }
    }

    private void RenderOcrBlocks()
    {
        OcrOverlayCanvas.Children.Clear();
        if (_cachedOcr is null) return;
        double cw = Math.Max(1, Width - HaloPadTotal);
        double ch = Math.Max(1, Height - HaloPadTotal);

        foreach (var blk in _cachedOcr)
        {
            double bx = blk.X * cw;
            double by = blk.Y * ch;
            double bw = Math.Max(16, blk.Width * cw);
            double bh = Math.Max(12, blk.Height * ch);

            var tb = new System.Windows.Controls.TextBox
            {
                Text = blk.Text,
                IsReadOnly = true,
                Background = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0x28, 0x3B, 0x82, 0xF6)),
                Foreground = System.Windows.Media.Brushes.Transparent,
                SelectionBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0x70, 0x25, 0x63, 0xEB)),
                BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(0x66, 0x60, 0xA5, 0xFA)),
                BorderThickness = new Thickness(0.8),
                Padding = new Thickness(1, 0, 1, 0),
                FontSize = Math.Clamp(bh * 0.72, 9, 26),
                Width = bw,
                Height = bh,
                ToolTip = blk.Text
            };
            Canvas.SetLeft(tb, bx);
            Canvas.SetTop(tb, by);
            OcrOverlayCanvas.Children.Add(tb);
        }
    }

    private void CopyBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (PinImage.Source is BitmapSource bmp && Win32Interop.TrySetClipboardImage(bmp))
            {
                ShowToast(L10n.PinToastCopied);
                return;
            }
            _core.CopyImageFileToClipboard(_pngPath);
            ShowToast(L10n.PinToastCopied);
        }
        catch
        {
            ShowToast(L10n.PinToastCopyFailed);
        }
    }

    private void SaveBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            _ = _core.SaveImageFileToDesktop(_pngPath);
            ShowToast(L10n.PinToastSaved);
        }
        catch
        {
            ShowToast(L10n.PinToastSaveFailed);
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
            ShowToast(L10n.PinToastTranslateFailed);
        }
    }

    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
        else if (e.Key == Key.O && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            await ToggleOcrAsync();
        }
        else if (e.Key == Key.C && Keyboard.Modifiers == ModifierKeys.Control && !_ocrActive)
        {
            e.Handled = true;
            CopyBtn_Click(sender, e);
        }
        else if (e.Key == Key.S && Keyboard.Modifiers == ModifierKeys.Control)
        {
            e.Handled = true;
            SaveBtn_Click(sender, e);
        }
    }
}
