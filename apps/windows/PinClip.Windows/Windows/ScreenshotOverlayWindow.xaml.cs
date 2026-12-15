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
using Point = System.Windows.Point;

namespace PinClip.Windows.Windows;

public partial class ScreenshotOverlayWindow : Window
{
    private readonly PinClipClient _core;
    private readonly CapturedMonitorInfo _monitor;
    private readonly string _mode;
    private bool _isDragging;
    private Point _startPt;
    private Rect _selectionRect;

    public event Action<string, uint, uint, string>? RegionCaptured;

    public ScreenshotOverlayWindow(PinClipClient core, CapturedMonitorInfo monitor, string mode)
    {
        InitializeComponent();
        _core = core;
        _monitor = monitor;
        _mode = mode;

        HintText.Text = mode == "translate"
            ? I18n.T("截图翻译：拖动框选文字区域 · 右键 / Esc 取消", "Screenshot Translate: Drag to select text · Right-click / Esc to cancel")
            : I18n.T("截图标注：拖动框选区域 · 右键 / Esc 取消", "Screenshot: Drag to select region · Right-click / Esc to cancel");

        if (File.Exists(monitor.PngPath))
        {
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.UriSource = new Uri(monitor.PngPath);
            bmp.EndInit();
            bmp.Freeze();
            BackdropImage.Source = bmp;
        }

        Loaded += (_, _) =>
        {
            Win32Interop.SetPhysicalBoundsTopmost(
                this,
                _monitor.X,
                _monitor.Y,
                (int)_monitor.Width,
                (int)_monitor.Height);
            UpdateScrim(Rect.Empty);
            Activate();
        };

        Closed += (_, _) => CleanupTempScreen();
    }

    public void ShowOnMonitor()
    {
        Show();
        Win32Interop.SetPhysicalBoundsTopmost(
            this,
            _monitor.X,
            _monitor.Y,
            (int)_monitor.Width,
            (int)_monitor.Height);
        Activate();
    }

    private void UpdateScrim(Rect hole)
    {
        var full = new RectangleGeometry(new Rect(0, 0, Math.Max(1, ActualWidth), Math.Max(1, ActualHeight)));
        if (hole.IsEmpty || hole.Width < 1 || hole.Height < 1)
        {
            ScrimPath.Data = full;
            SelectionBorder.Visibility = Visibility.Collapsed;
            SizeBadge.Visibility = Visibility.Collapsed;
            return;
        }

        ScrimPath.Data = new CombinedGeometry(GeometryCombineMode.Exclude, full, new RectangleGeometry(hole));

        SelectionBorder.Visibility = Visibility.Visible;
        Canvas.SetLeft(SelectionBorder, hole.X);
        Canvas.SetTop(SelectionBorder, hole.Y);
        SelectionBorder.Width = hole.Width;
        SelectionBorder.Height = hole.Height;

        int pxW = (int)Math.Round(hole.Width / Math.Max(1, ActualWidth) * _monitor.ImageWidth);
        int pxH = (int)Math.Round(hole.Height / Math.Max(1, ActualHeight) * _monitor.ImageHeight);
        SizeBadgeText.Text = $"{pxW} × {pxH} px";
        SizeBadge.Visibility = Visibility.Visible;
        Canvas.SetLeft(SizeBadge, hole.X);
        Canvas.SetTop(SizeBadge, hole.Y >= 30 ? hole.Y - 28 : hole.Y + 6);
    }

    private void RootGrid_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        _isDragging = true;
        _startPt = e.GetPosition(RootGrid);
        _selectionRect = new Rect(_startPt, new System.Windows.Size(0, 0));
        RootGrid.CaptureMouse();
        HintPill.Visibility = Visibility.Collapsed;
        UpdateScrim(_selectionRect);
    }

    private void RootGrid_MouseMove(object sender, MouseEventArgs e)
    {
        if (!_isDragging) return;
        var current = e.GetPosition(RootGrid);
        double x = Math.Min(_startPt.X, current.X);
        double y = Math.Min(_startPt.Y, current.Y);
        double w = Math.Abs(current.X - _startPt.X);
        double h = Math.Abs(current.Y - _startPt.Y);
        _selectionRect = new Rect(x, y, w, h);
        UpdateScrim(_selectionRect);
    }

    private void RootGrid_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isDragging) return;
        _isDragging = false;
        RootGrid.ReleaseMouseCapture();

        if (_selectionRect.Width < 8 || _selectionRect.Height < 8)
        {
            Close();
            return;
        }

        double normX = Math.Clamp(_selectionRect.X / Math.Max(1, ActualWidth), 0, 1);
        double normY = Math.Clamp(_selectionRect.Y / Math.Max(1, ActualHeight), 0, 1);
        double normW = Math.Clamp(_selectionRect.Width / Math.Max(1, ActualWidth), 0, 1 - normX);
        double normH = Math.Clamp(_selectionRect.Height / Math.Max(1, ActualHeight), 0, 1 - normY);

        try
        {
            var cropped = _core.CropImageFile(_monitor.PngPath, normX, normY, normW, normH);
            Close();
            RegionCaptured?.Invoke(cropped.PngPath, cropped.Width, cropped.Height, _mode);
        }
        catch
        {
            Close();
        }
    }

    private void RootGrid_MouseRightButtonDown(object sender, MouseButtonEventArgs e)
    {
        Close();
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
    }

    private void CleanupTempScreen()
    {
        try
        {
            if (File.Exists(_monitor.PngPath))
            {
                File.Delete(_monitor.PngPath);
            }
        }
        catch
        {
            // Ignore temp cleanup failure.
        }
    }
}
