using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MouseEventArgs = System.Windows.Input.MouseEventArgs;

namespace PinClip.Windows.Windows;

public partial class PinWindow : Window
{
    private readonly PinClipClient _core;
    private readonly string _pngPath;
    private readonly double _baseWidth;
    private readonly double _baseHeight;
    private readonly uint _imageWidth;
    private readonly uint _imageHeight;
    private double _zoom = 1.0;
    private bool _semiTransparent;
    private bool _ocrActive;
    private List<OcrBlock>? _cachedOcr;

    public event Action<string, uint, uint>? TranslateRequested;

    public PinWindow(PinClipClient core, string pngPath, double displayWidth, double displayHeight)
    {
        InitializeComponent();
        _core = core;
        _pngPath = pngPath;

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

        _baseWidth = Math.Clamp(displayWidth, 120, 900);
        _baseHeight = Math.Clamp(displayHeight, 80, 700);
        ApplySize();
    }

    private void ApplySize()
    {
        Width = Math.Max(96, _baseWidth * _zoom + 16);
        Height = Math.Max(72, _baseHeight * _zoom + 16);
        if (_ocrActive)
        {
            RenderOcrBlocks();
        }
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
        double step = e.Delta > 0 ? 0.1 : -0.1;
        double nextZoom = Math.Clamp(_zoom + step, 0.25, 3.0);
        if (Math.Abs(nextZoom - _zoom) < 0.001) return;

        double oldW = Width;
        double oldH = Height;
        _zoom = nextZoom;
        ApplySize();
        Left -= (Width - oldW) / 2;
        Top -= (Height - oldH) / 2;
    }

    private void Window_MouseEnter(object sender, MouseEventArgs e)
    {
        HoverToolbar.Visibility = Visibility.Visible;
    }

    private void Window_MouseLeave(object sender, MouseEventArgs e)
    {
        HoverToolbar.Visibility = Visibility.Collapsed;
    }

    private void OpacityBtn_Click(object sender, RoutedEventArgs e)
    {
        _semiTransparent = !_semiTransparent;
        Opacity = _semiTransparent ? 0.62 : 1.0;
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
            return;
        }

        try
        {
            _cachedOcr ??= await _core.OcrImageFileAsync(_pngPath);
            _ocrActive = true;
            OcrOverlayCanvas.Visibility = Visibility.Visible;
            RenderOcrBlocks();
        }
        catch
        {
            _ocrActive = false;
        }
    }

    private void RenderOcrBlocks()
    {
        OcrOverlayCanvas.Children.Clear();
        if (_cachedOcr is null) return;
        double cw = Math.Max(1, Width - 16);
        double ch = Math.Max(1, Height - 16);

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
            _core.CopyImageFileToClipboard(_pngPath);
        }
        catch
        {
            // Ignore transient clipboard lock.
        }
    }

    private void TranslateBtn_Click(object sender, RoutedEventArgs e)
    {
        TranslateRequested?.Invoke(_pngPath, _imageWidth, _imageHeight);
    }

    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
        else if (e.Key == Key.O)
        {
            e.Handled = true;
            await ToggleOcrAsync();
        }
        else if (e.Key == Key.C && Keyboard.Modifiers == ModifierKeys.Control && !_ocrActive)
        {
            e.Handled = true;
            CopyBtn_Click(sender, e);
        }
    }
}
