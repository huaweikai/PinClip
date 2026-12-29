using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using PinClip.Windows.Controls;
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
    private BitmapSource? _sourceBitmap;
    private readonly byte[] _mosaicPixel = new byte[4];

    private string _activeTool = "rect";
    private MediaColor _activeColor = PaletteColors[0];
    private double _strokeSize = 4.5;

    private readonly AnnotationHistory _annotationHistory;
    private Action? _commitTextInput;
    private bool _isDrawing;
    private Point _startPoint;
    private UIElement? _activeElement;
    private Polyline? _activePolyline;
    private Canvas? _activeMosaicGroup;
    private List<OcrBlock>? _cachedOcr;
    private readonly WindowAnimator _animator;
    private readonly DispatcherTimer _copyCloseTimer;
    private bool _suppressSegmentEvents;

    public event Action<string, double, double, bool>? PinRequested;
    public event Action<string, uint, uint, bool>? TranslateRequested;

    public EditorWindow(PinClipClient core, string pngPath, uint width, uint height, bool ownsTempFile = true)
    {
        InitializeComponent();
        _annotationHistory = new AnnotationHistory(AnnotationCanvas.Children);
        Win32Interop.ConfigureCustomChrome(this, Win32Interop.DWMSBT_MAINWINDOW);
        // The source pin remains open and topmost. Keep the active editor above it.
        Activated += (_, _) => Topmost = true;
        Deactivated += (_, _) => Topmost = false;
        _core = core;
        _sourcePngPath = pngPath;
        _ownsSourceFile = ownsTempFile;
        _imageWidth = width;
        _imageHeight = height;
        _animator = new WindowAnimator(this);
        _copyCloseTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(220) };
        _copyCloseTimer.Tick += (_, _) =>
        {
            _copyCloseTimer.Stop();
            Close();
        };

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
        }

        InitSegments();
        BuildColorPalette();
        RefreshLocalizedText();

        double scaleGuess = width > 1600 || height > 1000 ? 2.0 : 1.0;
        Width = Math.Clamp(width / scaleGuess + 120, 1000, 1280);
        Height = Math.Clamp(height / scaleGuess + 180, 560, 880);
        StatusText.Text = $"{width} × {height} px";
    }

    private void InitSegments()
    {
        ToolSegment.SelectionChanged += key =>
        {
            if (_suppressSegmentEvents) return;
            _activeTool = key;
        };

        StrokeSegment.SetItems([
            new PinSegmentItem("2.5", "S"),
            new PinSegmentItem("4.5", "M"),
            new PinSegmentItem("8.0", "L"),
        ]);
        StrokeSegment.SelectedKey = "4.5";
        StrokeSegment.SelectionChanged += key =>
        {
            if (_suppressSegmentEvents) return;
            if (double.TryParse(key, System.Globalization.CultureInfo.InvariantCulture, out var val))
            {
                _strokeSize = val;
            }
        };
    }

    protected override void OnClosed(EventArgs e)
    {
        _copyCloseTimer.Stop();
        OcrScanBeam.Stop();
        HudLayer.Teardown();
        _sourceBitmap = null;
        BaseImage.Source = null;
        _commitTextInput = null;
        AnnotationCanvas.Children.Clear();
        _annotationHistory.Clear();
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
        _animator.AnimateIn(RootGrid);
        PinMotion.SlideIn(FloatingToolbar, 0, 8, PinMotion.Normal, PinMotion.Bouncy());
    }

    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    public void RefreshLocalizedText()
    {
        Title = L10n.EditorWindowTitle;
        TitleHeaderText.Text = Title;

        _suppressSegmentEvents = true;
        ToolSegment.SetItems([
            new PinSegmentItem("rect", L10n.EditorToolRectShort),
            new PinSegmentItem("arrow", L10n.EditorToolArrowShort),
            new PinSegmentItem("pen", L10n.EditorToolPenShort),
            new PinSegmentItem("mosaic", L10n.EditorToolMosaicShort),
            new PinSegmentItem("text", L10n.EditorToolTextShort),
            new PinSegmentItem("ellipse", L10n.EditorToolEllipseShort),
            new PinSegmentItem("line", L10n.EditorToolLineShort),
            new PinSegmentItem("highlighter", L10n.EditorToolHighlighterShort),
        ]);
        ToolSegment.SelectedKey = _activeTool;
        _suppressSegmentEvents = false;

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
            bool active = color == _activeColor;
            var swatch = new Border
            {
                Width = 18,
                Height = 18,
                CornerRadius = new CornerRadius(9),
                Margin = new Thickness(0, 0, 5, 0),
                Background = new SolidColorBrush(color),
                BorderThickness = new Thickness(active ? 2.5 : 1),
                BorderBrush = active
                    ? (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
                    : (System.Windows.Media.Brush)FindResource("PinBorderBrush"),
                Cursor = System.Windows.Input.Cursors.Hand,
                Tag = color
            };
            swatch.MouseLeftButtonDown += (_, _) =>
            {
                _activeColor = color;
                BuildColorPalette();
                foreach (UIElement child in ColorPalettePanel.Children)
                {
                    if (child is Border b && b.Tag is MediaColor c && c == color)
                    {
                        PinMotion.Pop(b, 1.22, PinMotion.Instant, PinMotion.Snappy());
                        break;
                    }
                }
            };
            ColorPalettePanel.Children.Add(swatch);
        }
    }

    private void StageBorder_SizeChanged(object sender, SizeChangedEventArgs e) => LayoutStage();

    private void LayoutStage()
    {
        if (_imageWidth == 0 || _imageHeight == 0 || !IsLoaded) return;
        double availW = Math.Max(120, StageBorder.ActualWidth - 24);
        double availH = Math.Max(100, StageBorder.ActualHeight - 72);
        double scale = Math.Min(availW / _imageWidth, availH / _imageHeight);
        scale = Math.Min(scale, 1.5);

        StageViewbox.Width = _imageWidth * scale;
        StageViewbox.Height = _imageHeight * scale;

        // Keep the image and all annotations in their initial coordinate space.
        // Resizing the window only changes the Viewbox's display scale.
        if (!double.IsNaN(ExportContainer.Width)) return;

        ExportContainer.Width = AnnotationCanvas.Width = OcrCanvas.Width = StageViewbox.Width;
        ExportContainer.Height = AnnotationCanvas.Height = OcrCanvas.Height = StageViewbox.Height;
    }

    private void AnnotationCanvas_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (OcrToggleBtn.IsChecked == true) return;

        _startPoint = e.GetPosition(AnnotationCanvas);
        if (e.ClickCount == 2 && HitTestTextBlock(_startPoint) is { } existingText)
        {
            double lx = Canvas.GetLeft(existingText);
            double ly = Canvas.GetTop(existingText);
            PlaceTextInput(new Point(double.IsNaN(lx) ? 0 : lx, double.IsNaN(ly) ? 0 : ly), existingText);
            return;
        }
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

            case "ellipse":
                var ellipse = new Ellipse
                {
                    Stroke = brush,
                    StrokeThickness = _strokeSize,
                    Fill = System.Windows.Media.Brushes.Transparent
                };
                Canvas.SetLeft(ellipse, _startPoint.X);
                Canvas.SetTop(ellipse, _startPoint.Y);
                AnnotationCanvas.Children.Add(ellipse);
                _activeElement = ellipse;
                break;

            case "line":
                var line = new Line
                {
                    Stroke = brush,
                    StrokeThickness = _strokeSize,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    X1 = _startPoint.X,
                    Y1 = _startPoint.Y,
                    X2 = _startPoint.X,
                    Y2 = _startPoint.Y
                };
                AnnotationCanvas.Children.Add(line);
                _activeElement = line;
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

            case "highlighter":
                var hi = new Polyline
                {
                    Stroke = brush,
                    Opacity = 0.38,
                    StrokeThickness = _strokeSize * 3.8,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    StrokeLineJoin = PenLineJoin.Round
                };
                hi.Points.Add(_startPoint);
                Panel.SetZIndex(hi, -1);
                AnnotationCanvas.Children.Add(hi);
                _activePolyline = hi;
                _activeElement = hi;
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
        bool shiftHeld = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;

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

            case "ellipse" when _activeElement is Ellipse ellipse:
                double dx = pt.X - _startPoint.X;
                double dy = pt.Y - _startPoint.Y;
                if (shiftHeld)
                {
                    double side = Math.Max(Math.Abs(dx), Math.Abs(dy));
                    dx = dx < 0 ? -side : side;
                    dy = dy < 0 ? -side : side;
                }
                double ex = Math.Min(_startPoint.X, _startPoint.X + dx);
                double ey = Math.Min(_startPoint.Y, _startPoint.Y + dy);
                Canvas.SetLeft(ellipse, ex);
                Canvas.SetTop(ellipse, ey);
                ellipse.Width = Math.Abs(dx);
                ellipse.Height = Math.Abs(dy);
                break;

            case "line" when _activeElement is Line line:
                var endPt = pt;
                if (shiftHeld)
                {
                    double ldx = pt.X - _startPoint.X;
                    double ldy = pt.Y - _startPoint.Y;
                    double len = Math.Sqrt(ldx * ldx + ldy * ldy);
                    if (len >= 1)
                    {
                        double snapped = Math.Round(Math.Atan2(ldy, ldx) / (Math.PI / 4.0)) * (Math.PI / 4.0);
                        endPt = new Point(_startPoint.X + Math.Cos(snapped) * len, _startPoint.Y + Math.Sin(snapped) * len);
                    }
                }
                line.X2 = endPt.X;
                line.Y2 = endPt.Y;
                break;

            case "arrow" when _activeElement is Path path:
                path.Data = BuildArrowGeometry(_startPoint, pt, _strokeSize * 3.4);
                break;

            case "pen" when _activePolyline is not null:
            case "highlighter" when _activePolyline is not null:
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
            _annotationHistory.RecordAddition(_activeElement);
        }
        _activeElement = null;
        _activePolyline = null;
        _activeMosaicGroup = null;
    }

    private TextBlock? HitTestTextBlock(Point pt)
    {
        for (int i = AnnotationCanvas.Children.Count - 1; i >= 0; i--)
        {
            if (AnnotationCanvas.Children[i] is not TextBlock tb || tb.Visibility != Visibility.Visible) continue;
            if (AnnotationTransform.GetBounds(tb) is { } b)
            {
                b.Inflate(4, 4);
                if (b.Contains(pt)) return tb;
            }
        }
        return null;
    }

    private void PlaceTextInput(Point pos, TextBlock? editingExisting = null)
    {
        _commitTextInput?.Invoke();
        if (editingExisting is not null)
        {
            editingExisting.Visibility = Visibility.Collapsed;
        }
        var fg = editingExisting?.Foreground as SolidColorBrush ?? new SolidColorBrush(_activeColor);
        var tb = new System.Windows.Controls.TextBox
        {
            MinWidth = 90,
            Text = editingExisting?.Text ?? string.Empty,
            FontSize = editingExisting?.FontSize ?? Math.Clamp(_strokeSize * 4.0, 14, 34),
            FontWeight = FontWeights.SemiBold,
            Foreground = fg,
            Background = new SolidColorBrush(MediaColor.FromArgb(0x66, 0x00, 0x00, 0x00)),
            BorderBrush = fg,
            BorderThickness = new Thickness(1),
            Padding = new Thickness(4, 2, 4, 2),
            AcceptsReturn = false
        };

        bool finished = false;
        void Finish(bool commit)
        {
            if (finished || _commitTextInput is null) return;
            finished = true;
            _commitTextInput = null;
            AnnotationCanvas.Children.Remove(tb);
            if (editingExisting is not null)
            {
                editingExisting.Visibility = Visibility.Visible;
                if (commit)
                {
                    _annotationHistory.EditText(editingExisting, tb.Text.Trim(), tb.Foreground);
                }
                return;
            }
            if (!commit) return;

            var text = tb.Text.Trim();
            if (string.IsNullOrEmpty(text)) return;

            var label = new TextBlock
            {
                Text = text,
                FontSize = tb.FontSize,
                FontWeight = FontWeights.SemiBold,
                Foreground = fg
            };
            Canvas.SetLeft(label, pos.X);
            Canvas.SetTop(label, pos.Y);
            AnnotationCanvas.Children.Add(label);
            _annotationHistory.RecordAddition(label);
        }

        tb.PreviewKeyDown += (_, ke) =>
        {
            if (ke.Key == Key.Enter)
            {
                ke.Handled = true;
                Finish(commit: true);
            }
            else if (ke.Key == Key.Escape)
            {
                ke.Handled = true;
                Finish(commit: false);
            }
        };
        tb.LostFocus += (_, _) => Finish(commit: true);

        Canvas.SetLeft(tb, pos.X);
        Canvas.SetTop(tb, pos.Y);
        _commitTextInput = () => Finish(commit: true);
        AnnotationCanvas.Children.Add(tb);
        tb.Focus();
        if (editingExisting is not null) tb.SelectAll();
    }

    private void StampMosaicAt(Point pt)
    {
        if (_activeMosaicGroup is null || _sourceBitmap is null) return;
        double block = Math.Clamp(_strokeSize * 2.8, 8, 22);
        double gx = Math.Floor(pt.X / block) * block;
        double gy = Math.Floor(pt.Y / block) * block;

        int px = (int)Math.Clamp((gx + block / 2) / Math.Max(1, AnnotationCanvas.Width) * _sourceBitmap.PixelWidth, 0, _sourceBitmap.PixelWidth - 1);
        int py = (int)Math.Clamp((gy + block / 2) / Math.Max(1, AnnotationCanvas.Height) * _sourceBitmap.PixelHeight, 0, _sourceBitmap.PixelHeight - 1);
        _sourceBitmap.CopyPixels(new Int32Rect(px, py, 1, 1), _mosaicPixel, 4, 0);

        var color = MediaColor.FromRgb(_mosaicPixel[2], _mosaicPixel[1], _mosaicPixel[0]);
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
        _commitTextInput?.Invoke();
        if (_annotationHistory.Undo() is null)
        {
            PinMotion.Shake(UndoBtn, 4.0);
        }
    }

    private void RedoBtn_Click(object sender, RoutedEventArgs e)
    {
        _commitTextInput?.Invoke();
        if (_annotationHistory.Redo() is null)
        {
            PinMotion.Shake(RedoBtn, 4.0);
        }
    }

    private void ResetBtn_Click(object sender, RoutedEventArgs e)
    {
        _commitTextInput = null;
        AnnotationCanvas.Children.Clear();
        _annotationHistory.Clear();
    }

    private async void OcrToggleBtn_Changed(object sender, RoutedEventArgs e)
    {
        if (OcrToggleBtn.IsChecked == true)
        {
            StatusText.Text = L10n.EditorOcrRunning;
            bool needsScan = _cachedOcr is null;
            if (needsScan) OcrScanBeam.Start();
            try
            {
                _cachedOcr ??= await _core.OcrImageFileAsync(_sourcePngPath);
                OcrCanvas.Visibility = Visibility.Visible;
                RenderOcrOverlay(animate: needsScan);
                StatusText.Text = $"{L10n.EditorOcrDonePrefix}{_cachedOcr.Count}{L10n.EditorOcrDoneSuffix}";
            }
            catch (Exception ex)
            {
                OcrToggleBtn.IsChecked = false;
                StatusText.Text = ex.Message;
            }
            finally
            {
                OcrScanBeam.Stop();
            }
        }
        else
        {
            OcrScanBeam.Stop();
            OcrCanvas.Visibility = Visibility.Collapsed;
            StatusText.Text = $"{_imageWidth} × {_imageHeight} px";
        }
    }

    private void RenderOcrOverlay(bool animate)
    {
        OcrCanvas.Children.Clear();
        if (_cachedOcr is null || OcrCanvas.Width <= 0 || OcrCanvas.Height <= 0) return;

        var seamlessStyle = TryFindResource("SeamlessTextBoxStyle") as Style;
        var selBrush = new SolidColorBrush(MediaColor.FromArgb(0xFF, 0x3B, 0x82, 0xF6));
        selBrush.Freeze();

        var paragraphs = LiveTextParagraphs.Group(LiveTextParagraphs.FromOcrBlocks(_cachedOcr));
        foreach (var paragraph in paragraphs)
        {
            var tb = PinLiveTextBox.Create(paragraph, OcrCanvas.Width, OcrCanvas.Height, seamlessStyle, selBrush);
            Canvas.SetLeft(tb, paragraph.X * OcrCanvas.Width);
            Canvas.SetTop(tb, paragraph.Y * OcrCanvas.Height);
            OcrCanvas.Children.Add(tb);
        }
    }

    private (string Path, bool IsNewlyCreated) ExportAnnotatedPngToTemp()
    {
        _commitTextInput?.Invoke();
        if (AnnotationCanvas.Children.Count == 0)
        {
            return (_sourcePngPath, false);
        }

        // Hide OCR overlay and scan beam during export
        var prevOcrVis = OcrCanvas.Visibility;
        var prevBeamVis = OcrScanBeam.Visibility;
        OcrCanvas.Visibility = Visibility.Collapsed;
        OcrScanBeam.Visibility = Visibility.Collapsed;

        int outW = Math.Max(1, (int)_imageWidth);
        int outH = Math.Max(1, (int)_imageHeight);
        double scaleX = outW / ExportContainer.Width;
        double scaleY = outH / ExportContainer.Height;

        var rtb = new RenderTargetBitmap(outW, outH, 96 * scaleX, 96 * scaleY, PixelFormats.Pbgra32);
        rtb.Render(ExportContainer);

        OcrCanvas.Visibility = prevOcrVis;
        OcrScanBeam.Visibility = prevBeamVis;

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

            if (PinMotion.IsOff)
            {
                Close();
            }
            else
            {
                CheckMorph.Play(CopyBtn, CopyBtnIcon, PinVectorIcons.Copy);
                HudLayer.Show(L10n.PinToastCopied, "\uE73E");
                _copyCloseTimer.Stop();
                _copyCloseTimer.Start();
            }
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
            HudLayer.Show(L10n.PinToastSaved, "\uE74E");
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
        else if (Keyboard.Modifiers == ModifierKeys.None)
        {
            var mappedTool = e.Key switch
            {
                Key.D1 => "rect",
                Key.D2 => "arrow",
                Key.D3 => "pen",
                Key.D4 => "mosaic",
                Key.D5 => "text",
                Key.D8 => "ellipse",
                Key.D9 => "line",
                Key.D0 => "highlighter",
                _ => null
            };
            if (mappedTool is not null)
            {
                e.Handled = true;
                _activeTool = mappedTool;
                _suppressSegmentEvents = true;
                ToolSegment.SelectedKey = mappedTool;
                _suppressSegmentEvents = false;
            }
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
