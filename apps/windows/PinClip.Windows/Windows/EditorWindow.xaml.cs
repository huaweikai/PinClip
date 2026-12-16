using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MediaColor = System.Windows.Media.Color;
using MouseEventArgs = System.Windows.Input.MouseEventArgs;
using Path = System.Windows.Shapes.Path;
using Point = System.Windows.Point;
using Rectangle = System.Windows.Shapes.Rectangle;

namespace PinClip.Windows.Windows;

public partial class EditorWindow : Window
{
    private static MediaColor[] PaletteColors => DesignTokens.AnnotationPalette;

    private readonly PinClipClient _core;
    private readonly string _sourcePngPath;
    private bool _ownsSourceFile;
    private readonly uint _imageWidth;
    private readonly uint _imageHeight;
    private readonly BitmapSource? _sourceBitmap;
    private readonly byte[]? _sourcePixels;
    private readonly int _sourceStride;

    private string _activeTool = "rect";
    private MediaColor _activeColor = PaletteColors[0];
    private double _strokeSize = 4.5;

    private readonly Stack<UIElement> _undoStack = new();
    private readonly Stack<UIElement> _redoStack = new();
    private bool _isDrawing;
    private Point _startPoint;
    private UIElement? _activeElement;
    private Polyline? _activePolyline;
    private Canvas? _activeMosaicGroup;
    private List<OcrBlock>? _cachedOcr;

    public event Action<string, double, double, bool>? PinRequested;
    public event Action<string, uint, uint, bool>? TranslateRequested;

    public EditorWindow(PinClipClient core, string pngPath, uint width, uint height, bool ownsTempFile = true)
    {
        InitializeComponent();
        Win32Interop.ConfigureCustomChrome(this, Win32Interop.DWMSBT_MAINWINDOW);
        _core = core;
        _sourcePngPath = pngPath;
        _ownsSourceFile = ownsTempFile;
        _imageWidth = width;
        _imageHeight = height;

        if (File.Exists(pngPath))
        {
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.UriSource = new Uri(pngPath);
            bmp.EndInit();
            bmp.Freeze();
            BaseImage.Source = bmp;

            var bgra = new FormatConvertedBitmap(bmp, PixelFormats.Bgra32, null, 0);
            bgra.Freeze();
            _sourceBitmap = bgra;
            _sourceStride = bgra.PixelWidth * 4;
            _sourcePixels = new byte[_sourceStride * bgra.PixelHeight];
            bgra.CopyPixels(_sourcePixels, _sourceStride, 0);
        }

        BuildColorPalette();
        RefreshLocalizedText();

        double scaleGuess = width > 1600 || height > 1000 ? 2.0 : 1.0;
        Width = Math.Clamp(width / scaleGuess + 96, 680, 1220);
        Height = Math.Clamp(height / scaleGuess + 170, 480, 860);
        StatusText.Text = $"{width} × {height} px";
    }

    protected override void OnClosed(EventArgs e)
    {
        BaseImage.Source = null;
        if (_ownsSourceFile)
        {
            Win32Interop.TryDeleteFile(_sourcePngPath);
        }
        base.OnClosed(e);
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_MAINWINDOW);
        LayoutStage();
    }

    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    public void RefreshLocalizedText()
    {
        Title = L10n.EditorWindowTitle;
        TitleHeaderText.Text = Title;
        ToolRectLabel.Text = L10n.EditorToolRectShort;
        ToolArrowLabel.Text = L10n.EditorToolArrowShort;
        ToolPenLabel.Text = L10n.EditorToolPenShort;
        ToolMosaicLabel.Text = L10n.EditorToolMosaicShort;
        ToolTextLabel.Text = L10n.EditorToolTextShort;
        UndoBtn.ToolTip = L10n.EditorUndoWin;
        RedoBtn.ToolTip = L10n.EditorRedoWin;
        ResetBtn.Content = L10n.CommonReset;
        OcrToggleBtn.ToolTip = L10n.EditorToolOcr;
        TranslateBtnLabel.Text = L10n.MenuScreenshotTranslate;
        PinBtnLabel.Text = L10n.EditorBtnPinWin;
        SaveBtnLabel.Text = L10n.EditorBtnSaveDesktop;
        CopyBtnLabel.Text = L10n.EditorBtnCopyDone;
    }

    private void BuildColorPalette()
    {
        ColorPalettePanel.Children.Clear();
        foreach (var color in PaletteColors)
        {
            var swatch = new Border
            {
                Width = 20,
                Height = 20,
                CornerRadius = new CornerRadius(10),
                Margin = new Thickness(0, 0, 5, 0),
                Background = new SolidColorBrush(color),
                BorderThickness = new Thickness(color == _activeColor ? 2.5 : 1),
                BorderBrush = color == _activeColor
                    ? (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
                    : (System.Windows.Media.Brush)FindResource("PinBorderBrush"),
                Cursor = System.Windows.Input.Cursors.Hand,
                Tag = color
            };
            swatch.MouseLeftButtonDown += (_, _) =>
            {
                _activeColor = color;
                BuildColorPalette();
            };
            ColorPalettePanel.Children.Add(swatch);
        }
    }

    private void StageBorder_SizeChanged(object sender, SizeChangedEventArgs e) => LayoutStage();

    private void LayoutStage()
    {
        if (_imageWidth == 0 || _imageHeight == 0) return;
        double availW = Math.Max(120, StageBorder.ActualWidth - 20);
        double availH = Math.Max(100, StageBorder.ActualHeight - 20);
        double scale = Math.Min(availW / _imageWidth, availH / _imageHeight);
        scale = Math.Min(scale, 1.5);

        double dispW = Math.Max(80, _imageWidth * scale);
        double dispH = Math.Max(60, _imageHeight * scale);
        ExportContainer.Width = dispW;
        ExportContainer.Height = dispH;
        AnnotationCanvas.Width = dispW;
        AnnotationCanvas.Height = dispH;
        OcrCanvas.Width = dispW;
        OcrCanvas.Height = dispH;

        if (OcrToggleBtn.IsChecked == true)
        {
            RenderOcrOverlay();
        }
    }

    private void Tool_Checked(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.RadioButton rb && rb.Tag is string tool)
        {
            _activeTool = tool;
        }
    }

    private void Size_Checked(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.RadioButton rb && rb.Tag is string s && double.TryParse(s, out var val))
        {
            _strokeSize = val;
        }
    }

    private void AnnotationCanvas_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (OcrToggleBtn.IsChecked == true) return;

        _startPoint = e.GetPosition(AnnotationCanvas);
        if (_activeTool == "text")
        {
            PlaceTextInput(_startPoint);
            return;
        }

        _isDrawing = true;
        AnnotationCanvas.CaptureMouse();
        var brush = new SolidColorBrush(_activeColor);

        switch (_activeTool)
        {
            case "rect":
                var rect = new Rectangle
                {
                    Stroke = brush,
                    StrokeThickness = _strokeSize,
                    Fill = System.Windows.Media.Brushes.Transparent,
                    RadiusX = 3,
                    RadiusY = 3
                };
                Canvas.SetLeft(rect, _startPoint.X);
                Canvas.SetTop(rect, _startPoint.Y);
                AnnotationCanvas.Children.Add(rect);
                _activeElement = rect;
                break;

            case "arrow":
                var path = new Path
                {
                    Stroke = brush,
                    Fill = brush,
                    StrokeThickness = _strokeSize,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round
                };
                AnnotationCanvas.Children.Add(path);
                _activeElement = path;
                break;

            case "pen":
                var poly = new Polyline
                {
                    Stroke = brush,
                    StrokeThickness = _strokeSize,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    StrokeLineJoin = PenLineJoin.Round
                };
                poly.Points.Add(_startPoint);
                AnnotationCanvas.Children.Add(poly);
                _activePolyline = poly;
                _activeElement = poly;
                break;

            case "mosaic":
                var group = new Canvas { IsHitTestVisible = false };
                AnnotationCanvas.Children.Add(group);
                _activeMosaicGroup = group;
                _activeElement = group;
                StampMosaicAt(_startPoint);
                break;
        }
    }

    private void AnnotationCanvas_MouseMove(object sender, MouseEventArgs e)
    {
        if (!_isDrawing || _activeElement is null) return;
        var pt = e.GetPosition(AnnotationCanvas);

        switch (_activeTool)
        {
            case "rect" when _activeElement is Rectangle rect:
                double x = Math.Min(_startPoint.X, pt.X);
                double y = Math.Min(_startPoint.Y, pt.Y);
                Canvas.SetLeft(rect, x);
                Canvas.SetTop(rect, y);
                rect.Width = Math.Abs(pt.X - _startPoint.X);
                rect.Height = Math.Abs(pt.Y - _startPoint.Y);
                break;

            case "arrow" when _activeElement is Path path:
                path.Data = BuildArrowGeometry(_startPoint, pt, _strokeSize * 3.4);
                break;

            case "pen" when _activePolyline is not null:
                _activePolyline.Points.Add(pt);
                break;

            case "mosaic" when _activeMosaicGroup is not null:
                StampMosaicAt(pt);
                break;
        }
    }

    private void AnnotationCanvas_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isDrawing) return;
        _isDrawing = false;
        AnnotationCanvas.ReleaseMouseCapture();

        if (_activeElement is not null)
        {
            _undoStack.Push(_activeElement);
            _redoStack.Clear();
        }
        _activeElement = null;
        _activePolyline = null;
        _activeMosaicGroup = null;
    }

    private void PlaceTextInput(Point pos)
    {
        var tb = new System.Windows.Controls.TextBox
        {
            MinWidth = 90,
            FontSize = Math.Clamp(_strokeSize * 4.0, 14, 34),
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(_activeColor),
            Background = new SolidColorBrush(MediaColor.FromArgb(0x66, 0x00, 0x00, 0x00)),
            BorderBrush = new SolidColorBrush(_activeColor),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(4, 2, 4, 2),
            AcceptsReturn = false
        };

        void Commit()
        {
            AnnotationCanvas.Children.Remove(tb);
            var text = tb.Text.Trim();
            if (string.IsNullOrEmpty(text)) return;

            var label = new TextBlock
            {
                Text = text,
                FontSize = tb.FontSize,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(_activeColor)
            };
            Canvas.SetLeft(label, pos.X);
            Canvas.SetTop(label, pos.Y);
            AnnotationCanvas.Children.Add(label);
            _undoStack.Push(label);
            _redoStack.Clear();
        }

        tb.KeyDown += (_, ke) =>
        {
            if (ke.Key == Key.Enter)
            {
                ke.Handled = true;
                Commit();
            }
            else if (ke.Key == Key.Escape)
            {
                ke.Handled = true;
                AnnotationCanvas.Children.Remove(tb);
            }
        };
        tb.LostFocus += (_, _) =>
        {
            if (AnnotationCanvas.Children.Contains(tb)) Commit();
        };

        Canvas.SetLeft(tb, pos.X);
        Canvas.SetTop(tb, pos.Y);
        AnnotationCanvas.Children.Add(tb);
        tb.Focus();
    }

    private void StampMosaicAt(Point pt)
    {
        if (_activeMosaicGroup is null || _sourcePixels is null || _sourceBitmap is null) return;
        double block = Math.Clamp(_strokeSize * 2.8, 8, 22);
        double gx = Math.Floor(pt.X / block) * block;
        double gy = Math.Floor(pt.Y / block) * block;

        int px = (int)Math.Clamp((gx + block / 2) / Math.Max(1, AnnotationCanvas.Width) * _sourceBitmap.PixelWidth, 0, _sourceBitmap.PixelWidth - 1);
        int py = (int)Math.Clamp((gy + block / 2) / Math.Max(1, AnnotationCanvas.Height) * _sourceBitmap.PixelHeight, 0, _sourceBitmap.PixelHeight - 1);
        int offset = py * _sourceStride + px * 4;
        if (offset + 3 >= _sourcePixels.Length) return;

        var color = MediaColor.FromRgb(_sourcePixels[offset + 2], _sourcePixels[offset + 1], _sourcePixels[offset]);
        var cell = new Rectangle
        {
            Width = block + 0.5,
            Height = block + 0.5,
            Fill = new SolidColorBrush(color)
        };
        Canvas.SetLeft(cell, gx);
        Canvas.SetTop(cell, gy);
        _activeMosaicGroup.Children.Add(cell);
    }

    private static Geometry BuildArrowGeometry(Point start, Point end, double headLen)
    {
        var group = new GeometryGroup();
        group.Children.Add(new LineGeometry(start, end));

        var dx = end.X - start.X;
        var dy = end.Y - start.Y;
        var len = Math.Sqrt(dx * dx + dy * dy);
        if (len < 4) return group;

        double angle = Math.Atan2(dy, dx);
        double wing = Math.PI / 7.0;
        var p1 = new Point(end.X - headLen * Math.Cos(angle - wing), end.Y - headLen * Math.Sin(angle - wing));
        var p2 = new Point(end.X - headLen * Math.Cos(angle + wing), end.Y - headLen * Math.Sin(angle + wing));

        var fig = new PathFigure { StartPoint = end, IsClosed = true, IsFilled = true };
        fig.Segments.Add(new LineSegment(p1, true));
        fig.Segments.Add(new LineSegment(p2, true));
        group.Children.Add(new PathGeometry([fig]));
        return group;
    }

    private void UndoBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_undoStack.Count == 0) return;
        var el = _undoStack.Pop();
        AnnotationCanvas.Children.Remove(el);
        _redoStack.Push(el);
    }

    private void RedoBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_redoStack.Count == 0) return;
        var el = _redoStack.Pop();
        AnnotationCanvas.Children.Add(el);
        _undoStack.Push(el);
    }

    private void ResetBtn_Click(object sender, RoutedEventArgs e)
    {
        AnnotationCanvas.Children.Clear();
        _undoStack.Clear();
        _redoStack.Clear();
    }

    private async void OcrToggleBtn_Changed(object sender, RoutedEventArgs e)
    {
        if (OcrToggleBtn.IsChecked == true)
        {
            StatusText.Text = L10n.EditorOcrRunning;
            try
            {
                _cachedOcr ??= await _core.OcrImageFileAsync(_sourcePngPath);
                OcrCanvas.Visibility = Visibility.Visible;
                RenderOcrOverlay();
                StatusText.Text = $"{L10n.EditorOcrDonePrefix}{_cachedOcr.Count}{L10n.EditorOcrDoneSuffix}";
            }
            catch (Exception ex)
            {
                OcrToggleBtn.IsChecked = false;
                StatusText.Text = ex.Message;
            }
        }
        else
        {
            OcrCanvas.Visibility = Visibility.Collapsed;
            StatusText.Text = $"{_imageWidth} × {_imageHeight} px";
        }
    }

    private void RenderOcrOverlay()
    {
        OcrCanvas.Children.Clear();
        if (_cachedOcr is null || OcrCanvas.Width <= 0 || OcrCanvas.Height <= 0) return;

        foreach (var blk in _cachedOcr)
        {
            var tb = new System.Windows.Controls.TextBox
            {
                Text = blk.Text,
                IsReadOnly = true,
                Background = new SolidColorBrush(MediaColor.FromArgb(0x28, 0x3B, 0x82, 0xF6)),
                Foreground = System.Windows.Media.Brushes.Transparent,
                SelectionBrush = new SolidColorBrush(MediaColor.FromArgb(0x70, 0x25, 0x63, 0xEB)),
                BorderBrush = new SolidColorBrush(MediaColor.FromArgb(0x66, 0x60, 0xA5, 0xFA)),
                BorderThickness = new Thickness(0.8),
                Padding = new Thickness(1, 0, 1, 0),
                FontSize = Math.Clamp(blk.Height * OcrCanvas.Height * 0.72, 9, 26),
                Width = Math.Max(16, blk.Width * OcrCanvas.Width),
                Height = Math.Max(12, blk.Height * OcrCanvas.Height),
                ToolTip = blk.Text
            };
            Canvas.SetLeft(tb, blk.X * OcrCanvas.Width);
            Canvas.SetTop(tb, blk.Y * OcrCanvas.Height);
            OcrCanvas.Children.Add(tb);
        }
    }

    private (string Path, bool IsNewlyCreated) ExportAnnotatedPngToTemp()
    {
        if (AnnotationCanvas.Children.Count == 0)
        {
            return (_sourcePngPath, false);
        }

        // Hide OCR overlay during export
        var prevOcrVis = OcrCanvas.Visibility;
        OcrCanvas.Visibility = Visibility.Collapsed;

        int outW = Math.Max(1, (int)_imageWidth);
        int outH = Math.Max(1, (int)_imageHeight);
        double scaleX = outW / Math.Max(1, ExportContainer.ActualWidth);
        double scaleY = outH / Math.Max(1, ExportContainer.ActualHeight);

        var rtb = new RenderTargetBitmap(outW, outH, 96 * scaleX, 96 * scaleY, PixelFormats.Pbgra32);
        rtb.Render(ExportContainer);

        OcrCanvas.Visibility = prevOcrVis;

        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(rtb));

        var outPath = System.IO.Path.Combine(
            System.IO.Path.GetTempPath(),
            $"pinclip_annotated_{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}.png");
        using var fs = File.Create(outPath);
        encoder.Save(fs);
        return (outPath, true);
    }

    private void CopyBtn_Click(object sender, RoutedEventArgs e)
    {
        string? tempExport = null;
        try
        {
            var (path, isNew) = ExportAnnotatedPngToTemp();
            if (isNew) tempExport = path;

            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.UriSource = new Uri(path);
            bmp.EndInit();
            bmp.Freeze();

            if (!Win32Interop.TrySetClipboardImage(bmp))
            {
                _core.CopyImageFileToClipboard(path);
            }
            Close();
        }
        catch (Exception ex)
        {
            StatusText.Text = ex.Message;
        }
        finally
        {
            Win32Interop.TryDeleteFile(tempExport);
        }
    }

    private void SaveBtn_Click(object sender, RoutedEventArgs e)
    {
        string? tempExport = null;
        try
        {
            var (path, isNew) = ExportAnnotatedPngToTemp();
            if (isNew) tempExport = path;
            var saved = _core.SaveImageFileToDesktop(path);
            StatusText.Text = $"{L10n.EditorSavedPrefix}{saved}";
        }
        catch (Exception ex)
        {
            StatusText.Text = ex.Message;
        }
        finally
        {
            Win32Interop.TryDeleteFile(tempExport);
        }
    }

    private void PinBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var (path, isNew) = ExportAnnotatedPngToTemp();
            bool handoffOwnsFile = isNew || _ownsSourceFile;
            if (!isNew) _ownsSourceFile = false; // PinWindow now owns _sourcePngPath
            double dispW = ExportContainer.ActualWidth > 40 ? ExportContainer.ActualWidth : _imageWidth;
            double dispH = ExportContainer.ActualHeight > 40 ? ExportContainer.ActualHeight : _imageHeight;
            Close();
            PinRequested?.Invoke(path, dispW, dispH, handoffOwnsFile);
        }
        catch (Exception ex)
        {
            StatusText.Text = ex.Message;
        }
    }

    private void TranslateBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var (path, isNew) = ExportAnnotatedPngToTemp();
            bool handoffOwnsFile = isNew || _ownsSourceFile;
            if (!isNew) _ownsSourceFile = false; // TranslateWindow now owns _sourcePngPath
            Close();
            TranslateRequested?.Invoke(path, _imageWidth, _imageHeight, handoffOwnsFile);
        }
        catch (Exception ex)
        {
            StatusText.Text = ex.Message;
        }
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (Keyboard.FocusedElement is System.Windows.Controls.TextBox) return;

        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
        else if (e.Key == Key.Enter)
        {
            e.Handled = true;
            CopyBtn_Click(sender, e);
        }
        else if (e.Key == Key.P && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            PinBtn_Click(sender, e);
        }
        else if (e.Key == Key.O && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            OcrToggleBtn.IsChecked = !(OcrToggleBtn.IsChecked == true);
        }
        else if (Keyboard.Modifiers == ModifierKeys.Control)
        {
            if (e.Key == Key.Z) { e.Handled = true; UndoBtn_Click(sender, e); }
            else if (e.Key == Key.Y) { e.Handled = true; RedoBtn_Click(sender, e); }
            else if (e.Key == Key.C) { e.Handled = true; CopyBtn_Click(sender, e); }
            else if (e.Key == Key.S) { e.Handled = true; SaveBtn_Click(sender, e); }
        }
        else if (Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift) && e.Key == Key.Z)
        {
            e.Handled = true;
            RedoBtn_Click(sender, e);
        }
    }
}
