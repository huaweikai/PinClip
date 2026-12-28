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
using Cursors = System.Windows.Input.Cursors;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MediaColor = System.Windows.Media.Color;
using MouseEventArgs = System.Windows.Input.MouseEventArgs;
using Path = System.Windows.Shapes.Path;
using Point = System.Windows.Point;
using Rectangle = System.Windows.Shapes.Rectangle;

namespace PinClip.Windows.Windows;

public partial class ScreenshotOverlayWindow : Window
{
    private enum OverlayPhase
    {
        Hovering,
        DraggingNew,
        Selected,
        MovingSelection,
        ResizingSelection,
        DrawingAnnotation,
        MovingAnnotation,
        ResizingAnnotation
    }

    private enum ResizeHandle
    {
        None,
        TopLeft,
        Top,
        TopRight,
        Right,
        BottomRight,
        Bottom,
        BottomLeft,
        Left
    }

    private const int LoupeCols = 11;
    private const int LoupeRows = 9;
    private static readonly (string Label, double Width)[] StrokePresets =
    [
        ("S", 2.5),
        ("M", 4.5),
        ("L", 8.0)
    ];

    private static readonly SolidColorBrush ActiveToolBgBrush = CreateFrozenBrush(MediaColor.FromArgb(0x66, 0x3B, 0x82, 0xF6));
    private static readonly SolidColorBrush AnnotationAccentBrush = CreateFrozenBrush(MediaColor.FromRgb(0x3B, 0x82, 0xF6));
    private static readonly DoubleCollection AnnotationDashArray = CreateFrozenDashArray();
    private readonly SolidColorBrush _magnifierSwatchBrush = new(MediaColor.FromRgb(0, 0, 0));

    private static SolidColorBrush CreateFrozenBrush(MediaColor c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    private static DoubleCollection CreateFrozenDashArray()
    {
        var d = new DoubleCollection { 4, 3 };
        d.Freeze();
        return d;
    }

    private readonly PinClipClient _core;
    private readonly int _capX;
    private readonly int _capY;
    private readonly int _capWidth;
    private readonly int _capHeight;
    private readonly List<WindowSnapCandidate> _snapWindows;
    private readonly bool _autoTranslateMode;
    private readonly Rect? _lastRegion;
    private readonly Rect? _initialSelection;

    // Single frozen BitmapSource (0 bytes on .NET LOH); nulled immediately on Closed
    private BitmapSource? _sourceBitmap;
    private readonly int _imgWidth;
    private readonly int _imgHeight;
    private readonly WriteableBitmap _loupeBitmap;
    private readonly byte[] _loupePixels = new byte[LoupeCols * LoupeRows * 4];
    private readonly byte[] _patchPixels = new byte[LoupeCols * LoupeRows * 4];
    private readonly byte[] _singlePixel = new byte[4];

    // Overlay state machine
    private OverlayPhase _phase = OverlayPhase.Hovering;
    private Point _cursorPt;
    private Point _dragAnchor;
    private Rect _selectionRect = Rect.Empty;
    private Rect _initialMoveRect;
    private ResizeHandle _activeHandle = ResizeHandle.None;
    private WindowSnapCandidate? _hoveredSnap;
    private WindowSnapCandidate? _pendingClickSnap;
    private Point? _pendingClickPt;
    private string _sampledHex = "#000000";
    private int _colorFormatIndex; // 0 = HEX, 1 = RGB, 2 = HSL

    // Pixel ruler measurement mode (toggled via `D` in hovering phase)
    private bool _isRulerMode;
    private bool _isDraggingRuler;
    private Point? _rulerStart;
    private Point? _rulerEnd;

    private enum BeautifyPreset
    {
        Aurora,
        AuroraDark,
        MinimalLight,
        Transparent
    }

    private static BeautifyPreset _lastBeautifyPreset = BeautifyPreset.Aurora;

    // Inline annotations
    private string? _activeTool;
    private bool _beautifyEnabled;
    private BeautifyPreset _beautifyPreset = _lastBeautifyPreset;
    private readonly System.Windows.Shapes.Path _spotlightVeilPath = new()
    {
        Fill = new SolidColorBrush(MediaColor.FromArgb(0x85, 0x00, 0x00, 0x00)),
        IsHitTestVisible = false,
        Visibility = Visibility.Collapsed
    };
    private MediaColor _activeColor = DesignTokens.AnnotationPalette[0];
    private double _strokeSize = 4.5;
    private Stack<UIElement> _undoStack = new();
    private Stack<UIElement> _redoStack = new();
    private UIElement? _selectedAnnotation;
    private AnnotationTransform.Snapshot? _annotationDragSnapshot;
    private ResizeHandle _annotationHandle = ResizeHandle.None;
    private Point _annotationDragAnchor;
    private UIElement? _activeElement;
    private Polyline? _activePolyline;
    private Canvas? _activeMosaicGroup;
    private System.Windows.Controls.TextBox? _inlineTextBox;
    private TextBlock? _editingTextBlock;
    private bool _isCancellingInlineText;
    private bool _actionBarShown;
    private bool _styleBarShown;
    private bool _isClosing;
    private bool _privacyBusy;
    private Rect _cachedPrivacyRect = Rect.Empty;
    private ulong? _privacySelectionId;
    private bool _solidPrivacyMasks;
    private bool _hidesPrivacyMasksInPreview;
    private readonly DispatcherTimer _privacyToastTimer = new() { Interval = TimeSpan.FromSeconds(1.6) };

    // Output events (all PNG paths passed out are owned temp files)
    public event Action<string>? CopyCompleted;
    public event Action<string>? SaveCompleted;
    public event Action<string, double, double, bool, Rect?>? PinRequested;
    public event Action<string, double, double, bool, Rect?>? OcrRequested;
    public event Action<string, bool>? TableOcrRequested;
    public event Action<string>? QrScanRequested;
    public event Action<string, uint, uint, bool>? TranslateRequested;
    public event Action<string>? ColorCopied;
    public event Action<string>? MeasurementCopied;
    public event Action<int>? DelayCaptureRequested;
    public event Action<Rect>? SelectionCommitted;
    public event Action<int, int, uint, uint, Rect, int, int, int, int>? RecordRequested;
    public event Action<int, int, uint, uint, Rect, int, int, int, int>? ScrollRequested;

    public ScreenshotOverlayWindow(
        PinClipClient core,
        FrozenMonitorCapture capture,
        List<WindowSnapCandidate> snapWindows,
        string mode,
        Rect? lastRegion = null,
        Rect? initialSelection = null)
    {
        InitializeComponent();
        _privacyToastTimer.Tick += (_, _) =>
        {
            _privacyToastTimer.Stop();
            PrivacyToast.Visibility = Visibility.Collapsed;
        };
        _core = core;
        _capX = capture.X;
        _capY = capture.Y;
        _capWidth = capture.Width;
        _capHeight = capture.Height;
        _snapWindows = snapWindows;
        _autoTranslateMode = string.Equals(mode, "translate", StringComparison.OrdinalIgnoreCase);
        _lastRegion = lastRegion;
        _initialSelection = initialSelection;

        _loupeBitmap = new WriteableBitmap(LoupeCols, LoupeRows, 96, 96, PixelFormats.Bgra32, null);
        MagnifierImage.Source = _loupeBitmap;
        MagnifierColorSwatch.Background = _magnifierSwatchBrush;

        _sourceBitmap = capture.Bitmap;
        _imgWidth = capture.Width;
        _imgHeight = capture.Height;
        BackdropImage.Source = _sourceBitmap;

        ApplyLocalizedLabels();
        SelectionBorder.BorderBrush = PinBrushes.Aurora();
        CopyBtn.Background = PinBrushes.Aurora();
        BuildStyleBar();

        Loaded += (_, _) =>
        {
            Win32Interop.SetPhysicalBoundsTopmost(
                this,
                _capX,
                _capY,
                _capWidth,
                _capHeight);

            SeedInitialHoverState();
            // Frozen screen appears immediately; dark scrim fades in cleanly.
            PinMotion.FadeTo(ScrimPath, 1.0, PinMotion.Fast, PinMotion.Gentle(), from: 0.0);
            Activate();
        };

        Closed += (_, _) =>
        {
            _isClosing = true;
            CancelInlineTextInput();
            _privacyToastTimer.Stop();
            _sourceBitmap = null;
            BackdropImage.Source = null;
            MagnifierImage.Source = null;
            AnnotationCanvas.Children.Clear();
            AnnotationCanvas.Clip = null;
            AnnotationHandleCanvas.Children.Clear();
            _selectedAnnotation = null;
            _annotationDragSnapshot = null;
            _activeElement = null;
            _activePolyline = null;
            _activeMosaicGroup = null;
            ClearPrivacyCache();
            ScrimPath.Data = null;
            _undoStack.Clear();
            _redoStack.Clear();
            _snapWindows.Clear();
        };
    }

    public void ShowOnMonitor()
    {
        Show();
        Win32Interop.SetPhysicalBoundsTopmost(
            this,
            _capX,
            _capY,
            _capWidth,
            _capHeight);
        Activate();
    }

    private void ApplyLocalizedLabels()
    {
        RefreshHintBannerText();

        ToolRectBtn.ToolTip = L10n.EditorToolRect;
        ToolArrowBtn.ToolTip = L10n.EditorToolArrow;
        ToolPenBtn.ToolTip = L10n.EditorToolPen;
        ToolMosaicBtn.ToolTip = L10n.EditorToolMosaic;
        ToolTextBtn.ToolTip = L10n.EditorToolText;
        ToolStepBtn.ToolTip = L10n.EditorToolStep;
        ToolSpotlightBtn.ToolTip = L10n.EditorToolSpotlight;
        ToolEllipseBtn.ToolTip = L10n.EditorToolEllipse;
        ToolLineBtn.ToolTip = L10n.EditorToolLine;
        ToolHighlighterBtn.ToolTip = L10n.EditorToolHighlighter;
        UndoBtn.ToolTip = L10n.EditorUndoWin;
        RedoBtn.ToolTip = L10n.EditorRedoWin;
        BeautifyBtn.ToolTip = L10n.CaptureActionBeautify;
        QrBtn.ToolTip = L10n.CaptureActionQr;
        PrivacyBtn.ToolTip = L10n.CaptureActionPrivacy;
        RecordBtn.ToolTip = L10n.CaptureActionRecord;
        ScrollBtn.ToolTip = L10n.CaptureActionScroll;
        PinBtn.ToolTip = $"{L10n.CaptureActionPin} (P)";
        OcrBtn.ToolTip = L10n.CaptureActionOcr;
        TranslateBtn.ToolTip = $"{L10n.CaptureActionTranslate} (T)";
        SaveBtn.ToolTip = $"{L10n.CaptureActionSave} (Ctrl+S)";
        CancelBtn.ToolTip = $"{L10n.CaptureActionCancel} (Esc)";
        CopyBtnLabel.Text = L10n.CaptureActionCopy;
        CopyBtn.ToolTip = $"{L10n.CaptureActionCopy} (Enter)";
    }

    private void SeedInitialHoverState()
    {
        var (cx, cy) = Win32Interop.GetPhysicalCursorPos();
        double dipW = Math.Max(1, ActualWidth);
        double dipH = Math.Max(1, ActualHeight);
        double localX = (cx - _capX) / Math.Max(1.0, _capWidth) * dipW;
        double localY = (cy - _capY) / Math.Max(1.0, _capHeight) * dipH;
        _cursorPt = new Point(Math.Clamp(localX, 0, dipW), Math.Clamp(localY, 0, dipH));

        _hoveredSnap = FindSnapCandidateAt(_cursorPt);
        if (_initialSelection is { } initRect && initRect.Width >= 8 && initRect.Height >= 8)
        {
            var clamped = Rect.Intersect(initRect, new Rect(0, 0, dipW, dipH));
            if (!clamped.IsEmpty && clamped.Width >= 8 && clamped.Height >= 8)
            {
                _selectionRect = clamped;
                FinishSelectionTransition();
                return;
            }
        }
        RenderOverlayState();
    }

    private void RefreshHintBannerText()
    {
        if (_isRulerMode)
        {
            HintText.Text = L10n.CaptureRulerHint;
            return;
        }
        if (_autoTranslateMode)
        {
            HintText.Text = L10n.CaptureHintTranslateWin;
            return;
        }
        var parts = new List<string> { L10n.CaptureHintSelect };
        if (_lastRegion.HasValue)
        {
            parts.Add(L10n.CaptureHintRepeatSuffix);
        }
        parts.Add(L10n.CaptureHintToolsSuffix);
        HintText.Text = string.Join(" · ", parts);
    }

    private void ToggleRulerMode(bool enabled)
    {
        _isRulerMode = enabled;
        _isDraggingRuler = false;
        _rulerStart = null;
        _rulerEnd = null;
        _pendingClickPt = null;
        _pendingClickSnap = null;
        RefreshHintBannerText();
        RenderOverlayState();
    }

    private (string Display, string CopyValue) FormatRulerReadout(Point start, Point end)
    {
        double fullW = Math.Max(1, ActualWidth);
        double fullH = Math.Max(1, ActualHeight);
        double scaleX = _imgWidth / fullW;
        double scaleY = _imgHeight / fullH;
        int dxPx = (int)Math.Round(Math.Abs(end.X - start.X) * scaleX);
        int dyPx = (int)Math.Round(Math.Abs(end.Y - start.Y) * scaleY);
        int lenPx = (int)Math.Round(Math.Sqrt(Math.Pow((end.X - start.X) * scaleX, 2) + Math.Pow((end.Y - start.Y) * scaleY, 2)));
        int lenDip = (int)Math.Round(Math.Sqrt(Math.Pow(end.X - start.X, 2) + Math.Pow(end.Y - start.Y, 2)));
        bool isHiDpi = scaleX > 1.05;

        if (dxPx == 0 || dyPx == 0)
        {
            string primary = $"{lenPx} px";
            string display = isHiDpi ? $"{primary}  ·  {lenDip} dip" : primary;
            return (display, primary);
        }
        int deg = (int)Math.Round(Math.Abs(Math.Atan2(end.Y - start.Y, end.X - start.X)) * 180.0 / Math.PI);
        return ($"{dxPx} × {dyPx} px  ·  L {lenPx} px ({deg}°)", $"{dxPx} × {dyPx} px ({lenPx} px)");
    }

    // MARK: - Style Bar Construction (Colors + Stroke Presets)

    private void BuildStyleBar()
    {
        ColorSwatchesPanel.Children.Clear();
        foreach (var color in DesignTokens.AnnotationPalette)
        {
            bool active = color == _activeColor;
            var swatch = new Border
            {
                Width = 18,
                Height = 18,
                CornerRadius = new CornerRadius(9),
                Margin = new Thickness(0, 0, 5, 0),
                Background = new SolidColorBrush(color),
                BorderThickness = new Thickness(active ? 2.2 : 1),
                BorderBrush = active
                    ? System.Windows.Media.Brushes.White
                    : new SolidColorBrush(MediaColor.FromArgb(0x55, 0xFF, 0xFF, 0xFF)),
                Cursor = Cursors.Hand
            };
            swatch.MouseLeftButtonDown += (_, e) =>
            {
                e.Handled = true;
                _activeColor = color;
                BuildStyleBar();
                foreach (UIElement child in ColorSwatchesPanel.Children)
                {
                    if (child is Border b && b.Background is SolidColorBrush scb && scb.Color == color)
                    {
                        PinMotion.Pop(b, 1.18, PinMotion.Instant, PinMotion.Snappy());
                        break;
                    }
                }
            };
            ColorSwatchesPanel.Children.Add(swatch);
        }

        StrokePresetsPanel.Children.Clear();
        foreach (var (label, width) in StrokePresets)
        {
            bool active = Math.Abs(_strokeSize - width) < 0.1;
            var pill = new Border
            {
                Width = 22,
                Height = 20,
                CornerRadius = new CornerRadius(5),
                Margin = new Thickness(0, 0, 3, 0),
                Background = active
                    ? new SolidColorBrush(MediaColor.FromRgb(0x3B, 0x82, 0xF6))
                    : new SolidColorBrush(MediaColor.FromArgb(0x22, 0xFF, 0xFF, 0xFF)),
                Cursor = Cursors.Hand,
                Child = new TextBlock
                {
                    Text = label,
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = System.Windows.Media.Brushes.White,
                    HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            pill.MouseLeftButtonDown += (_, e) =>
            {
                e.Handled = true;
                _strokeSize = width;
                BuildStyleBar();
            };
            StrokePresetsPanel.Children.Add(pill);
        }
    }

    private void UpdateToolButtonHighlight()
    {
        var idleBrush = System.Windows.Media.Brushes.Transparent;

        foreach (var btn in new[]
        {
            ToolRectBtn, ToolArrowBtn, ToolPenBtn, ToolMosaicBtn, ToolTextBtn,
            ToolStepBtn, ToolSpotlightBtn, ToolEllipseBtn, ToolLineBtn, ToolHighlighterBtn
        })
        {
            bool selected = btn.Tag is string t && t == _activeTool;
            btn.Background = selected ? ActiveToolBgBrush : idleBrush;
        }
        BeautifyBtn.Background = _beautifyEnabled ? ActiveToolBgBrush : idleBrush;
        PrivacyBtn.Background = HasActivePrivacyMasks && !_hidesPrivacyMasksInPreview ? ActiveToolBgBrush : idleBrush;

        UndoBtn.IsEnabled = _undoStack.Count > 0;
        RedoBtn.IsEnabled = _redoStack.Count > 0;
    }

    // MARK: - Window Snap Coordinate Conversion

    private Rect SnapRectToDips(WindowSnapCandidate candidate)
    {
        double sx = Math.Max(1, ActualWidth) / Math.Max(1.0, _capWidth);
        double sy = Math.Max(1, ActualHeight) / Math.Max(1.0, _capHeight);
        var r = candidate.PhysicalLocalRect;
        return new Rect(r.X * sx, r.Y * sy, r.Width * sx, r.Height * sy);
    }

    private WindowSnapCandidate? FindSnapCandidateAt(Point dipPt)
    {
        double sx = Math.Max(1.0, _capWidth) / Math.Max(1, ActualWidth);
        double sy = Math.Max(1.0, _capHeight) / Math.Max(1, ActualHeight);
        var physPt = new Point(dipPt.X * sx, dipPt.Y * sy);

        foreach (var cand in _snapWindows)
        {
            if (cand.PhysicalLocalRect.Contains(physPt))
            {
                return cand;
            }
        }
        return null;
    }

    // MARK: - Visual State Rendering

    private void RenderOverlayState()
    {
        double fullW = Math.Max(1, ActualWidth);
        double fullH = Math.Max(1, ActualHeight);

        Rect cutout = Rect.Empty;
        string? extraBadgeLabel = null;
        bool showHandles = false;
        bool showToolbars = false;
        bool showMagnifier = false;

        switch (_phase)
        {
            case OverlayPhase.Hovering:
                HintPill.Visibility = Visibility.Visible;
                showMagnifier = true;
                if (!_isRulerMode && _hoveredSnap is not null)
                {
                    cutout = SnapRectToDips(_hoveredSnap);
                    extraBadgeLabel = _hoveredSnap.Title;
                }
                break;

            case OverlayPhase.DraggingNew:
                HintPill.Visibility = Visibility.Collapsed;
                cutout = _selectionRect;
                showMagnifier = true;
                break;

            case OverlayPhase.Selected:
            case OverlayPhase.MovingAnnotation:
            case OverlayPhase.ResizingAnnotation:
                HintPill.Visibility = Visibility.Collapsed;
                cutout = _selectionRect;
                showHandles = true;
                showToolbars = true;
                break;

            case OverlayPhase.MovingSelection:
                HintPill.Visibility = Visibility.Collapsed;
                cutout = _selectionRect;
                showHandles = true;
                break;

            case OverlayPhase.ResizingSelection:
                HintPill.Visibility = Visibility.Collapsed;
                cutout = _selectionRect;
                showHandles = true;
                showMagnifier = true;
                break;

            case OverlayPhase.DrawingAnnotation:
                HintPill.Visibility = Visibility.Collapsed;
                cutout = _selectionRect;
                showHandles = true;
                showToolbars = true;
                break;
        }

        // Update dark scrim cutout & pixel ruler overlays
        var fullGeom = new RectangleGeometry(new Rect(0, 0, fullW, fullH));
        fullGeom.Freeze();
        if (_isRulerMode && _phase == OverlayPhase.Hovering)
        {
            ScrimPath.Data = null;
            SelectionBorder.Visibility = Visibility.Collapsed;
            AnnotationCanvas.Clip = null;
            RenderRulerOverlay(fullW, fullH);
        }
        else if (cutout.IsEmpty || cutout.Width < 1 || cutout.Height < 1)
        {
            RulerLinePath.Visibility = Visibility.Collapsed;
            RulerGuidePath.Visibility = Visibility.Collapsed;
            ScrimPath.Data = fullGeom;
            SelectionBorder.Visibility = Visibility.Collapsed;
            SizeBadge.Visibility = Visibility.Collapsed;
            AnnotationCanvas.Clip = null;
        }
        else
        {
            RulerLinePath.Visibility = Visibility.Collapsed;
            RulerGuidePath.Visibility = Visibility.Collapsed;
            var cutoutGeom = new RectangleGeometry(cutout);
            cutoutGeom.Freeze();
            var scrimGeom = new CombinedGeometry(GeometryCombineMode.Exclude, fullGeom, cutoutGeom);
            scrimGeom.Freeze();
            ScrimPath.Data = scrimGeom;
            SelectionBorder.Visibility = Visibility.Visible;
            Canvas.SetLeft(SelectionBorder, cutout.X);
            Canvas.SetTop(SelectionBorder, cutout.Y);
            SelectionBorder.Width = cutout.Width;
            SelectionBorder.Height = cutout.Height;
            AnnotationCanvas.Clip = cutoutGeom;

            int pxW = (int)Math.Round(cutout.Width / fullW * _imgWidth);
            int pxH = (int)Math.Round(cutout.Height / fullH * _imgHeight);
            string badgeText = $"{pxW} × {pxH} px";
            if (!string.IsNullOrWhiteSpace(extraBadgeLabel))
            {
                string shortTitle = extraBadgeLabel.Length > 28 ? extraBadgeLabel[..28] + "…" : extraBadgeLabel;
                badgeText = $"{badgeText} · {shortTitle}";
            }
            SizeBadgeText.Text = badgeText;
            SizeBadge.Visibility = Visibility.Visible;
            SizeBadge.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
            double bw = SizeBadge.DesiredSize.Width;
            double bh = SizeBadge.DesiredSize.Height;
            double bx = Math.Clamp(cutout.X, 6, Math.Max(6, fullW - bw - 6));
            double by = cutout.Y >= bh + 8 ? cutout.Y - bh - 6 : cutout.Y + 6;
            Canvas.SetLeft(SizeBadge, bx);
            Canvas.SetTop(SizeBadge, by);
        }

        UpdateResizeHandles(showHandles ? cutout : Rect.Empty);
        UpdateFloatingToolbars(showToolbars ? cutout : Rect.Empty);

        if (showMagnifier)
        {
            UpdateMagnifier(_cursorPt);
            MagnifierPanel.Visibility = Visibility.Visible;
        }
        else
        {
            MagnifierPanel.Visibility = Visibility.Collapsed;
        }

        UpdateToolButtonHighlight();
        UpdateAnnotationAdorner();
    }

    private void RenderRulerOverlay(double fullW, double fullH)
    {
        if (_rulerStart is not { } start || _rulerEnd is not { } end)
        {
            RulerLinePath.Visibility = Visibility.Collapsed;
            RulerGuidePath.Visibility = Visibility.Collapsed;
            SizeBadge.Visibility = Visibility.Collapsed;
            return;
        }

        double dx = end.X - start.X;
        double dy = end.Y - start.Y;
        double len = Math.Sqrt(dx * dx + dy * dy);
        if (len < 1)
        {
            RulerLinePath.Visibility = Visibility.Collapsed;
            RulerGuidePath.Visibility = Visibility.Collapsed;
            SizeBadge.Visibility = Visibility.Collapsed;
            return;
        }

        double nx = -dy / len * 6.0;
        double ny = dx / len * 6.0;
        var lineGroup = new GeometryGroup();
        lineGroup.Children.Add(new LineGeometry(start, end));
        lineGroup.Children.Add(new LineGeometry(new Point(start.X - nx, start.Y - ny), new Point(start.X + nx, start.Y + ny)));
        lineGroup.Children.Add(new LineGeometry(new Point(end.X - nx, end.Y - ny), new Point(end.X + nx, end.Y + ny)));
        lineGroup.Freeze();
        RulerLinePath.Data = lineGroup;
        RulerLinePath.Visibility = Visibility.Visible;

        if (Math.Abs(dx) >= 2 && Math.Abs(dy) >= 2)
        {
            var corner = new Point(end.X, start.Y);
            var guideGroup = new GeometryGroup();
            guideGroup.Children.Add(new LineGeometry(start, corner));
            guideGroup.Children.Add(new LineGeometry(corner, end));
            guideGroup.Freeze();
            RulerGuidePath.Data = guideGroup;
            RulerGuidePath.Visibility = Visibility.Visible;
        }
        else
        {
            RulerGuidePath.Visibility = Visibility.Collapsed;
        }

        var readout = FormatRulerReadout(start, end);
        SizeBadgeText.Text = readout.Display;
        SizeBadge.Visibility = Visibility.Visible;
        SizeBadge.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        double bw = SizeBadge.DesiredSize.Width;
        double bh = SizeBadge.DesiredSize.Height;
        double midX = (start.X + end.X) / 2.0;
        double topY = Math.Min(start.Y, end.Y);
        double bx = Math.Clamp(midX - bw / 2.0, 8, Math.Max(8, fullW - bw - 8));
        double by = topY >= bh + 16 ? topY - bh - 10 : Math.Min(Math.Max(start.Y, end.Y) + 10, Math.Max(8, fullH - bh - 8));
        Canvas.SetLeft(SizeBadge, bx);
        Canvas.SetTop(SizeBadge, by);
    }

    private void UpdateResizeHandles(Rect rect)
    {
        var handles = new (Ellipse Dot, double X, double Y)[]
        {
            (HandleTL, rect.Left, rect.Top),
            (HandleT, rect.Left + rect.Width / 2, rect.Top),
            (HandleTR, rect.Right, rect.Top),
            (HandleR, rect.Right, rect.Top + rect.Height / 2),
            (HandleBR, rect.Right, rect.Bottom),
            (HandleB, rect.Left + rect.Width / 2, rect.Bottom),
            (HandleBL, rect.Left, rect.Bottom),
            (HandleL, rect.Left, rect.Top + rect.Height / 2)
        };

        bool visible = !rect.IsEmpty && rect.Width >= 8 && rect.Height >= 8;
        foreach (var (dot, x, y) in handles)
        {
            dot.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
            if (visible)
            {
                Canvas.SetLeft(dot, x - dot.Width / 2);
                Canvas.SetTop(dot, y - dot.Height / 2);
            }
        }
    }

    private void UpdateFloatingToolbars(Rect rect)
    {
        if (rect.IsEmpty || rect.Width < 8 || rect.Height < 8)
        {
            ActionBar.Visibility = Visibility.Collapsed;
            StyleBar.Visibility = Visibility.Collapsed;
            _actionBarShown = false;
            _styleBarShown = false;
            return;
        }

        double fullW = Math.Max(1, ActualWidth);
        double fullH = Math.Max(1, ActualHeight);

        bool actionBarAppearing = !_actionBarShown;
        ActionBar.Visibility = Visibility.Visible;
        _actionBarShown = true;
        ActionBar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        double barW = ActionBar.DesiredSize.Width;
        double barH = ActionBar.DesiredSize.Height;

        bool showStyle = !string.IsNullOrEmpty(_activeTool);
        bool styleBarAppearing = showStyle && !_styleBarShown;
        StyleBar.Visibility = showStyle ? Visibility.Visible : Visibility.Collapsed;
        _styleBarShown = showStyle;
        double styleW = 0;
        double styleH = 0;
        if (showStyle)
        {
            StyleBar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
            styleW = StyleBar.DesiredSize.Width;
            styleH = StyleBar.DesiredSize.Height;
        }

        double totalH = barH + (showStyle ? styleH + 6 : 0);
        double barX = Math.Clamp(rect.Right - barW, 8, Math.Max(8, fullW - barW - 8));
        double barY;
        bool placeStyleAbove = false;

        if (rect.Bottom + 8 + totalH <= fullH - 8)
        {
            // Below selection
            barY = rect.Bottom + 8;
        }
        else if (rect.Top - 8 - totalH >= 8)
        {
            // Above selection
            barY = rect.Top - 8 - barH;
            placeStyleAbove = true;
        }
        else
        {
            // Full-screen or tall selection: tuck inside bottom-right
            barY = Math.Clamp(rect.Bottom - totalH - 10, 8, Math.Max(8, fullH - totalH - 8));
        }

        Canvas.SetLeft(ActionBar, barX);
        Canvas.SetTop(ActionBar, barY);

        if (actionBarAppearing)
        {
            PinMotion.SlideIn(ActionBar, 0, placeStyleAbove ? -6 : 8, PinMotion.Normal, PinMotion.Bouncy());
        }

        if (showStyle)
        {
            double styleX = Math.Clamp(barX, 8, Math.Max(8, fullW - styleW - 8));
            double styleY = placeStyleAbove ? (barY - styleH - 6) : (barY + barH + 6);
            Canvas.SetLeft(StyleBar, styleX);
            Canvas.SetTop(StyleBar, styleY);

            if (styleBarAppearing)
            {
                PinMotion.SlideIn(StyleBar, 0, placeStyleAbove ? -5 : 6, PinMotion.Fast, PinMotion.Snappy());
            }
        }
    }

    private void UpdateMagnifier(Point dipPt)
    {
        if (_sourceBitmap is null || _imgWidth <= 0 || _imgHeight <= 0) return;

        double fullW = Math.Max(1, ActualWidth);
        double fullH = Math.Max(1, ActualHeight);
        int centerPx = Math.Clamp((int)Math.Floor(dipPt.X / fullW * _imgWidth), 0, _imgWidth - 1);
        int centerPy = Math.Clamp((int)Math.Floor(dipPt.Y / fullH * _imgHeight), 0, _imgHeight - 1);

        int halfC = LoupeCols / 2;
        int halfR = LoupeRows / 2;

        // Read ONLY the clamped 11x9 region (<= 396 bytes) directly from _sourceBitmap
        int minX = Math.Clamp(centerPx - halfC, 0, _imgWidth - 1);
        int minY = Math.Clamp(centerPy - halfR, 0, _imgHeight - 1);
        int maxX = Math.Clamp(centerPx + halfC, 0, _imgWidth - 1);
        int maxY = Math.Clamp(centerPy + halfR, 0, _imgHeight - 1);
        int rw = maxX - minX + 1;
        int rh = maxY - minY + 1;
        int patchStride = rw * 4;
        _sourceBitmap.CopyPixels(new Int32Rect(minX, minY, rw, rh), _patchPixels, patchStride, 0);

        int dst = 0;
        byte centerB = 0, centerG = 0, centerR = 0;
        for (int row = 0; row < LoupeRows; row++)
        {
            int sy = centerPy + (row - halfR);
            for (int col = 0; col < LoupeCols; col++)
            {
                int sx = centerPx + (col - halfC);
                if (sx >= minX && sx <= maxX && sy >= minY && sy <= maxY)
                {
                    int srcOff = (sy - minY) * patchStride + (sx - minX) * 4;
                    byte b = _patchPixels[srcOff];
                    byte g = _patchPixels[srcOff + 1];
                    byte r = _patchPixels[srcOff + 2];
                    _loupePixels[dst++] = b;
                    _loupePixels[dst++] = g;
                    _loupePixels[dst++] = r;
                    _loupePixels[dst++] = 255;
                    if (sx == centerPx && sy == centerPy)
                    {
                        centerB = b;
                        centerG = g;
                        centerR = r;
                    }
                }
                else
                {
                    _loupePixels[dst++] = 18;
                    _loupePixels[dst++] = 18;
                    _loupePixels[dst++] = 22;
                    _loupePixels[dst++] = 255;
                }
            }
        }

        _loupeBitmap.WritePixels(new Int32Rect(0, 0, LoupeCols, LoupeRows), _loupePixels, LoupeCols * 4, 0);

        _sampledHex = FormatSampledColor(centerR, centerG, centerB, _colorFormatIndex);
        MagnifierHexText.Text = _sampledHex;
        _magnifierSwatchBrush.Color = MediaColor.FromRgb(centerR, centerG, centerB);
        MagnifierCoordText.Text = $"{centerPx}, {centerPy} · {L10n.CaptureLoupeHint}";

        // Position loupe offset from cursor, flipping if near right/bottom screen edge
        double lw = MagnifierPanel.Width;
        double lh = 152;
        double lx = dipPt.X + 18 + lw <= fullW - 8 ? dipPt.X + 18 : dipPt.X - lw - 18;
        double ly = dipPt.Y + 18 + lh <= fullH - 8 ? dipPt.Y + 18 : dipPt.Y - lh - 18;
        Canvas.SetLeft(MagnifierPanel, Math.Clamp(lx, 6, Math.Max(6, fullW - lw - 6)));
        Canvas.SetTop(MagnifierPanel, Math.Clamp(ly, 6, Math.Max(6, fullH - lh - 6)));
    }

    // MARK: - Resize Handle Hit-Testing & Cursors

    private ResizeHandle HitTestResizeHandle(Point pt, Rect rect)
    {
        if (rect.IsEmpty) return ResizeHandle.None;
        const double hitR = 9.0;

        bool Near(double a, double b) => Math.Abs(a - b) <= hitR;
        bool NearPt(double x, double y) => Math.Abs(pt.X - x) <= hitR && Math.Abs(pt.Y - y) <= hitR;

        if (NearPt(rect.Left, rect.Top)) return ResizeHandle.TopLeft;
        if (NearPt(rect.Right, rect.Top)) return ResizeHandle.TopRight;
        if (NearPt(rect.Right, rect.Bottom)) return ResizeHandle.BottomRight;
        if (NearPt(rect.Left, rect.Bottom)) return ResizeHandle.BottomLeft;
        if (NearPt(rect.Left + rect.Width / 2, rect.Top)) return ResizeHandle.Top;
        if (NearPt(rect.Right, rect.Top + rect.Height / 2)) return ResizeHandle.Right;
        if (NearPt(rect.Left + rect.Width / 2, rect.Bottom)) return ResizeHandle.Bottom;
        if (NearPt(rect.Left, rect.Top + rect.Height / 2)) return ResizeHandle.Left;

        // Also allow grabbing anywhere along the 4 borders
        if (pt.X >= rect.Left && pt.X <= rect.Right && Near(pt.Y, rect.Top)) return ResizeHandle.Top;
        if (pt.X >= rect.Left && pt.X <= rect.Right && Near(pt.Y, rect.Bottom)) return ResizeHandle.Bottom;
        if (pt.Y >= rect.Top && pt.Y <= rect.Bottom && Near(pt.X, rect.Left)) return ResizeHandle.Left;
        if (pt.Y >= rect.Top && pt.Y <= rect.Bottom && Near(pt.X, rect.Right)) return ResizeHandle.Right;

        return ResizeHandle.None;
    }

    private static readonly ResizeHandle[] AnnotationHandleKinds =
    [
        ResizeHandle.TopLeft,
        ResizeHandle.Top,
        ResizeHandle.TopRight,
        ResizeHandle.Right,
        ResizeHandle.BottomRight,
        ResizeHandle.Bottom,
        ResizeHandle.BottomLeft,
        ResizeHandle.Left
    ];

    private static Point AnnotationHandlePoint(Rect rect, ResizeHandle handle) => handle switch
    {
        ResizeHandle.TopLeft => new Point(rect.Left, rect.Top),
        ResizeHandle.Top => new Point(rect.Left + rect.Width / 2, rect.Top),
        ResizeHandle.TopRight => new Point(rect.Right, rect.Top),
        ResizeHandle.Right => new Point(rect.Right, rect.Top + rect.Height / 2),
        ResizeHandle.BottomRight => new Point(rect.Right, rect.Bottom),
        ResizeHandle.Bottom => new Point(rect.Left + rect.Width / 2, rect.Bottom),
        ResizeHandle.BottomLeft => new Point(rect.Left, rect.Bottom),
        ResizeHandle.Left => new Point(rect.Left, rect.Top + rect.Height / 2),
        _ => new Point(rect.Left, rect.Top),
    };

    private static Cursor CursorForResizeHandle(ResizeHandle handle) => handle switch
    {
        ResizeHandle.TopLeft or ResizeHandle.BottomRight => Cursors.SizeNWSE,
        ResizeHandle.TopRight or ResizeHandle.BottomLeft => Cursors.SizeNESW,
        ResizeHandle.Top or ResizeHandle.Bottom => Cursors.SizeNS,
        ResizeHandle.Left or ResizeHandle.Right => Cursors.SizeWE,
        _ => Cursors.Cross,
    };

    private ResizeHandle HitTestAnnotationHandle(Point pt)
    {
        if (_selectedAnnotation is null) return ResizeHandle.None;
        if (AnnotationTransform.GetBounds(_selectedAnnotation) is not { } bounds) return ResizeHandle.None;
        const double hitRadius = 8.0;
        foreach (var kind in AnnotationHandleKinds)
        {
            var hp = AnnotationHandlePoint(bounds, kind);
            if (Math.Abs(pt.X - hp.X) <= hitRadius && Math.Abs(pt.Y - hp.Y) <= hitRadius) return kind;
        }
        return ResizeHandle.None;
    }

    private UIElement? HitTestAnnotationAt(Point pt)
    {
        for (int i = AnnotationCanvas.Children.Count - 1; i >= 0; i--)
        {
            var child = AnnotationCanvas.Children[i];
            if (ReferenceEquals(child, _spotlightVeilPath)) continue;
            if (_hidesPrivacyMasksInPreview && child is Canvas { Tag: "privacy" }) continue;
            if (AnnotationTransform.GetBounds(child) is { } bounds && bounds.Contains(pt)) return child;
        }
        return null;
    }

    private void SetSelectedAnnotation(UIElement? element)
    {
        _selectedAnnotation = element;
        _annotationDragSnapshot = null;
        _annotationHandle = ResizeHandle.None;
        UpdateAnnotationAdorner();
    }

    private void ClearAnnotationSelection()
    {
        _selectedAnnotation = null;
        _annotationDragSnapshot = null;
        _annotationHandle = ResizeHandle.None;
        AnnotationHandleCanvas.Children.Clear();
    }

    private void UpdateAnnotationAdorner()
    {
        AnnotationHandleCanvas.Children.Clear();
        if (_selectedAnnotation is null || !AnnotationCanvas.Children.Contains(_selectedAnnotation)
            || _phase is not (OverlayPhase.Selected or OverlayPhase.MovingAnnotation or OverlayPhase.ResizingAnnotation))
        {
            return;
        }
        if (AnnotationTransform.GetBounds(_selectedAnnotation) is not { } bounds || bounds.Width < 1 || bounds.Height < 1)
        {
            return;
        }

        var outline = new Rectangle
        {
            Width = bounds.Width + 8,
            Height = bounds.Height + 8,
            Stroke = AnnotationAccentBrush,
            StrokeThickness = 1.2,
            StrokeDashArray = AnnotationDashArray,
            Fill = System.Windows.Media.Brushes.Transparent,
            RadiusX = 3,
            RadiusY = 3,
            IsHitTestVisible = false,
        };
        Canvas.SetLeft(outline, bounds.X - 4);
        Canvas.SetTop(outline, bounds.Y - 4);
        AnnotationHandleCanvas.Children.Add(outline);

        foreach (var kind in AnnotationHandleKinds)
        {
            var hp = AnnotationHandlePoint(bounds, kind);
            var dot = new Rectangle
            {
                Width = 8,
                Height = 8,
                Fill = System.Windows.Media.Brushes.White,
                Stroke = AnnotationAccentBrush,
                StrokeThickness = 1.4,
                RadiusX = 1.5,
                RadiusY = 1.5,
                IsHitTestVisible = false,
            };
            Canvas.SetLeft(dot, hp.X - 4);
            Canvas.SetTop(dot, hp.Y - 4);
            AnnotationHandleCanvas.Children.Add(dot);
        }
    }

    private void BeginMovingAnnotation(Point pt)
    {
        if (_selectedAnnotation is null) return;
        if (AnnotationTransform.GetBounds(_selectedAnnotation) is not { } bounds) return;
        var snapshot = AnnotationTransform.Capture(_selectedAnnotation, bounds);
        if (snapshot is null) return;
        _annotationDragSnapshot = snapshot;
        _annotationDragAnchor = pt;
        _phase = OverlayPhase.MovingAnnotation;
        CanvasHitLayer.CaptureMouse();
        RenderOverlayState();
    }

    private void BeginResizingAnnotation(ResizeHandle handle, Point pt)
    {
        if (_selectedAnnotation is null) return;
        if (AnnotationTransform.GetBounds(_selectedAnnotation) is not { } bounds) return;
        var snapshot = AnnotationTransform.Capture(_selectedAnnotation, bounds);
        if (snapshot is null) return;
        _annotationDragSnapshot = snapshot;
        _annotationHandle = handle;
        _annotationDragAnchor = pt;
        _phase = OverlayPhase.ResizingAnnotation;
        CanvasHitLayer.CaptureMouse();
        RenderOverlayState();
    }

    private void UpdateMovingAnnotation(Point pt)
    {
        if (_annotationDragSnapshot is null) return;
        var delta = pt - _annotationDragAnchor;
        var bounds = _annotationDragSnapshot.Bounds;
        var moved = new Rect(bounds.X + delta.X, bounds.Y + delta.Y, bounds.Width, bounds.Height);
        ApplyAnnotationBounds(_annotationDragSnapshot, ClampRectInto(moved, _selectionRect));
    }

    private void UpdateResizingAnnotation(Point pt)
    {
        if (_annotationDragSnapshot is null) return;
        var target = ResizeAnnotationBounds(_annotationDragSnapshot.Bounds, _annotationHandle, pt - _annotationDragAnchor);
        ApplyAnnotationBounds(_annotationDragSnapshot, target);
    }

    private void ApplyAnnotationBounds(AnnotationTransform.Snapshot snapshot, Rect target)
    {
        if (!AnnotationTransform.ApplyTransform(snapshot, target, _selectionRect)) return;
        if (AnnotationTransform.IsSpotlight(snapshot.Element)) RebuildSpotlightVeil();
        UpdateAnnotationAdorner();
    }

    private static Rect ClampRectInto(Rect rect, Rect bounds)
    {
        double w = Math.Min(rect.Width, bounds.Width);
        double h = Math.Min(rect.Height, bounds.Height);
        double x = Math.Clamp(rect.X, bounds.Left, Math.Max(bounds.Left, bounds.Right - w));
        double y = Math.Clamp(rect.Y, bounds.Top, Math.Max(bounds.Top, bounds.Bottom - h));
        return new Rect(x, y, w, h);
    }

    private Rect ResizeAnnotationBounds(Rect initial, ResizeHandle handle, Vector delta)
    {
        double minX = initial.Left;
        double minY = initial.Top;
        double maxX = initial.Right;
        double maxY = initial.Bottom;

        switch (handle)
        {
            case ResizeHandle.TopLeft: minX += delta.X; minY += delta.Y; break;
            case ResizeHandle.Top: minY += delta.Y; break;
            case ResizeHandle.TopRight: maxX += delta.X; minY += delta.Y; break;
            case ResizeHandle.Right: maxX += delta.X; break;
            case ResizeHandle.BottomRight: maxX += delta.X; maxY += delta.Y; break;
            case ResizeHandle.Bottom: maxY += delta.Y; break;
            case ResizeHandle.BottomLeft: minX += delta.X; maxY += delta.Y; break;
            case ResizeHandle.Left: minX += delta.X; break;
        }

        double left = Math.Clamp(Math.Min(minX, maxX), _selectionRect.Left, _selectionRect.Right);
        double right = Math.Clamp(Math.Max(minX, maxX), _selectionRect.Left, _selectionRect.Right);
        double top = Math.Clamp(Math.Min(minY, maxY), _selectionRect.Top, _selectionRect.Bottom);
        double bottom = Math.Clamp(Math.Max(minY, maxY), _selectionRect.Top, _selectionRect.Bottom);
        double minSize = Math.Min(16, Math.Min(_selectionRect.Width, _selectionRect.Height));

        if (right - left < minSize)
        {
            if (handle is ResizeHandle.Left or ResizeHandle.TopLeft or ResizeHandle.BottomLeft)
                left = Math.Max(_selectionRect.Left, right - minSize);
            else
                right = Math.Min(_selectionRect.Right, left + minSize);
        }
        if (bottom - top < minSize)
        {
            if (handle is ResizeHandle.Top or ResizeHandle.TopLeft or ResizeHandle.TopRight)
                top = Math.Max(_selectionRect.Top, bottom - minSize);
            else
                bottom = Math.Min(_selectionRect.Bottom, top + minSize);
        }

        return new Rect(left, top, Math.Max(1, right - left), Math.Max(1, bottom - top));
    }

    private void NudgeSelectedAnnotation(Vector delta)
    {
        if (_selectedAnnotation is null) return;
        if (AnnotationTransform.GetBounds(_selectedAnnotation) is not { } bounds) return;
        var snapshot = AnnotationTransform.Capture(_selectedAnnotation, bounds);
        if (snapshot is null) return;
        var moved = new Rect(bounds.X + delta.X, bounds.Y + delta.Y, bounds.Width, bounds.Height);
        ApplyAnnotationBounds(snapshot, ClampRectInto(moved, _selectionRect));
    }

    private void DeleteSelectedAnnotation()
    {
        if (_selectedAnnotation is null) return;
        var element = _selectedAnnotation;
        ClearAnnotationSelection();
        AnnotationCanvas.Children.Remove(element);
        _undoStack = WithoutAnnotation(_undoStack, element);
        _redoStack = WithoutAnnotation(_redoStack, element);
        RebuildSpotlightVeil();
        UpdateToolButtonHighlight();
        UpdateAnnotationAdorner();
    }

    private static Stack<UIElement> WithoutAnnotation(Stack<UIElement> source, UIElement element)
    {
        var remaining = source.Reverse().Where(e => !ReferenceEquals(e, element)).ToList();
        var rebuilt = new Stack<UIElement>();
        foreach (var item in remaining) rebuilt.Push(item);
        return rebuilt;
    }

    private void UpdateCursorForPoint(Point pt)
    {
        if (_phase is OverlayPhase.Hovering or OverlayPhase.DraggingNew)
        {
            CanvasHitLayer.Cursor = Cursors.Cross;
            return;
        }

        if (_phase == OverlayPhase.Selected)
        {
            var annotationHandle = HitTestAnnotationHandle(pt);
            if (annotationHandle != ResizeHandle.None)
            {
                CanvasHitLayer.Cursor = CursorForResizeHandle(annotationHandle);
                return;
            }

            var handle = HitTestResizeHandle(pt, _selectionRect);
            if (handle != ResizeHandle.None)
            {
                CanvasHitLayer.Cursor = CursorForResizeHandle(handle);
                return;
            }

            if (_selectionRect.Contains(pt))
            {
                if (_selectedAnnotation is not null
                    && AnnotationTransform.GetBounds(_selectedAnnotation) is { } selectedBounds
                    && selectedBounds.Contains(pt))
                {
                    CanvasHitLayer.Cursor = Cursors.SizeAll;
                    return;
                }
                if (_activeTool == "text")
                {
                    CanvasHitLayer.Cursor = Cursors.IBeam;
                    return;
                }
                CanvasHitLayer.Cursor = _activeTool is null ? Cursors.SizeAll : Cursors.Cross;
                return;
            }
        }

        CanvasHitLayer.Cursor = Cursors.Cross;
    }

    // MARK: - Mouse Interaction

    private void CanvasHitLayer_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        CommitInlineTextIfActive();
        var pt = e.GetPosition(RootGrid);
        _cursorPt = pt;

        if (_phase == OverlayPhase.Hovering)
        {
            if (_isRulerMode)
            {
                _rulerStart = pt;
                _rulerEnd = pt;
                _isDraggingRuler = true;
                CanvasHitLayer.CaptureMouse();
                RenderOverlayState();
                return;
            }
            _pendingClickPt = pt;
            _pendingClickSnap = FindSnapCandidateAt(pt);
            _dragAnchor = pt;
            CanvasHitLayer.CaptureMouse();
            return;
        }

        if (_phase == OverlayPhase.Selected)
        {
            var annotationHandle = HitTestAnnotationHandle(pt);
            if (annotationHandle != ResizeHandle.None)
            {
                BeginResizingAnnotation(annotationHandle, pt);
                return;
            }

            var handle = HitTestResizeHandle(pt, _selectionRect);
            if (handle != ResizeHandle.None)
            {
                ClearAnnotationSelection();
                _activeHandle = handle;
                _initialMoveRect = _selectionRect;
                _dragAnchor = pt;
                _phase = OverlayPhase.ResizingSelection;
                CanvasHitLayer.CaptureMouse();
                RenderOverlayState();
                return;
            }

            if (_selectionRect.Contains(pt))
            {
                // Double-clicking an existing text annotation re-opens it for in-place editing
                if (e.ClickCount == 2 && HitTestTextAnnotationAt(pt) is { } existingText)
                {
                    BeginEditingTextAnnotation(existingText);
                    return;
                }

                if (_selectedAnnotation is not null
                    && AnnotationTransform.GetBounds(_selectedAnnotation) is { } selectedBounds
                    && selectedBounds.Contains(pt))
                {
                    BeginMovingAnnotation(pt);
                    return;
                }

                if (_activeTool == "text")
                {
                    PlaceInlineTextInput(pt);
                    return;
                }
                if (_activeTool == "step")
                {
                    PlaceStepBadge(pt);
                    return;
                }

                if (_activeTool is not null)
                {
                    BeginDrawingAnnotation(pt);
                    return;
                }

                if (HitTestAnnotationAt(pt) is { } hitAnnotation)
                {
                    SetSelectedAnnotation(hitAnnotation);
                    BeginMovingAnnotation(pt);
                    return;
                }

                // Double-click inside selection (no annotation hit) -> instant Copy & Done
                if (e.ClickCount == 2)
                {
                    PerformCopy();
                    return;
                }

                // Move entire selection
                _initialMoveRect = _selectionRect;
                _dragAnchor = pt;
                _phase = OverlayPhase.MovingSelection;
                CanvasHitLayer.CaptureMouse();
                RenderOverlayState();
                return;
            }

            // Clicking outside selection starts a new selection (clear old annotations)
            ClearAllAnnotations();
            _activeTool = null;
            _dragAnchor = pt;
            _selectionRect = new Rect(pt, new System.Windows.Size(0, 0));
            _phase = OverlayPhase.DraggingNew;
            CanvasHitLayer.CaptureMouse();
            RenderOverlayState();
        }
    }

    private void CanvasHitLayer_MouseMove(object sender, MouseEventArgs e)
    {
        var pt = e.GetPosition(RootGrid);
        _cursorPt = pt;

        if (_phase == OverlayPhase.Hovering && _isRulerMode && _isDraggingRuler && _rulerStart is { } rStart)
        {
            var clamped = ClampToBounds(pt);
            bool shiftHeld = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;
            _rulerEnd = shiftHeld ? SnapLineAngle(rStart, clamped, new Rect(0, 0, Math.Max(1, ActualWidth), Math.Max(1, ActualHeight))) : clamped;
            RenderOverlayState();
            return;
        }

        // Detect drag threshold from initial hover click (distinguish window-snap click vs freeform drag)
        if (_phase == OverlayPhase.Hovering && _pendingClickPt.HasValue && e.LeftButton == MouseButtonState.Pressed)
        {
            var d = pt - _pendingClickPt.Value;
            if (Math.Abs(d.X) >= 4 || Math.Abs(d.Y) >= 4)
            {
                _pendingClickPt = null;
                _pendingClickSnap = null;
                _phase = OverlayPhase.DraggingNew;
                _selectionRect = MakeNormalizedRect(_dragAnchor, pt);
                RenderOverlayState();
                return;
            }
        }

        switch (_phase)
        {
            case OverlayPhase.Hovering:
                _hoveredSnap = FindSnapCandidateAt(pt);
                RenderOverlayState();
                break;

            case OverlayPhase.DraggingNew:
                _selectionRect = MakeNormalizedRect(_dragAnchor, ClampToBounds(pt));
                RenderOverlayState();
                break;

            case OverlayPhase.MovingSelection:
                var delta = pt - _dragAnchor;
                double maxW = Math.Max(1, ActualWidth);
                double maxH = Math.Max(1, ActualHeight);
                double nx = Math.Clamp(_initialMoveRect.X + delta.X, 0, Math.Max(0, maxW - _initialMoveRect.Width));
                double ny = Math.Clamp(_initialMoveRect.Y + delta.Y, 0, Math.Max(0, maxH - _initialMoveRect.Height));
                _selectionRect = new Rect(nx, ny, _initialMoveRect.Width, _initialMoveRect.Height);
                RenderOverlayState();
                break;

            case OverlayPhase.ResizingSelection:
                _selectionRect = ApplyResize(_initialMoveRect, _activeHandle, pt - _dragAnchor);
                RenderOverlayState();
                break;

            case OverlayPhase.DrawingAnnotation:
                UpdateDrawingAnnotation(ClampToSelection(pt));
                break;

            case OverlayPhase.MovingAnnotation:
                UpdateMovingAnnotation(pt);
                break;

            case OverlayPhase.ResizingAnnotation:
                UpdateResizingAnnotation(pt);
                break;

            case OverlayPhase.Selected:
                UpdateCursorForPoint(pt);
                break;
        }
    }

    private void CanvasHitLayer_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (CanvasHitLayer.IsMouseCaptured)
        {
            CanvasHitLayer.ReleaseMouseCapture();
        }

        if (_phase == OverlayPhase.Hovering && _isRulerMode)
        {
            _isDraggingRuler = false;
            RenderOverlayState();
            return;
        }

        if (_phase == OverlayPhase.Hovering && _pendingClickPt.HasValue)
        {
            var snapped = _pendingClickSnap;
            _pendingClickPt = null;
            _pendingClickSnap = null;

            if (snapped is not null)
            {
                _selectionRect = SnapRectToDips(snapped);
                FinishSelectionTransition();
            }
            return;
        }

        switch (_phase)
        {
            case OverlayPhase.DraggingNew:
                if (_selectionRect.Width < 8 || _selectionRect.Height < 8)
                {
                    _selectionRect = Rect.Empty;
                    _phase = OverlayPhase.Hovering;
                    _hoveredSnap = FindSnapCandidateAt(_cursorPt);
                    RenderOverlayState();
                }
                else
                {
                    FinishSelectionTransition();
                }
                break;

            case OverlayPhase.MovingSelection:
            case OverlayPhase.ResizingSelection:
                ClearAnnotationSelection();
                if (_selectionRect != _cachedPrivacyRect) ClearPrivacyCache();
                _activeHandle = ResizeHandle.None;
                _phase = OverlayPhase.Selected;
                RenderOverlayState();
                break;

            case OverlayPhase.DrawingAnnotation:
                FinishDrawingAnnotation();
                break;

            case OverlayPhase.MovingAnnotation:
            case OverlayPhase.ResizingAnnotation:
                _annotationDragSnapshot = null;
                _annotationHandle = ResizeHandle.None;
                _phase = OverlayPhase.Selected;
                UpdateCursorForPoint(_cursorPt);
                UpdateAnnotationAdorner();
                break;
        }
    }

    private void FinishSelectionTransition()
    {
        if (_autoTranslateMode)
        {
            PerformTranslate();
            return;
        }
        _phase = OverlayPhase.Selected;
        RenderOverlayState();
        // Subtle breathing confirmation on the aurora selection border.
        PinMotion.Pulse(SelectionBorder, 0.55, PinMotion.Fast);
    }

    private void CanvasHitLayer_MouseRightButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_inlineTextBox is not null)
        {
            CancelInlineTextInput();
            return;
        }

        if (_phase == OverlayPhase.Selected)
        {
            if (_selectedAnnotation is not null)
            {
                ClearAnnotationSelection();
                return;
            }
            if (_activeTool is not null)
            {
                _activeTool = null;
                RenderOverlayState();
                return;
            }
            // Right-click in Selected state resets back to Hovering for quick re-selection
            ClearAllAnnotations();
            _selectionRect = Rect.Empty;
            _phase = OverlayPhase.Hovering;
            _hoveredSnap = FindSnapCandidateAt(_cursorPt);
            RenderOverlayState();
            return;
        }

        if (_phase == OverlayPhase.Hovering && _isRulerMode)
        {
            ToggleRulerMode(false);
            return;
        }

        CloseWithFade();
    }

    private Point ClampToBounds(Point pt) =>
        new(Math.Clamp(pt.X, 0, Math.Max(1, ActualWidth)), Math.Clamp(pt.Y, 0, Math.Max(1, ActualHeight)));

    private Point ClampToSelection(Point pt) =>
        new(Math.Clamp(pt.X, _selectionRect.Left, _selectionRect.Right), Math.Clamp(pt.Y, _selectionRect.Top, _selectionRect.Bottom));

    private static Rect MakeNormalizedRect(Point a, Point b) =>
        new(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Abs(b.X - a.X), Math.Abs(b.Y - a.Y));

    private Rect ApplyResize(Rect initial, ResizeHandle handle, Vector delta)
    {
        double minX = initial.Left;
        double minY = initial.Top;
        double maxX = initial.Right;
        double maxY = initial.Bottom;

        switch (handle)
        {
            case ResizeHandle.TopLeft: minX += delta.X; minY += delta.Y; break;
            case ResizeHandle.Top: minY += delta.Y; break;
            case ResizeHandle.TopRight: maxX += delta.X; minY += delta.Y; break;
            case ResizeHandle.Right: maxX += delta.X; break;
            case ResizeHandle.BottomRight: maxX += delta.X; maxY += delta.Y; break;
            case ResizeHandle.Bottom: maxY += delta.Y; break;
            case ResizeHandle.BottomLeft: minX += delta.X; maxY += delta.Y; break;
            case ResizeHandle.Left: minX += delta.X; break;
        }

        double maxW = Math.Max(1, ActualWidth);
        double maxH = Math.Max(1, ActualHeight);
        double x1 = Math.Clamp(Math.Min(minX, maxX), 0, maxW);
        double y1 = Math.Clamp(Math.Min(minY, maxY), 0, maxH);
        double x2 = Math.Clamp(Math.Max(minX, maxX), 0, maxW);
        double y2 = Math.Clamp(Math.Max(minY, maxY), 0, maxH);
        return new Rect(x1, y1, Math.Max(12, x2 - x1), Math.Max(12, y2 - y1));
    }

    // MARK: - Inline Annotation Drawing

    private void BeginDrawingAnnotation(Point pt)
    {
        _dragAnchor = pt;
        _phase = OverlayPhase.DrawingAnnotation;
        CanvasHitLayer.CaptureMouse();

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
                Canvas.SetLeft(rect, pt.X);
                Canvas.SetTop(rect, pt.Y);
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
                Canvas.SetLeft(ellipse, pt.X);
                Canvas.SetTop(ellipse, pt.Y);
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
                    X1 = pt.X,
                    Y1 = pt.Y,
                    X2 = pt.X,
                    Y2 = pt.Y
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
                poly.Points.Add(pt);
                AnnotationCanvas.Children.Add(poly);
                _activePolyline = poly;
                _activeElement = poly;
                break;

            case "highlighter":
                var hi = new Polyline
                {
                    Tag = "highlighter",
                    Stroke = brush,
                    Opacity = 0.38,
                    StrokeThickness = _strokeSize * 3.8,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    StrokeLineJoin = PenLineJoin.Round
                };
                hi.Points.Add(pt);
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
                StampMosaicAt(pt);
                break;

            case "spotlight":
                var spot = new Rectangle
                {
                    Tag = "spotlight",
                    Stroke = new SolidColorBrush(MediaColor.FromArgb(0xDC, 0xFF, 0xFF, 0xFF)),
                    StrokeThickness = 1.5,
                    Fill = System.Windows.Media.Brushes.Transparent,
                    RadiusX = 6,
                    RadiusY = 6
                };
                Canvas.SetLeft(spot, pt.X);
                Canvas.SetTop(spot, pt.Y);
                AnnotationCanvas.Children.Add(spot);
                _activeElement = spot;
                RebuildSpotlightVeil();
                break;
        }
    }

    private void UpdateDrawingAnnotation(Point pt)
    {
        if (_activeElement is null) return;
        bool shiftHeld = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;
        switch (_activeTool)
        {
            case "rect" when _activeElement is Rectangle rect:
                var r = MakeNormalizedRect(_dragAnchor, pt);
                Canvas.SetLeft(rect, r.X);
                Canvas.SetTop(rect, r.Y);
                rect.Width = r.Width;
                rect.Height = r.Height;
                break;

            case "ellipse" when _activeElement is Ellipse ellipse:
                var er = MakeConstrainedRect(_dragAnchor, pt, shiftHeld, _selectionRect);
                Canvas.SetLeft(ellipse, er.X);
                Canvas.SetTop(ellipse, er.Y);
                ellipse.Width = er.Width;
                ellipse.Height = er.Height;
                break;

            case "line" when _activeElement is Line line:
                var endPt = shiftHeld ? SnapLineAngle(_dragAnchor, pt, _selectionRect) : pt;
                line.X2 = endPt.X;
                line.Y2 = endPt.Y;
                break;

            case "arrow" when _activeElement is Path path:
                path.Data = AnnotationTransform.BuildArrowGeometry(_dragAnchor, pt, _strokeSize * 3.4);
                break;

            case "pen" when _activePolyline is not null:
            case "highlighter" when _activePolyline is not null:
                _activePolyline.Points.Add(pt);
                break;

            case "mosaic" when _activeMosaicGroup is not null:
                StampMosaicAt(pt);
                break;

            case "spotlight" when _activeElement is Rectangle spot:
                var sr = MakeNormalizedRect(_dragAnchor, pt);
                Canvas.SetLeft(spot, sr.X);
                Canvas.SetTop(spot, sr.Y);
                spot.Width = sr.Width;
                spot.Height = sr.Height;
                RebuildSpotlightVeil();
                break;
        }
    }

    private void FinishDrawingAnnotation()
    {
        var finished = _activeElement;
        if (finished is not null)
        {
            _undoStack.Push(finished);
            _redoStack.Clear();
            _selectedAnnotation = finished;
            _annotationDragSnapshot = null;
            _annotationHandle = ResizeHandle.None;
        }
        _activeElement = null;
        _activePolyline = null;
        _activeMosaicGroup = null;
        RebuildSpotlightVeil();
        _phase = OverlayPhase.Selected;
        RenderOverlayState();
    }

    private void PlaceStepBadge(Point pt)
    {
        int maxNum = 0;
        foreach (var child in AnnotationCanvas.Children)
        {
            if (child is Border { Tag: "step", Child: TextBlock tb } && int.TryParse(tb.Text, out int n))
            {
                maxNum = Math.Max(maxNum, n);
            }
        }
        int nextNum = maxNum + 1;
        double diameter = Math.Max(24.0, _strokeSize * 6.4);
        var badge = new Border
        {
            Tag = "step",
            Width = diameter,
            Height = diameter,
            CornerRadius = new CornerRadius(diameter / 2.0),
            Background = new SolidColorBrush(_activeColor),
            BorderBrush = System.Windows.Media.Brushes.White,
            BorderThickness = new Thickness(Math.Max(1.6, diameter * 0.075)),
            IsHitTestVisible = false,
            Child = new TextBlock
            {
                Text = nextNum.ToString(),
                Foreground = System.Windows.Media.Brushes.White,
                FontWeight = FontWeights.Bold,
                FontSize = Math.Max(11.0, diameter * 0.54),
                HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        Canvas.SetLeft(badge, pt.X - diameter / 2.0);
        Canvas.SetTop(badge, pt.Y - diameter / 2.0);
        AnnotationCanvas.Children.Add(badge);
        _undoStack.Push(badge);
        _redoStack.Clear();
        _selectedAnnotation = badge;
        _annotationDragSnapshot = null;
        _annotationHandle = ResizeHandle.None;
        UpdateToolButtonHighlight();
        UpdateAnnotationAdorner();
    }

    private void RebuildSpotlightVeil()
    {
        var spots = AnnotationCanvas.Children
            .OfType<Rectangle>()
            .Where(r => r.Tag as string == "spotlight" && r.Width >= 2 && r.Height >= 2)
            .ToList();

        if (spots.Count == 0 || _selectionRect.IsEmpty)
        {
            _spotlightVeilPath.Visibility = Visibility.Collapsed;
            AnnotationCanvas.Children.Remove(_spotlightVeilPath);
            return;
        }

        var group = new GeometryGroup { FillRule = FillRule.EvenOdd };
        group.Children.Add(new RectangleGeometry(_selectionRect));
        foreach (var s in spots)
        {
            double x = Canvas.GetLeft(s);
            double y = Canvas.GetTop(s);
            double radius = Math.Min(8.0, Math.Min(s.Width, s.Height) * 0.25);
            group.Children.Add(new RectangleGeometry(new Rect(x, y, s.Width, s.Height), radius, radius));
        }

        _spotlightVeilPath.Data = group;
        _spotlightVeilPath.Visibility = Visibility.Visible;
        Panel.SetZIndex(_spotlightVeilPath, -2);
        if (!AnnotationCanvas.Children.Contains(_spotlightVeilPath))
        {
            AnnotationCanvas.Children.Insert(0, _spotlightVeilPath);
        }
    }

    private static string FormatSampledColor(byte r, byte g, byte b, int formatIndex)
    {
        if (formatIndex == 1)
        {
            return $"rgb({r}, {g}, {b})";
        }
        if (formatIndex == 2)
        {
            double rf = r / 255.0, gf = g / 255.0, bf = b / 255.0;
            double maxC = Math.Max(rf, Math.Max(gf, bf));
            double minC = Math.Min(rf, Math.Min(gf, bf));
            double l = (maxC + minC) / 2.0;
            double d = maxC - minC;
            if (d < 1e-6)
            {
                return $"hsl(0, 0%, {(int)Math.Round(l * 100.0)}%)";
            }
            double s = l > 0.5 ? d / (2.0 - maxC - minC) : d / (maxC + minC);
            double h = maxC == rf
                ? (gf - bf) / d + (gf < bf ? 6.0 : 0.0)
                : maxC == gf
                    ? (bf - rf) / d + 2.0
                    : (rf - gf) / d + 4.0;
            h /= 6.0;
            return $"hsl({(int)Math.Round(h * 360.0) % 360}, {(int)Math.Round(s * 100.0)}%, {(int)Math.Round(l * 100.0)}%)";
        }
        return $"#{r:X2}{g:X2}{b:X2}";
    }

    private static Rect MakeConstrainedRect(Point start, Point end, bool square, Rect limit)
    {
        double dx = end.X - start.X;
        double dy = end.Y - start.Y;
        if (square)
        {
            double maxSideX = dx < 0 ? (start.X - limit.Left) : (limit.Right - start.X);
            double maxSideY = dy < 0 ? (start.Y - limit.Top) : (limit.Bottom - start.Y);
            double side = Math.Min(Math.Max(Math.Abs(dx), Math.Abs(dy)), Math.Max(0, Math.Min(maxSideX, maxSideY)));
            dx = dx < 0 ? -side : side;
            dy = dy < 0 ? -side : side;
        }
        var target = new Point(
            Math.Clamp(start.X + dx, limit.Left, limit.Right),
            Math.Clamp(start.Y + dy, limit.Top, limit.Bottom));
        return MakeNormalizedRect(start, target);
    }

    private static Point SnapLineAngle(Point start, Point end, Rect limit)
    {
        double dx = end.X - start.X;
        double dy = end.Y - start.Y;
        double len = Math.Sqrt(dx * dx + dy * dy);
        if (len < 1) return end;
        double angle = Math.Atan2(dy, dx);
        double snapped = Math.Round(angle / (Math.PI / 4.0)) * (Math.PI / 4.0);
        return new Point(
            Math.Clamp(start.X + Math.Cos(snapped) * len, limit.Left, limit.Right),
            Math.Clamp(start.Y + Math.Sin(snapped) * len, limit.Top, limit.Bottom));
    }

    private TextBlock? HitTestTextAnnotationAt(Point pt)
    {
        for (int i = AnnotationCanvas.Children.Count - 1; i >= 0; i--)
        {
            if (AnnotationCanvas.Children[i] is not TextBlock tb) continue;
            if (tb.Visibility != Visibility.Visible) continue;
            if (AnnotationTransform.GetBounds(tb) is { } b)
            {
                b.Inflate(4, 4);
                if (b.Contains(pt)) return tb;
            }
        }
        return null;
    }

    private void BeginEditingTextAnnotation(TextBlock existing)
    {
        CommitInlineTextIfActive();
        _isCancellingInlineText = false;
        _editingTextBlock = existing;
        existing.Visibility = Visibility.Collapsed;
        SetSelectedAnnotation(existing);
        AnnotationHandleCanvas.Children.Clear();

        double x = Canvas.GetLeft(existing);
        double y = Canvas.GetTop(existing);
        if (double.IsNaN(x)) x = _selectionRect.Left + 4;
        if (double.IsNaN(y)) y = _selectionRect.Top + 4;

        var fg = existing.Foreground as SolidColorBrush ?? new SolidColorBrush(_activeColor);
        var tb = new System.Windows.Controls.TextBox
        {
            MinWidth = 110,
            Text = existing.Text,
            FontSize = existing.FontSize,
            FontWeight = FontWeights.SemiBold,
            Foreground = fg,
            Background = new SolidColorBrush(MediaColor.FromArgb(0x99, 0x0F, 0x17, 0x2A)),
            BorderBrush = fg,
            BorderThickness = new Thickness(1.2),
            Padding = new Thickness(6, 3, 6, 3),
            AcceptsReturn = false
        };

        tb.PreviewKeyDown += (_, ke) =>
        {
            if (ke.Key == Key.Enter)
            {
                ke.Handled = true;
                CommitInlineTextIfActive();
            }
            else if (ke.Key == Key.Escape)
            {
                ke.Handled = true;
                CancelInlineTextInput();
            }
        };
        tb.LostFocus += (_, _) => CommitInlineTextIfActive();

        Canvas.SetLeft(tb, x);
        Canvas.SetTop(tb, y);
        _inlineTextBox = tb;
        InteractiveCanvas.Children.Add(tb);
        tb.Focus();
        tb.SelectAll();
    }

    private void PlaceInlineTextInput(Point pos)
    {
        CommitInlineTextIfActive();
        _isCancellingInlineText = false;
        _editingTextBlock = null;

        var tb = new System.Windows.Controls.TextBox
        {
            MinWidth = 110,
            FontSize = Math.Clamp(_strokeSize * 3.8, 14, 34),
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(_activeColor),
            Background = new SolidColorBrush(MediaColor.FromArgb(0x99, 0x0F, 0x17, 0x2A)),
            BorderBrush = new SolidColorBrush(_activeColor),
            BorderThickness = new Thickness(1.2),
            Padding = new Thickness(6, 3, 6, 3),
            AcceptsReturn = false
        };

        tb.PreviewKeyDown += (_, ke) =>
        {
            if (ke.Key == Key.Enter)
            {
                ke.Handled = true;
                CommitInlineTextIfActive();
            }
            else if (ke.Key == Key.Escape)
            {
                ke.Handled = true;
                CancelInlineTextInput();
            }
        };
        tb.LostFocus += (_, _) => CommitInlineTextIfActive();

        Canvas.SetLeft(tb, pos.X);
        Canvas.SetTop(tb, pos.Y);
        _inlineTextBox = tb;
        InteractiveCanvas.Children.Add(tb);
        tb.Focus();
    }

    private void CommitInlineTextIfActive()
    {
        if (_isCancellingInlineText || _inlineTextBox is null) return;
        var tb = _inlineTextBox;
        var editing = _editingTextBlock;
        double x = Canvas.GetLeft(tb);
        double y = Canvas.GetTop(tb);
        _inlineTextBox = null;
        _editingTextBlock = null;
        InteractiveCanvas.Children.Remove(tb);

        var text = tb.Text.Trim();
        if (editing is not null)
        {
            if (string.IsNullOrEmpty(text))
            {
                AnnotationCanvas.Children.Remove(editing);
                _undoStack = WithoutAnnotation(_undoStack, editing);
                _redoStack = WithoutAnnotation(_redoStack, editing);
                ClearAnnotationSelection();
            }
            else
            {
                editing.Text = text;
                editing.Foreground = tb.Foreground;
                editing.Visibility = Visibility.Visible;
                _selectedAnnotation = editing;
                _annotationDragSnapshot = null;
                _annotationHandle = ResizeHandle.None;
            }
            UpdateToolButtonHighlight();
            UpdateAnnotationAdorner();
            return;
        }

        if (string.IsNullOrEmpty(text)) return;

        var label = new TextBlock
        {
            Text = text,
            FontSize = tb.FontSize,
            FontWeight = FontWeights.SemiBold,
            Foreground = tb.Foreground
        };
        Canvas.SetLeft(label, x);
        Canvas.SetTop(label, y);
        AnnotationCanvas.Children.Add(label);
        _undoStack.Push(label);
        _redoStack.Clear();
        _selectedAnnotation = label;
        _annotationDragSnapshot = null;
        _annotationHandle = ResizeHandle.None;
        UpdateToolButtonHighlight();
        UpdateAnnotationAdorner();
    }

    private void CancelInlineTextInput()
    {
        if (_inlineTextBox is null) return;
        _isCancellingInlineText = true;
        InteractiveCanvas.Children.Remove(_inlineTextBox);
        _inlineTextBox = null;
        if (_editingTextBlock is not null)
        {
            _editingTextBlock.Visibility = Visibility.Visible;
            _selectedAnnotation = _editingTextBlock;
            _editingTextBlock = null;
            UpdateAnnotationAdorner();
        }
        _isCancellingInlineText = false;
    }

    private void StampMosaicAt(Point pt)
    {
        if (_activeMosaicGroup is null || _sourceBitmap is null || _imgWidth <= 0 || _imgHeight <= 0) return;

        double block = Math.Clamp(_strokeSize * 2.8, 8, 22);
        double gx = Math.Floor(pt.X / block) * block;
        double gy = Math.Floor(pt.Y / block) * block;

        int px = Math.Clamp((int)((gx + block / 2) / Math.Max(1, ActualWidth) * _imgWidth), 0, _imgWidth - 1);
        int py = Math.Clamp((int)((gy + block / 2) / Math.Max(1, ActualHeight) * _imgHeight), 0, _imgHeight - 1);
        _sourceBitmap.CopyPixels(new Int32Rect(px, py, 1, 1), _singlePixel, 4, 0);

        var color = MediaColor.FromRgb(_singlePixel[2], _singlePixel[1], _singlePixel[0]);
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

    private void ClearAllAnnotations()
    {
        CancelInlineTextInput();
        ClearAnnotationSelection();
        ClearPrivacyCache();
        _hidesPrivacyMasksInPreview = false;
        AnnotationCanvas.Children.Clear();
        _undoStack.Clear();
        _redoStack.Clear();
        _spotlightVeilPath.Visibility = Visibility.Collapsed;
        UpdateToolButtonHighlight();
    }

    // MARK: - Full-Resolution PNG Export & Direct Actions

    private Int32Rect? SelectionPixelBounds()
    {
        if (_sourceBitmap is null || _selectionRect.IsEmpty || _selectionRect.Width < 4 || _selectionRect.Height < 4)
            return null;

        double scaleX = _imgWidth / Math.Max(1, ActualWidth);
        double scaleY = _imgHeight / Math.Max(1, ActualHeight);
        int px = Math.Clamp((int)Math.Floor(_selectionRect.X * scaleX), 0, Math.Max(0, _imgWidth - 1));
        int py = Math.Clamp((int)Math.Floor(_selectionRect.Y * scaleY), 0, Math.Max(0, _imgHeight - 1));
        int pw = Math.Clamp((int)Math.Round(_selectionRect.Width * scaleX), 1, _imgWidth - px);
        int ph = Math.Clamp((int)Math.Round(_selectionRect.Height * scaleY), 1, _imgHeight - py);
        return pw >= 4 && ph >= 4 ? new Int32Rect(px, py, pw, ph) : null;
    }

    private (BitmapSource Bitmap, uint PixelW, uint PixelH)? RenderSelectionBitmap(
        bool allowBeautify = true, bool includeHiddenPrivacyMasks = true)
    {
        CommitInlineTextIfActive();
        if (_sourceBitmap is not { } source || SelectionPixelBounds() is not { } crop) return null;
        int pw = crop.Width;
        int ph = crop.Height;

        // Copy ONLY the cropped region into a standalone BitmapSource so we NEVER retain
        // a strong reference to the full-screen 4K _sourceBitmap (unlike CroppedBitmap!).
        int cropStride = pw * 4;
        var cropPixels = new byte[cropStride * ph];
        source.CopyPixels(crop, cropPixels, cropStride, 0);
        var cropped = BitmapSource.Create(pw, ph, 96, 96, PixelFormats.Bgr32, null, cropPixels, cropStride);
        cropped.Freeze();

        BitmapSource finalBitmap;

        if (AnnotationCanvas.Children.Count == 0)
        {
            finalBitmap = cropped;
        }
        else
        {
            var rtb = new RenderTargetBitmap(pw, ph, 96, 96, PixelFormats.Pbgra32);
            void RenderAnnotations()
            {
                var dv = new DrawingVisual();
                using (var dc = dv.RenderOpen())
                {
                    dc.DrawImage(cropped, new Rect(0, 0, pw, ph));
                    var vb = new VisualBrush(AnnotationCanvas)
                    {
                        ViewboxUnits = BrushMappingMode.Absolute,
                        Viewbox = _selectionRect,
                        Stretch = Stretch.Fill
                    };
                    dc.DrawRectangle(vb, null, new Rect(0, 0, pw, ph));
                }
                rtb.Render(dv);
            }
            RenderSelectionAnnotations(AnnotationCanvas.Children,
                includeHiddenPrivacyMasks && _hidesPrivacyMasksInPreview, RenderAnnotations);
            rtb.Freeze();
            finalBitmap = rtb;
        }

        if (allowBeautify && _beautifyEnabled)
        {
            finalBitmap = ApplyBeautifyFrame(finalBitmap, _beautifyPreset);
            pw = finalBitmap.PixelWidth;
            ph = finalBitmap.PixelHeight;
        }

        return (finalBitmap, (uint)pw, (uint)ph);
    }

    internal static void RenderSelectionAnnotations(
        UIElementCollection annotations, bool includeHiddenPrivacyMasks, Action render)
    {
        if (!includeHiddenPrivacyMasks)
        {
            render();
            return;
        }
        // The offscreen render is synchronous. Restore preview opacity before returning to the dispatcher.
        var hidden = annotations.OfType<Canvas>().Where(mask => mask.Tag is "privacy" && mask.Opacity == 0).ToArray();
        try
        {
            foreach (var mask in hidden) mask.Opacity = 1;
            render();
        }
        finally
        {
            foreach (var mask in hidden) mask.Opacity = 0;
        }
    }

    private static string BeautifyPresetLabel(BeautifyPreset preset) => preset switch
    {
        BeautifyPreset.Aurora => L10n.CaptureBeautifyPresetAurora,
        BeautifyPreset.AuroraDark => L10n.CaptureBeautifyPresetDark,
        BeautifyPreset.MinimalLight => L10n.CaptureBeautifyPresetMinimal,
        BeautifyPreset.Transparent => L10n.CaptureBeautifyPresetTransparent,
        _ => L10n.CaptureBeautifyPresetAurora
    };

    private static BitmapSource ApplyBeautifyFrame(BitmapSource source, BeautifyPreset preset)
    {
        int srcW = source.PixelWidth;
        int srcH = source.PixelHeight;
        int pad = (int)Math.Round(Math.Clamp(Math.Min(srcW, srcH) * 0.065, 24.0, 64.0));
        int outW = srcW + pad * 2;
        int outH = srcH + pad * 2;
        double radius = 14.0;

        var dv = new DrawingVisual();
        using (var dc = dv.RenderOpen())
        {
            var fullRect = new Rect(0, 0, outW, outH);
            switch (preset)
            {
                case BeautifyPreset.Aurora:
                    var bgGrad = new LinearGradientBrush(
                        new GradientStopCollection
                        {
                            new(MediaColor.FromRgb(0x29, 0x73, 0xFC), 0.0),
                            new(MediaColor.FromRgb(0x4F, 0x66, 0xF2), 0.52),
                            new(MediaColor.FromRgb(0x8B, 0x5C, 0xF6), 1.0)
                        },
                        new Point(0, 0),
                        new Point(1, 1));
                    dc.DrawRectangle(bgGrad, null, fullRect);
                    dc.DrawRectangle(new SolidColorBrush(MediaColor.FromArgb(0xBD, 0xFF, 0xFF, 0xFF)), null, fullRect);
                    break;

                case BeautifyPreset.AuroraDark:
                    var darkGrad = new LinearGradientBrush(
                        new GradientStopCollection
                        {
                            new(MediaColor.FromRgb(0x0F, 0x17, 0x2A), 0.0),
                            new(MediaColor.FromRgb(0x1E, 0x1B, 0x4B), 0.55),
                            new(MediaColor.FromRgb(0x31, 0x2E, 0x81), 1.0)
                        },
                        new Point(0, 0),
                        new Point(1, 1));
                    dc.DrawRectangle(darkGrad, null, fullRect);
                    break;

                case BeautifyPreset.MinimalLight:
                    var minGrad = new LinearGradientBrush(
                        new GradientStopCollection
                        {
                            new(MediaColor.FromRgb(0xF8, 0xFA, 0xFC), 0.0),
                            new(MediaColor.FromRgb(0xED, 0xF1, 0xF6), 1.0)
                        },
                        new Point(0, 0),
                        new Point(1, 1));
                    dc.DrawRectangle(minGrad, null, fullRect);
                    break;

                case BeautifyPreset.Transparent:
                    break;
            }

            var imgRect = new Rect(pad, pad, srcW, srcH);
            // Soft layered shadow under rounded screenshot card
            int shadowBase = preset == BeautifyPreset.AuroraDark ? 42 : 22;
            for (int i = 3; i >= 1; i--)
            {
                var shadowRect = new Rect(pad - i * 2, pad + i * 3, srcW + i * 4, srcH + i * 4);
                dc.DrawRoundedRectangle(
                    new SolidColorBrush(MediaColor.FromArgb((byte)(shadowBase / i), 0x00, 0x00, 0x00)),
                    null,
                    shadowRect,
                    radius + i * 2,
                    radius + i * 2);
            }

            var clip = new RectangleGeometry(imgRect, radius, radius);
            dc.PushClip(clip);
            dc.DrawImage(source, imgRect);
            dc.Pop();

            MediaColor borderColor = preset switch
            {
                BeautifyPreset.AuroraDark => MediaColor.FromArgb(0x3D, 0xFF, 0xFF, 0xFF),
                BeautifyPreset.MinimalLight => MediaColor.FromArgb(0x14, 0x00, 0x00, 0x00),
                BeautifyPreset.Transparent => MediaColor.FromArgb(0x61, 0xFF, 0xFF, 0xFF),
                _ => MediaColor.FromArgb(0xA6, 0xFF, 0xFF, 0xFF)
            };
            dc.DrawRoundedRectangle(
                null,
                new System.Windows.Media.Pen(new SolidColorBrush(borderColor), 1.2),
                imgRect,
                radius,
                radius);
        }

        var rtb = new RenderTargetBitmap(outW, outH, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(dv);
        rtb.Freeze();
        return rtb;
    }

    private (string Path, uint PixelW, uint PixelH)? ExportSelectionPng(bool allowBeautify = true)
    {
        var rendered = RenderSelectionBitmap(allowBeautify);
        if (rendered is not { } res) return null;

        return (WriteSelectionPng(res.Bitmap), res.PixelW, res.PixelH);
    }

    private static string WriteSelectionPng(BitmapSource bitmap)
    {
        var outPath = System.IO.Path.Combine(
            System.IO.Path.GetTempPath(),
            $"pinclip_capture_{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}_{Guid.NewGuid().ToString("N")[..6]}.png");

        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        try
        {
            using var fs = File.Create(outPath);
            encoder.Save(fs);
        }
        catch
        {
            Win32Interop.TryDeleteFile(outPath);
            throw;
        }
        return outPath;
    }

    private void PlayConfirmFlashThen(Action finishAction)
    {
        if (_isClosing) return;
        _isClosing = true;

        if (PinMotion.IsOff || _selectionRect.IsEmpty)
        {
            finishAction();
            return;
        }

        Canvas.SetLeft(FlashOverlay, _selectionRect.X);
        Canvas.SetTop(FlashOverlay, _selectionRect.Y);
        FlashOverlay.Width = _selectionRect.Width;
        FlashOverlay.Height = _selectionRect.Height;
        FlashOverlay.Visibility = Visibility.Visible;
        FlashOverlay.Opacity = 0.0;

        var flash = new DoubleAnimation(0.45, 0.0, new Duration(TimeSpan.FromMilliseconds(60)))
        {
            FillBehavior = FillBehavior.Stop
        };
        flash.Completed += (_, _) =>
        {
            FlashOverlay.Visibility = Visibility.Collapsed;
            finishAction();
        };
        FlashOverlay.BeginAnimation(OpacityProperty, flash);
    }

    private void CloseWithFade()
    {
        if (_isClosing) return;
        _isClosing = true;

        if (PinMotion.IsOff)
        {
            Close();
            return;
        }

        PinMotion.FadeOut(HudCanvas, PinMotion.Fast, PinMotion.Exit());
        PinMotion.FadeOut(InteractiveCanvas, PinMotion.Fast, PinMotion.Exit());
        PinMotion.FadeOut(ScrimPath, PinMotion.Fast, PinMotion.Exit(), Close);
    }

    private bool CanExportSelection => !_isClosing && !_privacyBusy;

    private void NotifySelectionCommitted()
    {
        if (!_selectionRect.IsEmpty && _selectionRect.Width >= 8 && _selectionRect.Height >= 8)
        {
            SelectionCommitted?.Invoke(_selectionRect);
        }
    }

    private void PerformCopy()
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var rendered = RenderSelectionBitmap(includeHiddenPrivacyMasks: false);
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (rendered is { } res)
            {
                if (Win32Interop.TrySetClipboardImage(res.Bitmap))
                {
                    CopyCompleted?.Invoke(string.Empty);
                }
            }
        });
    }

    private void PerformSave()
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var exported = ExportSelectionPng();
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                try
                {
                    var savedPath = _core.SaveImageFileToDesktop(res.Path);
                    SaveCompleted?.Invoke(savedPath);
                }
                catch
                {
                    // Avoid unhandled UI crash on disk write failure.
                }
                finally
                {
                    Win32Interop.TryDeleteFile(res.Path);
                }
            }
        });
    }

    private void PerformPin()
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var exported = ExportSelectionPng();
        double dispW = _selectionRect.Width;
        double dispH = _selectionRect.Height;
        var originScreenRect = new Rect(Left + _selectionRect.X, Top + _selectionRect.Y, dispW, dispH);
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                PinRequested?.Invoke(res.Path, dispW, dispH, true, originScreenRect);
            }
        });
    }

    private void PerformOcr()
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var exported = ExportSelectionPng(allowBeautify: false);
        double dispW = _selectionRect.Width;
        double dispH = _selectionRect.Height;
        var originScreenRect = new Rect(Left + _selectionRect.X, Top + _selectionRect.Y, dispW, dispH);
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                OcrRequested?.Invoke(res.Path, dispW, dispH, true, originScreenRect);
            }
        });
    }

    private void PerformOcrTable(bool markdown)
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var exported = ExportSelectionPng(allowBeautify: false);
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                TableOcrRequested?.Invoke(res.Path, markdown);
            }
        });
    }

    private void OcrBtn_RightClick(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        var menu = new ContextMenu();
        var tsv = new MenuItem { Header = L10n.PinCopyTableTsv };
        tsv.Click += (_, _) => PerformOcrTable(markdown: false);
        var md = new MenuItem { Header = L10n.PinCopyTableMd };
        md.Click += (_, _) => PerformOcrTable(markdown: true);
        menu.Items.Add(tsv);
        menu.Items.Add(md);
        menu.PlacementTarget = OcrBtn;
        menu.IsOpen = true;
    }

    private void PerformQrScan()
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var exported = ExportSelectionPng(allowBeautify: false);
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                QrScanRequested?.Invoke(res.Path);
            }
        });
    }

    private void PerformTranslate()
    {
        if (!CanExportSelection) return;
        NotifySelectionCommitted();
        var exported = ExportSelectionPng(allowBeautify: false);
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                TranslateRequested?.Invoke(res.Path, res.PixelW, res.PixelH, true);
            }
        });
    }

    private void PerformRecord()
    {
        if (_isClosing || _selectionRect.IsEmpty || _selectionRect.Width < 16 || _selectionRect.Height < 16)
        {
            return;
        }
        double scaleX = _imgWidth / Math.Max(1.0, ActualWidth);
        double scaleY = _imgHeight / Math.Max(1.0, ActualHeight);
        int localPxX = Math.Clamp((int)Math.Floor(_selectionRect.X * scaleX), 0, Math.Max(0, _imgWidth - 16));
        int localPxY = Math.Clamp((int)Math.Floor(_selectionRect.Y * scaleY), 0, Math.Max(0, _imgHeight - 16));
        uint pxW = (uint)Math.Clamp((int)Math.Round(_selectionRect.Width * scaleX), 16, _imgWidth - localPxX);
        uint pxH = (uint)Math.Clamp((int)Math.Round(_selectionRect.Height * scaleY), 16, _imgHeight - localPxY);
        int screenPxX = _capX + localPxX;
        int screenPxY = _capY + localPxY;
        var dipRect = _selectionRect;
        int capX = _capX, capY = _capY, capW = _capWidth, capH = _capHeight;

        _isClosing = true;
        NotifySelectionCommitted();
        Close();
        RecordRequested?.Invoke(screenPxX, screenPxY, pxW, pxH, dipRect, capX, capY, capW, capH);
    }

    internal static bool BlocksScrollCapture(bool scanning, UIElementCollection annotations) =>
        scanning || annotations.OfType<FrameworkElement>().Any(el =>
            el.Tag is "privacy" || AnnotationTransform.IsMosaicCanvas(el));

    private void PerformScrollCapture()
    {
        if (_isClosing || _selectionRect.IsEmpty || _selectionRect.Width < 48 || _selectionRect.Height < 48)
        {
            return;
        }
        if (BlocksScrollCapture(_privacyBusy, AnnotationCanvas.Children))
        {
            ShowPrivacyToast(L10n.ScrollPrivacyBlocked);
            return;
        }
        double scaleX = _imgWidth / Math.Max(1.0, ActualWidth);
        double scaleY = _imgHeight / Math.Max(1.0, ActualHeight);
        int localPxX = Math.Clamp((int)Math.Floor(_selectionRect.X * scaleX), 0, Math.Max(0, _imgWidth - 48));
        int localPxY = Math.Clamp((int)Math.Floor(_selectionRect.Y * scaleY), 0, Math.Max(0, _imgHeight - 48));
        uint pxW = (uint)Math.Clamp((int)Math.Round(_selectionRect.Width * scaleX), 48, _imgWidth - localPxX);
        uint pxH = (uint)Math.Clamp((int)Math.Round(_selectionRect.Height * scaleY), 48, _imgHeight - localPxY);
        int screenPxX = _capX + localPxX;
        int screenPxY = _capY + localPxY;
        var dipRect = _selectionRect;
        int capX = _capX, capY = _capY, capW = _capWidth, capH = _capHeight;

        _isClosing = true;
        NotifySelectionCommitted();
        Close();
        ScrollRequested?.Invoke(screenPxX, screenPxY, pxW, pxH, dipRect, capX, capY, capW, capH);
    }

    // MARK: - Privacy Redaction (Local OCR + Sensitive Pattern Detection + Instant Toggle)

    private bool HasActivePrivacyMasks =>
        AnnotationCanvas.Children.OfType<FrameworkElement>().Any(el => el.Tag as string == "privacy");

    private void ClearPrivacyCache()
    {
        if (_privacySelectionId is { } id)
        {
            try { _core.EndPrivacySelection(id); }
            catch (ObjectDisposedException) { }
            catch (InvalidOperationException ex) { System.Diagnostics.Debug.WriteLine(ex.Message); }
        }
        _privacySelectionId = null;
        _cachedPrivacyRect = Rect.Empty;
        if (_privacyBusy)
        {
            FinishPrivacyScan();
            _privacyToastTimer.Stop();
            PrivacyToast.Visibility = Visibility.Collapsed;
        }
    }

    private void FinishPrivacyScan()
    {
        _privacyBusy = false;
        if (!_isClosing) PrivacyBtn.IsEnabled = true;
    }

    private void ShowPrivacyToast(string text, bool autoHide = true)
    {
        PrivacyToastText.Text = text;
        PrivacyToast.Visibility = Visibility.Visible;
        PrivacyToast.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        double toastWidth = PrivacyToast.DesiredSize.Width;
        Canvas.SetLeft(PrivacyToast, Math.Max(8, (Math.Max(1, ActualWidth) - toastWidth) / 2));
        Canvas.SetTop(PrivacyToast, 20);
        PrivacyToast.Opacity = 1.0;
        _privacyToastTimer.Stop();
        if (autoHide) _privacyToastTimer.Start();
    }

    private void SetPrivacyPreviewHidden(bool hidden)
    {
        _hidesPrivacyMasksInPreview = hidden;
        foreach (var mask in AnnotationCanvas.Children.OfType<Canvas>().Where(mask => mask.Tag is "privacy"))
            mask.Opacity = hidden ? 0 : 1;
        if (hidden && _selectedAnnotation is Canvas { Tag: "privacy" }) ClearAnnotationSelection();
    }

    private void TogglePrivacyPreview()
    {
        SetPrivacyPreviewHidden(!_hidesPrivacyMasksInPreview);
        UpdateToolButtonHighlight();
        if (_hidesPrivacyMasksInPreview)
        {
            ShowPrivacyToast(L10n.CapturePrivacyHidden);
        }
        else
        {
            int count = AnnotationCanvas.Children.OfType<Canvas>().Count(mask => mask.Tag is "privacy");
            ShowPrivacyToast($"{L10n.CapturePrivacyDonePrefix}{count}{L10n.CapturePrivacyDoneSuffix}");
        }
    }

    private void RemoveActivePrivacyMasks()
    {
        var active = AnnotationCanvas.Children
            .OfType<FrameworkElement>()
            .Where(el => el.Tag as string == "privacy")
            .Cast<UIElement>()
            .ToList();
        foreach (var el in active)
        {
            AnnotationCanvas.Children.Remove(el);
            _undoStack = WithoutAnnotation(_undoStack, el);
        }
    }

    private void PrivacyBtn_RightClick(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        if (_privacyBusy || _isClosing || _phase != OverlayPhase.Selected || _selectionRect.IsEmpty) return;

        bool includeAvatarsDefault = true;
        try { includeAvatarsDefault = _core.GetAppSettings().PrivacyRedactAvatars; } catch { }

        var menu = new ContextMenu();

        var allItem = new MenuItem { Header = L10n.CapturePrivacyMenuAll };
        allItem.Click += (_, _) => _ = PerformPrivacyRedactAsync(includeText: true, includeAvatars: true, replaceMasks: true);
        menu.Items.Add(allItem);

        var textOnlyItem = new MenuItem { Header = L10n.CapturePrivacyMenuTextOnly };
        textOnlyItem.Click += (_, _) => _ = PerformPrivacyRedactAsync(includeText: true, includeAvatars: false, replaceMasks: true);
        menu.Items.Add(textOnlyItem);

        var avatarsOnlyItem = new MenuItem { Header = L10n.CapturePrivacyMenuAvatarsOnly };
        avatarsOnlyItem.Click += (_, _) => _ = PerformPrivacyRedactAsync(includeText: false, includeAvatars: true, replaceMasks: true);
        menu.Items.Add(avatarsOnlyItem);

        menu.Items.Add(new Separator());

        var toggleDefault = new MenuItem
        {
            Header = L10n.CapturePrivacyMenuIncludeAvatars,
            IsCheckable = true,
            IsChecked = includeAvatarsDefault,
        };
        toggleDefault.Click += (_, _) =>
        {
            bool next = toggleDefault.IsChecked;
            try { _core.SetPrivacyRedactAvatars(next); }
            catch
            {
                ShowPrivacyToast(L10n.CapturePrivacyFailed);
                return;
            }
            if (HasActivePrivacyMasks)
            {
                _ = PerformPrivacyRedactAsync(includeText: true, includeAvatars: next, replaceMasks: true);
            }
        };
        menu.Items.Add(toggleDefault);

        var solidMasks = new MenuItem
        {
            Header = L10n.CapturePrivacyMenuSolid,
            IsCheckable = true,
            IsChecked = _solidPrivacyMasks,
        };
        solidMasks.Click += (_, _) => ChangePrivacyMaskStyle(solidMasks.IsChecked);
        menu.Items.Add(solidMasks);

        menu.PlacementTarget = PrivacyBtn;
        menu.IsOpen = true;
    }

    private void ChangePrivacyMaskStyle(bool solid)
    {
        var current = AnnotationCanvas.Children.OfType<Canvas>()
            .Concat(_redoStack.OfType<Canvas>())
            .Where(canvas => canvas.Tag is "privacy")
            .Distinct();
        var replacements = new List<(Canvas Original, Canvas Replacement)>();
        foreach (var canvas in current)
        {
            if (AnnotationTransform.GetBounds(canvas) is not { } bounds ||
                BuildPrivacyMask(bounds, solid) is not { } replacement) return;
            replacements.Add((canvas, replacement));
        }

        foreach (var (original, replacement) in replacements)
        {
            var cells = replacement.Children.Cast<UIElement>().ToList();
            replacement.Children.Clear();
            original.Children.Clear();
            Panel.SetZIndex(original, Panel.GetZIndex(replacement));
            foreach (var cell in cells) original.Children.Add(cell);
        }
        _solidPrivacyMasks = solid;
        UpdateAnnotationAdorner();
    }

    private async Task PerformPrivacyRedactAsync(bool includeText = true, bool? includeAvatars = null, bool replaceMasks = false)
    {
        if (_privacyBusy || _isClosing || _phase != OverlayPhase.Selected || _selectionRect.IsEmpty) return;

        if (_cachedPrivacyRect != _selectionRect) ClearPrivacyCache();
        if (!replaceMasks && HasActivePrivacyMasks)
        {
            TogglePrivacyPreview();
            return;
        }

#if DEBUG
        var started = System.Diagnostics.Stopwatch.StartNew();
#endif
        CommitInlineTextIfActive();
        if (_sourceBitmap is not { IsFrozen: true } source || SelectionPixelBounds() is not { } crop)
        {
            ShowPrivacyToast(L10n.CapturePrivacyFailed);
            return;
        }

        ulong selectionId;
        bool avatars;
        try
        {
            avatars = includeAvatars ?? _core.GetAppSettings().PrivacyRedactAvatars;
            selectionId = _privacySelectionId ?? _core.BeginPrivacySelection();
        }
        catch
        {
            ShowPrivacyToast(L10n.CapturePrivacyFailed);
            return;
        }

        var targetRect = _selectionRect;
        _privacySelectionId = selectionId;
        _cachedPrivacyRect = targetRect;
        _privacyBusy = true;
        PrivacyBtn.IsEnabled = false;
        ShowPrivacyToast(L10n.CapturePrivacyScanning, autoHide: false);
#if DEBUG
        long setupAndQueueMs = 0;
        long cacheRequestMs = 0;
        long? pixelPreparationMs = null;
        long? scanMs = null;
#endif
        var core = _core;
        try
        {
            var result = await Task.Run(() =>
            {
#if DEBUG
                setupAndQueueMs = started.ElapsedMilliseconds;
                var stage = System.Diagnostics.Stopwatch.StartNew();
#endif
                var cached = core.ScanPrivacySelection(selectionId, includeText, avatars);
#if DEBUG
                cacheRequestMs = stage.ElapsedMilliseconds;
#endif
                if (!cached.NeedsPixels) return cached;

#if DEBUG
                stage.Restart();
#endif
                int stride = checked(crop.Width * 4);
                var pixels = new byte[checked(stride * crop.Height)];
                source.CopyPixels(crop, pixels, stride, 0);
#if DEBUG
                pixelPreparationMs = stage.ElapsedMilliseconds;
                stage.Restart();
#endif
                var scan = core.ScanPrivacySelection(selectionId, includeText, avatars, pixels, (uint)crop.Width, (uint)crop.Height);
#if DEBUG
                scanMs = stage.ElapsedMilliseconds;
#endif
                return scan;
            });
            if (_isClosing || _privacySelectionId != selectionId) return;
            if (_phase != OverlayPhase.Selected || _selectionRect != targetRect)
            {
                _privacyToastTimer.Stop();
                PrivacyToast.Visibility = Visibility.Collapsed;
                return;
            }
            if (result.NeedsPixels)
            {
                ShowPrivacyToast(L10n.CapturePrivacyFailed);
                return;
            }
#if DEBUG
            var apply = System.Diagnostics.Stopwatch.StartNew();
#endif
            ApplyPrivacyScan(result, replaceMasks);
#if DEBUG
            System.Diagnostics.Debug.WriteLine(
                $"[privacy-ui] selection={selectionId} setup_and_queue_ms={setupAndQueueMs} cache_request_ms={cacheRequestMs} "
                + $"pixels_ms={pixelPreparationMs?.ToString() ?? "-"} scan_ms={scanMs?.ToString() ?? "-"} "
                + $"apply_ms={apply.ElapsedMilliseconds} total_ms={started.ElapsedMilliseconds}");
#endif
        }
        catch
        {
            if (!_isClosing && _privacySelectionId == selectionId)
                ShowPrivacyToast(L10n.CapturePrivacyFailed);
        }
        finally
        {
            if (_privacySelectionId == selectionId) FinishPrivacyScan();
        }
    }

    private void ApplyPrivacyScan(PrivacyScanResult result, bool replace)
    {
        int masked = ApplyPrivacyRegions(result.Regions,
            replacingExisting: replace && !result.HasFailure && result.Faces != PrivacyDetectorStatus.Unavailable);
        string? warning = result switch
        {
            { Ocr: PrivacyDetectorStatus.Failed, Faces: not PrivacyDetectorStatus.Completed, Regions.Count: 0 }
                => L10n.CapturePrivacyFailed,
            { HasFailure: true } => L10n.CapturePrivacyPartial,
            { Faces: PrivacyDetectorStatus.Unavailable } => L10n.CapturePrivacyFacesUnavailable,
            { Ner: PrivacyDetectorStatus.Unavailable } => L10n.CapturePrivacyNerUnavailable,
            _ => null,
        };
        if (masked > 0)
        {
            string done = $"{L10n.CapturePrivacyDonePrefix}{masked}{L10n.CapturePrivacyDoneSuffix}";
            ShowPrivacyToast(warning is null ? done : $"{done} · {warning}");
        }
        else
        {
            ShowPrivacyToast(warning ?? L10n.CapturePrivacyNone);
        }
    }

    private int ApplyPrivacyRegions(List<PrivacyRegion> regions, bool replacingExisting = false)
    {
        if (_sourceBitmap is null || _selectionRect.IsEmpty) return 0;
        var masks = new List<Canvas>();
        foreach (var region in regions)
        {
            var raw = new Rect(
                _selectionRect.X + region.X * _selectionRect.Width,
                _selectionRect.Y + region.Y * _selectionRect.Height,
                Math.Max(2, region.Width * _selectionRect.Width),
                Math.Max(2, region.Height * _selectionRect.Height));
            var rect = Rect.Intersect(raw, _selectionRect);
            if (rect.IsEmpty || rect.Width < 2 || rect.Height < 2) continue;
            if (!replacingExisting && IsRegionAlreadyMasked(rect)) continue;
            var group = BuildPrivacyMask(rect, _solidPrivacyMasks);
            if (group is null) continue;
            masks.Add(group);
        }
        if (masks.Count == 0) return 0;

        if (replacingExisting) RemoveActivePrivacyMasks();
        foreach (var group in masks)
        {
            AnnotationCanvas.Children.Add(group);
            _undoStack.Push(group);
        }
        if (_hidesPrivacyMasksInPreview) SetPrivacyPreviewHidden(false);
        _redoStack.Clear();
        ClearAnnotationSelection();
        UpdateToolButtonHighlight();
        UpdateAnnotationAdorner();
        return masks.Count;
    }

    private bool IsRegionAlreadyMasked(Rect region) =>
        AnnotationCanvas.Children.OfType<Canvas>().Any(mask =>
            mask.Tag is "privacy" && AnnotationTransform.GetBounds(mask) is { } bounds && bounds.Contains(region));

    private Canvas? BuildPrivacyMask(Rect rect, bool solid)
    {
        if (_sourceBitmap is null || _imgWidth <= 0 || _imgHeight <= 0) return null;
        double scaleX = _imgWidth / Math.Max(1.0, ActualWidth);
        double scaleY = _imgHeight / Math.Max(1.0, ActualHeight);
        double block = Math.Clamp(Math.Min(rect.Width, rect.Height) / 3.0, 6.0, 12.0);
        var group = new Canvas { Tag = "privacy", IsHitTestVisible = false };
        if (solid)
        {
            if (TryFindResource("PinCapturePrivacymaskBrush") is not Brush fill) return null;
            var mask = new Rectangle { Width = rect.Width, Height = rect.Height, Fill = fill };
            RenderOptions.SetEdgeMode(mask, EdgeMode.Aliased);
            Panel.SetZIndex(group, 1);
            Canvas.SetLeft(mask, rect.Left);
            Canvas.SetTop(mask, rect.Top);
            group.Children.Add(mask);
            return group;
        }

        for (double y = rect.Top; y < rect.Bottom - 0.01; y += block)
        {
            double cellH = Math.Min(block, rect.Bottom - y);
            for (double x = rect.Left; x < rect.Right - 0.01; x += block)
            {
                double cellW = Math.Min(block, rect.Right - x);
                int px = Math.Clamp((int)((x + cellW / 2) * scaleX), 0, _imgWidth - 1);
                int py = Math.Clamp((int)((y + cellH / 2) * scaleY), 0, _imgHeight - 1);
                _sourceBitmap.CopyPixels(new Int32Rect(px, py, 1, 1), _singlePixel, 4, 0);
                var color = MediaColor.FromRgb(_singlePixel[2], _singlePixel[1], _singlePixel[0]);
                var brush = new SolidColorBrush(color);
                brush.Freeze();
                var cell = new Rectangle
                {
                    Width = Math.Min(rect.Right - x, cellW + 0.5),
                    Height = Math.Min(rect.Bottom - y, cellH + 0.5),
                    Fill = brush
                };
                Canvas.SetLeft(cell, x);
                Canvas.SetTop(cell, y);
                group.Children.Add(cell);
            }
        }
        return group.Children.Count > 0 ? group : null;
    }

    // MARK: - Toolbar Button Handlers

    private void ToolBtn_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.Button { Tag: string tool })
        {
            ToggleTool(tool);
        }
    }

    private void ToggleTool(string tool)
    {
        CommitInlineTextIfActive();
        if (_activeTool == tool)
        {
            _activeTool = null;
        }
        else
        {
            _activeTool = tool;
            ClearAnnotationSelection();
        }
        RenderOverlayState();
    }

    private void UndoBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_undoStack.Count == 0)
        {
            PinMotion.Shake(UndoBtn, 4.0);
            return;
        }
        var el = _undoStack.Pop();
        AnnotationCanvas.Children.Remove(el);
        _redoStack.Push(el);
        if (ReferenceEquals(el, _selectedAnnotation)) ClearAnnotationSelection();
        RebuildSpotlightVeil();
        UpdateToolButtonHighlight();
    }

    private void RedoBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_redoStack.Count == 0)
        {
            PinMotion.Shake(RedoBtn, 4.0);
            return;
        }
        var el = _redoStack.Pop();
        if (el is Canvas { Tag: "privacy" }) el.Opacity = _hidesPrivacyMasksInPreview ? 0 : 1;
        AnnotationCanvas.Children.Add(el);
        _undoStack.Push(el);
        RebuildSpotlightVeil();
        UpdateToolButtonHighlight();
    }

    private void BeautifyBtn_Click(object sender, RoutedEventArgs e)
    {
        _beautifyEnabled = !_beautifyEnabled;
        UpdateToolButtonHighlight();
        string msg = _beautifyEnabled
            ? $"{L10n.CaptureBeautifyOn} · {BeautifyPresetLabel(_beautifyPreset)}"
            : L10n.CaptureBeautifyOff;
        ShowPrivacyToast(msg);
    }

    private void CycleBeautifyPreset()
    {
        var all = Enum.GetValues<BeautifyPreset>();
        int nextIdx = (Array.IndexOf(all, _beautifyPreset) + 1) % all.Length;
        _beautifyPreset = all[nextIdx];
        _lastBeautifyPreset = _beautifyPreset;
        _beautifyEnabled = true;
        UpdateToolButtonHighlight();
        ShowPrivacyToast($"{L10n.CaptureBeautifyOn} · {BeautifyPresetLabel(_beautifyPreset)}");
    }

    private void BeautifyBtn_RightClick(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        var menu = new ContextMenu();
        foreach (var preset in Enum.GetValues<BeautifyPreset>())
        {
            var captured = preset;
            var item = new MenuItem
            {
                Header = BeautifyPresetLabel(captured),
                IsCheckable = true,
                IsChecked = _beautifyEnabled && _beautifyPreset == captured
            };
            item.Click += (_, _) =>
            {
                _beautifyPreset = captured;
                _lastBeautifyPreset = captured;
                _beautifyEnabled = true;
                UpdateToolButtonHighlight();
                ShowPrivacyToast($"{L10n.CaptureBeautifyOn} · {BeautifyPresetLabel(captured)}");
            };
            menu.Items.Add(item);
        }
        menu.PlacementTarget = BeautifyBtn;
        menu.IsOpen = true;
    }
    private void QrBtn_Click(object sender, RoutedEventArgs e) => PerformQrScan();
    private async void PrivacyBtn_Click(object sender, RoutedEventArgs e) => await PerformPrivacyRedactAsync();
    private void RecordBtn_Click(object sender, RoutedEventArgs e) => PerformRecord();
    private void ScrollBtn_Click(object sender, RoutedEventArgs e) => PerformScrollCapture();
    private void PinBtn_Click(object sender, RoutedEventArgs e) => PerformPin();
    private void OcrBtn_Click(object sender, RoutedEventArgs e) => PerformOcr();
    private void TranslateBtn_Click(object sender, RoutedEventArgs e) => PerformTranslate();
    private void SaveBtn_Click(object sender, RoutedEventArgs e) => PerformSave();
    private void CancelBtn_Click(object sender, RoutedEventArgs e) => CloseWithFade();
    private void CopyBtn_Click(object sender, RoutedEventArgs e) => PerformCopy();

    // MARK: - Keyboard Shortcuts

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_inlineTextBox is not null) return;

        var mods = Keyboard.Modifiers;

        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            if (_phase == OverlayPhase.Hovering && _isRulerMode)
            {
                ToggleRulerMode(false);
            }
            else if (_phase == OverlayPhase.Selected && _selectedAnnotation is not null)
            {
                ClearAnnotationSelection();
            }
            else if (_phase == OverlayPhase.Selected && _activeTool is not null)
            {
                _activeTool = null;
                RenderOverlayState();
            }
            else
            {
                CloseWithFade();
            }
            return;
        }

        // Shift in Hovering/Dragging/Resizing cycles color format (HEX / RGB / HSL)
        if ((e.Key == Key.LeftShift || e.Key == Key.RightShift) && !e.IsRepeat
            && !(_phase == OverlayPhase.Hovering && _isRulerMode && _isDraggingRuler)
            && _phase is OverlayPhase.Hovering or OverlayPhase.DraggingNew or OverlayPhase.ResizingSelection)
        {
            e.Handled = true;
            _colorFormatIndex = (_colorFormatIndex + 1) % 3;
            UpdateMagnifier(_cursorPt);
            return;
        }

        // Hovering capture utilities: D ruler, Space repeat last region, 3/5 delay capture
        if (_phase == OverlayPhase.Hovering && mods == ModifierKeys.None)
        {
            if (e.Key == Key.D)
            {
                e.Handled = true;
                ToggleRulerMode(!_isRulerMode);
                return;
            }
            if (e.Key == Key.Space && !_isRulerMode && _lastRegion is { } last)
            {
                e.Handled = true;
                var clamped = Rect.Intersect(last, new Rect(0, 0, Math.Max(1, ActualWidth), Math.Max(1, ActualHeight)));
                if (!clamped.IsEmpty && clamped.Width >= 8 && clamped.Height >= 8)
                {
                    _selectionRect = clamped;
                    FinishSelectionTransition();
                }
                return;
            }
            if ((e.Key == Key.D3 || e.Key == Key.D5) && !_isRulerMode)
            {
                e.Handled = true;
                int seconds = e.Key == Key.D3 ? 3 : 5;
                Close();
                DelayCaptureRequested?.Invoke(seconds);
                return;
            }
        }

        // 'C' in Hovering/Dragging/Resizing copies ruler measurement or sampled color directly
        if (e.Key == Key.C && mods == ModifierKeys.None && _phase is OverlayPhase.Hovering or OverlayPhase.DraggingNew or OverlayPhase.ResizingSelection)
        {
            e.Handled = true;
            if (_phase == OverlayPhase.Hovering && _isRulerMode && _rulerStart is { } rStart && _rulerEnd is { } rEnd
                && Math.Sqrt(Math.Pow(rEnd.X - rStart.X, 2) + Math.Pow(rEnd.Y - rStart.Y, 2)) >= 1)
            {
                var readout = FormatRulerReadout(rStart, rEnd);
                Close();
                MeasurementCopied?.Invoke(readout.CopyValue);
                return;
            }
            var hex = _sampledHex;
            Close();
            ColorCopied?.Invoke(hex);
            return;
        }

        if (_phase != OverlayPhase.Selected) return;

        if (_selectedAnnotation is not null && (e.Key == Key.Delete || e.Key == Key.Back))
        {
            e.Handled = true;
            DeleteSelectedAnnotation();
            return;
        }

        if (_selectedAnnotation is not null && e.Key is Key.Left or Key.Up or Key.Right or Key.Down)
        {
            int step = (mods & ModifierKeys.Shift) != 0 ? 10 : 1;
            var delta = e.Key switch
            {
                Key.Left => new Vector(-step, 0),
                Key.Right => new Vector(step, 0),
                Key.Up => new Vector(0, -step),
                _ => new Vector(0, step),
            };
            e.Handled = true;
            NudgeSelectedAnnotation(delta);
            return;
        }

        if (mods == ModifierKeys.None)
        {
            switch (e.Key)
            {
                case Key.D1: e.Handled = true; ToggleTool("rect"); break;
                case Key.D2: e.Handled = true; ToggleTool("arrow"); break;
                case Key.D3: e.Handled = true; ToggleTool("pen"); break;
                case Key.D4: e.Handled = true; ToggleTool("mosaic"); break;
                case Key.D5: e.Handled = true; ToggleTool("text"); break;
                case Key.D6: e.Handled = true; ToggleTool("step"); break;
                case Key.D7: e.Handled = true; ToggleTool("spotlight"); break;
                case Key.D8: e.Handled = true; ToggleTool("ellipse"); break;
                case Key.D9: e.Handled = true; ToggleTool("line"); break;
                case Key.D0: e.Handled = true; ToggleTool("highlighter"); break;
                case Key.Enter: e.Handled = true; PerformCopy(); break;
                case Key.B: e.Handled = true; BeautifyBtn_Click(sender, e); break;
                case Key.P: e.Handled = true; PerformPin(); break;
                case Key.O: e.Handled = true; PerformOcr(); break;
                case Key.Q: e.Handled = true; PerformQrScan(); break;
                case Key.M: e.Handled = true; _ = PerformPrivacyRedactAsync(); break;
                case Key.R: e.Handled = true; PerformRecord(); break;
                case Key.L: e.Handled = true; PerformScrollCapture(); break;
                case Key.T: e.Handled = true; PerformTranslate(); break;
                case Key.S: e.Handled = true; PerformSave(); break;
            }
        }
        else if (mods == ModifierKeys.Shift && e.Key == Key.B)
        {
            e.Handled = true;
            CycleBeautifyPreset();
        }
        else if (mods == ModifierKeys.Control)
        {
            switch (e.Key)
            {
                case Key.Z: e.Handled = true; UndoBtn_Click(sender, e); break;
                case Key.Y: e.Handled = true; RedoBtn_Click(sender, e); break;
                case Key.C: e.Handled = true; PerformCopy(); break;
                case Key.S: e.Handled = true; PerformSave(); break;
            }
        }
        else if (mods == (ModifierKeys.Control | ModifierKeys.Shift) && e.Key == Key.Z)
        {
            e.Handled = true;
            RedoBtn_Click(sender, e);
        }
    }
}
