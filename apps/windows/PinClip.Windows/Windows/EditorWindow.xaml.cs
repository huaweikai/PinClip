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
using ResizeHandle = PinClip.Windows.Controls.AnnotationResizeHandle;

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
    private System.Windows.Controls.TextBox? _inlineTextBox;
    private UIElement? _selectedAnnotation;
    private AnnotationTransform.Snapshot? _annotationDrag;
    private Rect? _dragTarget;
    private ResizeHandle _dragHandle;
    private bool _isDrawing;
    private Point _startPoint;
    private UIElement? _activeElement;
    private Polyline? _activePolyline;
    private Canvas? _activeMosaicGroup;
    private List<OcrBlock>? _cachedOcr;
    private bool _privacyBusy;
    private bool _solidPrivacyMasks;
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
        var (workArea, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
        MinWidth = Math.Min(MinWidth, workArea.Width);
        MinHeight = Math.Min(MinHeight, workArea.Height);
        Width = Math.Min(workArea.Width, Math.Clamp(width / scaleGuess + 120, 1000, 1280));
        Height = Math.Min(workArea.Height, Math.Clamp(height / scaleGuess + 180, 560, 880));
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
        _inlineTextBox = null;
        _annotationDrag = null;
        _selectedAnnotation = null;
        AnnotationCanvas.Children.Clear();
        SelectionCanvas.Children.Clear();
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
        PrivacyBtn.ToolTip = L10n.CaptureActionPrivacy;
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
        double availW = StageBorder.ActualWidth - DesignTokens.Space.S6;
        double availH = StageBorder.ActualHeight - DesignTokens.Space.S6;
        if (availW <= 0 || availH <= 0) return;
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
        if (OcrToggleBtn.IsChecked == true || _inlineTextBox?.IsMouseOver == true) return;
        _commitTextInput?.Invoke();
        AnnotationCanvas.Focus();

        _startPoint = e.GetPosition(AnnotationCanvas);
        var existingText = HitTestTextBlock(_startPoint);
        if (e.ClickCount == 2 && existingText is not null)
        {
            double lx = Canvas.GetLeft(existingText);
            double ly = Canvas.GetTop(existingText);
            _selectedAnnotation = existingText;
            PlaceTextInput(new Point(double.IsNaN(lx) ? 0 : lx, double.IsNaN(ly) ? 0 : ly), existingText);
            return;
        }

        if (_selectedAnnotation is { } selected && AnnotationTransform.GetBounds(selected) is { } selectedBounds)
        {
            var handle = AnnotationTransform.HitTestHandle(selectedBounds, _startPoint, DesignTokens.Space.S2 * CanvasUnitsPerDip);
            if (handle != ResizeHandle.None && BeginAnnotationDrag(selected, handle)) return;
            if (existingText is null && selectedBounds.Contains(_startPoint) && BeginAnnotationDrag(selected, ResizeHandle.None)) return;
        }

        var existing = existingText ?? HitTestAnnotation(_startPoint);
        if (existing is not null && BeginAnnotationDrag(existing, ResizeHandle.None)) return;

        _selectedAnnotation = null;
        UpdateSelectionAdorner();
        if (_activeTool == "text")
        {
            PlaceTextInput(_startPoint);
            return;
        }

        if (!AnnotationCanvas.CaptureMouse()) return;
        _isDrawing = true;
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
                var group = new Canvas { Tag = "mosaic", IsHitTestVisible = false };
                AnnotationCanvas.Children.Add(group);
                _activeMosaicGroup = group;
                _activeElement = group;
                StampMosaicAt(_startPoint);
                break;
        }
    }

    private void AnnotationCanvas_MouseMove(object sender, MouseEventArgs e)
    {
        var pointer = e.GetPosition(AnnotationCanvas);
        if (_annotationDrag is not null)
        {
            UpdateAnnotationDrag(pointer);
            return;
        }
        if (!_isDrawing || _activeElement is null) return;
        var bounds = ImageBounds;
        var pt = new Point(Math.Clamp(pointer.X, bounds.Left, bounds.Right), Math.Clamp(pointer.Y, bounds.Top, bounds.Bottom));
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
                var ellipseBounds = AnnotationTransform.MakeConstrainedRect(_startPoint, pt, shiftHeld, bounds);
                Canvas.SetLeft(ellipse, ellipseBounds.X);
                Canvas.SetTop(ellipse, ellipseBounds.Y);
                ellipse.Width = ellipseBounds.Width;
                ellipse.Height = ellipseBounds.Height;
                break;

            case "line" when _activeElement is Line line:
                var endPt = shiftHeld ? AnnotationTransform.SnapLineAngle(_startPoint, pointer, bounds) : pt;
                line.X2 = endPt.X;
                line.Y2 = endPt.Y;
                break;

            case "arrow" when _activeElement is Path path:
                path.Data = AnnotationTransform.BuildArrowGeometry(_startPoint, pt, _strokeSize * 3.4);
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
        if (_annotationDrag is not null)
        {
            FinishAnnotationDrag(commit: true);
            return;
        }
        FinishDrawing(commit: true);
    }

    private void FinishDrawing(bool commit)
    {
        if (!_isDrawing) return;
        _isDrawing = false;
        AnnotationCanvas.ReleaseMouseCapture();

        if (_activeElement is { } element)
        {
            bool hasInk = element switch
            {
                Rectangle rect => rect.Width > 0 && rect.Height > 0,
                Ellipse ellipse => ellipse.Width > 0 && ellipse.Height > 0,
                Line line => line.X1 != line.X2 || line.Y1 != line.Y2,
                Path path => path.Data is not null,
                Polyline stroke => stroke.Points.Count > 1,
                Canvas mosaic => mosaic.Children.Count > 0,
                _ => false,
            };
            if (commit && hasInk)
            {
                _annotationHistory.RecordAddition(element);
                _selectedAnnotation = element;
                UpdateSelectionAdorner();
            }
            else
            {
                AnnotationCanvas.Children.Remove(element);
            }
        }
        _activeElement = null;
        _activePolyline = null;
        _activeMosaicGroup = null;
    }

    private Rect ImageBounds => new(0, 0, AnnotationCanvas.Width, AnnotationCanvas.Height);
    private double CanvasUnitsPerDip => AnnotationCanvas.Width / Math.Max(1, StageViewbox.ActualWidth);

    private UIElement? HitTestAnnotation(Point point)
    {
        double tolerance = DesignTokens.Space.S1 * CanvasUnitsPerDip;
        foreach (var element in AnnotationCanvas.Children.Cast<UIElement>().Reverse().OrderByDescending(Panel.GetZIndex))
        {
            if (element.Visibility != Visibility.Visible || AnnotationTransform.GetBounds(element) is not { } bounds) continue;
            bounds.Inflate(tolerance, tolerance);
            if (!bounds.Contains(point)) continue;

            if (element is Shape shape)
            {
                var pen = new System.Windows.Media.Pen(System.Windows.Media.Brushes.Black, shape.StrokeThickness + tolerance * 2);
                if (!shape.RenderedGeometry.StrokeContains(pen, AnnotationCanvas.TranslatePoint(point, shape))) continue;
            }
            return element;
        }
        return null;
    }

    private bool BeginAnnotationDrag(UIElement element, ResizeHandle handle)
    {
        if (AnnotationTransform.GetBounds(element) is not { } bounds ||
            AnnotationTransform.Capture(element, bounds) is not { } snapshot) return false;

        _selectedAnnotation = element;
        if (AnnotationCanvas.CaptureMouse())
        {
            _annotationDrag = snapshot;
            _dragHandle = handle;
            _dragTarget = null;
        }
        UpdateSelectionAdorner();
        return true;
    }

    private void UpdateAnnotationDrag(Point point)
    {
        if (_annotationDrag is not { } drag) return;
        var delta = point - _startPoint;
        if (_dragTarget is null && delta.Length < DesignTokens.Space.S1 * CanvasUnitsPerDip) return;
        var limit = ImageBounds;
        var target = _dragHandle == ResizeHandle.None
            ? AnnotationTransform.MoveBounds(drag.Bounds, delta, limit)
            : AnnotationTransform.ResizeAnnotationBounds(drag.Bounds, _dragHandle, delta, limit, DesignTokens.Space.S4 * CanvasUnitsPerDip);
        if (delta.Length == 0 || target == drag.Bounds)
        {
            AnnotationTransform.Restore(drag);
            _dragTarget = null;
        }
        else if (AnnotationTransform.ApplyTransform(drag, target, limit))
        {
            _dragTarget = target;
        }
        UpdateSelectionAdorner();
    }

    private void FinishAnnotationDrag(bool commit)
    {
        if (_annotationDrag is not { } drag) return;
        _annotationDrag = null;
        if (commit && _dragTarget is { } target) _annotationHistory.RecordTransform(drag, target, ImageBounds);
        if (!commit && _dragTarget is not null) AnnotationTransform.Restore(drag);
        _dragTarget = null;
        AnnotationCanvas.ReleaseMouseCapture();
        UpdateSelectionAdorner();
    }

    private void AnnotationCanvas_LostMouseCapture(object sender, MouseEventArgs e)
    {
        if (!ReferenceEquals(e.OriginalSource, AnnotationCanvas)) return;
        FinishAnnotationDrag(commit: false);
        FinishDrawing(commit: false);
    }

    private void UpdateSelectionAdorner()
    {
        if (_selectedAnnotation is { } selected && !AnnotationCanvas.Children.Contains(selected)) _selectedAnnotation = null;
        if (OcrToggleBtn.IsChecked != true && _commitTextInput is null && _selectedAnnotation is { } element &&
            AnnotationTransform.GetBounds(element) is { } bounds)
        {
            AnnotationTransform.DrawAdorner(SelectionCanvas, bounds);
        }
        else
        {
            SelectionCanvas.Children.Clear();
        }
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
            _inlineTextBox = null;
            AnnotationCanvas.Children.Remove(tb);
            if (editingExisting is not null)
            {
                editingExisting.Visibility = Visibility.Visible;
                if (commit)
                {
                    _annotationHistory.EditText(editingExisting, tb.Text.Trim(), tb.Foreground);
                }
                UpdateSelectionAdorner();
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
            _selectedAnnotation = label;
            UpdateSelectionAdorner();
        }

        tb.PreviewKeyDown += (_, ke) =>
        {
            if (ke.Key == Key.Enter)
            {
                ke.Handled = true;
                Finish(commit: true);
                AnnotationCanvas.Focus();
            }
            else if (ke.Key == Key.Escape)
            {
                ke.Handled = true;
                Finish(commit: false);
                AnnotationCanvas.Focus();
            }
        };
        tb.LostFocus += (_, _) => Finish(commit: true);

        Canvas.SetLeft(tb, pos.X);
        Canvas.SetTop(tb, pos.Y);
        _inlineTextBox = tb;
        _commitTextInput = () => Finish(commit: true);
        AnnotationCanvas.Children.Add(tb);
        tb.Focus();
        if (editingExisting is not null) tb.SelectAll();
        UpdateSelectionAdorner();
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

    private void UndoBtn_Click(object sender, RoutedEventArgs e)
    {
        CommitPendingCanvasEdit();
        if (_annotationHistory.Undo() is null)
        {
            PinMotion.Shake(UndoBtn, 4.0);
        }
        UpdateSelectionAdorner();
    }

    private void RedoBtn_Click(object sender, RoutedEventArgs e)
    {
        CommitPendingCanvasEdit();
        if (_annotationHistory.Redo() is null)
        {
            PinMotion.Shake(RedoBtn, 4.0);
        }
        UpdateSelectionAdorner();
    }

    private void ResetBtn_Click(object sender, RoutedEventArgs e)
    {
        FinishAnnotationDrag(commit: false);
        FinishDrawing(commit: false);
        _commitTextInput = null;
        _inlineTextBox = null;
        _selectedAnnotation = null;
        AnnotationCanvas.Children.Clear();
        _annotationHistory.Clear();
        UpdateSelectionAdorner();
    }

    private async void PrivacyBtn_Click(object sender, RoutedEventArgs e)
    {
        await PerformPrivacyRedactAsync();
    }

    private void PrivacyBtn_RightClick(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        if (_privacyBusy) return;
        var menu = new ContextMenu();

        var allItem = new MenuItem { Header = L10n.CapturePrivacyMenuAll };
        allItem.Click += (_, _) => _ = PerformPrivacyRedactAsync(includeText: true, includeAvatars: true, replaceExisting: true);
        menu.Items.Add(allItem);

        var textOnly = new MenuItem { Header = L10n.CapturePrivacyMenuTextOnly };
        textOnly.Click += (_, _) => _ = PerformPrivacyRedactAsync(includeText: true, includeAvatars: false, replaceExisting: true);
        menu.Items.Add(textOnly);

        var avatarsOnly = new MenuItem { Header = L10n.CapturePrivacyMenuAvatarsOnly };
        avatarsOnly.Click += (_, _) => _ = PerformPrivacyRedactAsync(includeText: false, includeAvatars: true, replaceExisting: true);
        menu.Items.Add(avatarsOnly);

        menu.Items.Add(new Separator());

        var solidItem = new MenuItem
        {
            Header = L10n.CapturePrivacyMenuSolid,
            IsCheckable = true,
            IsChecked = _solidPrivacyMasks,
        };
        solidItem.Click += (_, _) =>
        {
            _solidPrivacyMasks = solidItem.IsChecked;
            RestylePrivacyMasks();
        };
        menu.Items.Add(solidItem);

        menu.PlacementTarget = PrivacyBtn;
        menu.IsOpen = true;
    }

    private bool HasPrivacyMasks =>
        AnnotationCanvas.Children.OfType<FrameworkElement>().Any(el => el.Tag as string == "privacy");

    private void ClearPrivacyMasks()
    {
        var active = AnnotationCanvas.Children
            .OfType<FrameworkElement>()
            .Where(el => el.Tag as string == "privacy")
            .Cast<UIElement>()
            .ToList();
        foreach (var el in active)
        {
            if (ReferenceEquals(el, _selectedAnnotation))
            {
                _selectedAnnotation = null;
            }
            _annotationHistory.Forget(el);
        }
        UpdateSelectionAdorner();
    }

    private void RestylePrivacyMasks()
    {
        var existing = AnnotationCanvas.Children
            .OfType<Canvas>()
            .Where(c => c.Tag as string == "privacy")
            .ToList();
        foreach (var canvas in existing)
        {
            if (AnnotationTransform.GetBounds(canvas) is not { } bounds) continue;
            var rebuilt = BuildPrivacyMaskCanvas(bounds, _solidPrivacyMasks);
            if (rebuilt is null) continue;
            var children = rebuilt.Children.Cast<UIElement>().ToList();
            rebuilt.Children.Clear();
            canvas.Children.Clear();
            foreach (var child in children) canvas.Children.Add(child);
        }
        UpdateSelectionAdorner();
    }

    private Canvas? BuildPrivacyMaskCanvas(Rect rect, bool solid)
    {
        if (_sourceBitmap is null || AnnotationCanvas.Width <= 0 || AnnotationCanvas.Height <= 0) return null;
        var group = new Canvas { Tag = "privacy" };
        if (solid)
        {
            var cover = new Rectangle
            {
                Width = rect.Width,
                Height = rect.Height,
                RadiusX = 3,
                RadiusY = 3,
                Fill = new SolidColorBrush(MediaColor.FromRgb(0x18, 0x1A, 0x20)),
            };
            Canvas.SetLeft(cover, rect.X);
            Canvas.SetTop(cover, rect.Y);
            group.Children.Add(cover);
            return group;
        }

        double block = Math.Clamp(Math.Min(rect.Width, rect.Height) / 3.0, 6.0, 14.0);
        int cols = Math.Max(1, (int)Math.Ceiling(rect.Width / block));
        int rows = Math.Max(1, (int)Math.Ceiling(rect.Height / block));
        double cellW = rect.Width / cols;
        double cellH = rect.Height / rows;

        for (int r = 0; r < rows; r++)
        {
            for (int c = 0; c < cols; c++)
            {
                double x = rect.X + c * cellW;
                double y = rect.Y + r * cellH;
                int px = (int)Math.Clamp((x + cellW / 2) / AnnotationCanvas.Width * _sourceBitmap.PixelWidth, 0, _sourceBitmap.PixelWidth - 1);
                int py = (int)Math.Clamp((y + cellH / 2) / AnnotationCanvas.Height * _sourceBitmap.PixelHeight, 0, _sourceBitmap.PixelHeight - 1);
                _sourceBitmap.CopyPixels(new Int32Rect(px, py, 1, 1), _mosaicPixel, 4, 0);
                var cell = new Rectangle
                {
                    Width = cellW + 0.5,
                    Height = cellH + 0.5,
                    Fill = new SolidColorBrush(MediaColor.FromRgb(_mosaicPixel[2], _mosaicPixel[1], _mosaicPixel[0])),
                };
                Canvas.SetLeft(cell, x);
                Canvas.SetTop(cell, y);
                group.Children.Add(cell);
            }
        }
        return group;
    }

    private async Task PerformPrivacyRedactAsync(bool includeText = true, bool? includeAvatars = null, bool replaceExisting = false)
    {
        if (_privacyBusy) return;
        CommitPendingCanvasEdit();
        if (OcrToggleBtn.IsChecked == true)
        {
            OcrToggleBtn.IsChecked = false;
        }
        if (!replaceExisting && HasPrivacyMasks)
        {
            ClearPrivacyMasks();
            StatusText.Text = L10n.CapturePrivacyHidden;
            HudLayer.Show(L10n.CapturePrivacyHidden, "\uE8A1");
            return;
        }

        _privacyBusy = true;
        StatusText.Text = L10n.CapturePrivacyScanning;
        OcrScanBeam.Start();
        try
        {
            var regions = await _core.DetectPrivacyRegionsAsync(_sourcePngPath, includeText, includeAvatars);
            if (!IsLoaded || _sourceBitmap is null) return;
            if (replaceExisting) ClearPrivacyMasks();

            var canvasBounds = new Rect(0, 0, AnnotationCanvas.Width, AnnotationCanvas.Height);
            int added = 0;
            foreach (var region in regions)
            {
                var raw = new Rect(
                    region.X * canvasBounds.Width,
                    region.Y * canvasBounds.Height,
                    Math.Max(4, region.Width * canvasBounds.Width),
                    Math.Max(4, region.Height * canvasBounds.Height));
                var rect = Rect.Intersect(raw, canvasBounds);
                if (rect.IsEmpty || rect.Width < 4 || rect.Height < 4) continue;
                bool covered = AnnotationCanvas.Children.OfType<Canvas>()
                    .Any(c => c.Tag as string == "privacy" && AnnotationTransform.GetBounds(c) is { } b && b.Contains(rect));
                if (covered) continue;

                var mask = BuildPrivacyMaskCanvas(rect, _solidPrivacyMasks);
                if (mask is null) continue;
                AnnotationCanvas.Children.Add(mask);
                _annotationHistory.RecordAddition(mask);
                added++;
            }

            if (added > 0)
            {
                string done = $"{L10n.CapturePrivacyDonePrefix}{added}{L10n.CapturePrivacyDoneSuffix}";
                StatusText.Text = done;
                HudLayer.Show(done, "\uE73E");
            }
            else
            {
                StatusText.Text = L10n.CapturePrivacyNone;
                HudLayer.Show(L10n.CapturePrivacyNone, "\uE783");
            }
        }
        catch
        {
            if (!IsLoaded || _sourceBitmap is null) return;
            StatusText.Text = L10n.CapturePrivacyFailed;
            HudLayer.Show(L10n.CapturePrivacyFailed, "\uE783");
        }
        finally
        {
            _privacyBusy = false;
            if (IsLoaded) OcrScanBeam.Stop();
        }
    }

    private async void OcrToggleBtn_Changed(object sender, RoutedEventArgs e)
    {
        CommitPendingCanvasEdit();
        UpdateSelectionAdorner();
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

    private void CommitPendingCanvasEdit()
    {
        FinishAnnotationDrag(commit: true);
        FinishDrawing(commit: true);
        _commitTextInput?.Invoke();
    }

    private (string Path, bool IsNewlyCreated) ExportAnnotatedPngToTemp()
    {
        CommitPendingCanvasEdit();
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
        if (AnnotationCanvas.IsKeyboardFocusWithin && OcrToggleBtn.IsChecked != true && HandleAnnotationKey(e.Key, Keyboard.Modifiers))
        {
            e.Handled = true;
            return;
        }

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
        else if (e.Key == Key.M && Keyboard.Modifiers == ModifierKeys.None)
        {
            e.Handled = true;
            _ = PerformPrivacyRedactAsync();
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

    private bool HandleAnnotationKey(Key key, ModifierKeys modifiers)
    {
        if (_selectedAnnotation is not { } element || (modifiers & ~ModifierKeys.Shift) != ModifierKeys.None) return false;
        switch (key)
        {
            case Key.Escape:
                FinishAnnotationDrag(commit: false);
                _selectedAnnotation = null;
                break;
            case Key.Back:
            case Key.Delete:
                FinishAnnotationDrag(commit: false);
                _annotationHistory.Remove(element);
                _selectedAnnotation = null;
                break;
            case Key.Left:
            case Key.Right:
            case Key.Up:
            case Key.Down:
                FinishAnnotationDrag(commit: false);
                if (AnnotationTransform.GetBounds(element) is not { } bounds ||
                    AnnotationTransform.Capture(element, bounds) is not { } snapshot) return false;
                double step = (modifiers == ModifierKeys.Shift ? 10 : 1) * CanvasUnitsPerDip;
                var offset = key switch
                {
                    Key.Left => new Vector(-step, 0),
                    Key.Right => new Vector(step, 0),
                    Key.Up => new Vector(0, -step),
                    _ => new Vector(0, step),
                };
                var target = AnnotationTransform.MoveBounds(bounds, offset, ImageBounds);
                if (target != bounds && AnnotationTransform.ApplyTransform(snapshot, target, ImageBounds))
                {
                    _annotationHistory.RecordTransform(snapshot, target, ImageBounds);
                }
                break;
            default:
                return false;
        }
        UpdateSelectionAdorner();
        return true;
    }
}
