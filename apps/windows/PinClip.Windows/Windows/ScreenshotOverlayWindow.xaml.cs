using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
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
        DrawingAnnotation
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
    private readonly SolidColorBrush _magnifierSwatchBrush = new(MediaColor.FromRgb(0, 0, 0));

    private static SolidColorBrush CreateFrozenBrush(MediaColor c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    private readonly PinClipClient _core;
    private readonly int _capX;
    private readonly int _capY;
    private readonly int _capWidth;
    private readonly int _capHeight;
    private readonly List<WindowSnapCandidate> _snapWindows;
    private readonly bool _autoTranslateMode;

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

    // Inline annotations
    private string? _activeTool;
    private MediaColor _activeColor = DesignTokens.AnnotationPalette[0];
    private double _strokeSize = 4.5;
    private readonly Stack<UIElement> _undoStack = new();
    private readonly Stack<UIElement> _redoStack = new();
    private UIElement? _activeElement;
    private Polyline? _activePolyline;
    private Canvas? _activeMosaicGroup;
    private System.Windows.Controls.TextBox? _inlineTextBox;
    private bool _isCancellingInlineText;
    private bool _actionBarShown;
    private bool _styleBarShown;
    private bool _isClosing;

    // Output events (all PNG paths passed out are owned temp files)
    public event Action<string>? CopyCompleted;
    public event Action<string>? SaveCompleted;
    public event Action<string, double, double, bool, Rect?>? PinRequested;
    public event Action<string>? OcrCopyRequested;
    public event Action<string, uint, uint, bool>? TranslateRequested;
    public event Action<string>? ColorCopied;

    public ScreenshotOverlayWindow(
        PinClipClient core,
        FrozenMonitorCapture capture,
        List<WindowSnapCandidate> snapWindows,
        string mode)
    {
        InitializeComponent();
        _core = core;
        _capX = capture.X;
        _capY = capture.Y;
        _capWidth = capture.Width;
        _capHeight = capture.Height;
        _snapWindows = snapWindows;
        _autoTranslateMode = string.Equals(mode, "translate", StringComparison.OrdinalIgnoreCase);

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
            CancelInlineTextInput();
            _sourceBitmap = null;
            BackdropImage.Source = null;
            MagnifierImage.Source = null;
            AnnotationCanvas.Children.Clear();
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
        HintText.Text = _autoTranslateMode
            ? L10n.CaptureHintTranslateWin
            : L10n.CaptureHintSelect;

        ToolRectBtn.ToolTip = L10n.EditorToolRect;
        ToolArrowBtn.ToolTip = L10n.EditorToolArrow;
        ToolPenBtn.ToolTip = L10n.EditorToolPen;
        ToolMosaicBtn.ToolTip = L10n.EditorToolMosaic;
        ToolTextBtn.ToolTip = L10n.EditorToolText;
        UndoBtn.ToolTip = L10n.EditorUndoWin;
        RedoBtn.ToolTip = L10n.EditorRedoWin;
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
        RenderOverlayState();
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

        foreach (var btn in new[] { ToolRectBtn, ToolArrowBtn, ToolPenBtn, ToolMosaicBtn, ToolTextBtn })
        {
            bool selected = btn.Tag is string t && t == _activeTool;
            btn.Background = selected ? ActiveToolBgBrush : idleBrush;
        }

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
                if (_hoveredSnap is not null)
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

        // Update dark scrim cutout
        var fullGeom = new RectangleGeometry(new Rect(0, 0, fullW, fullH));
        if (cutout.IsEmpty || cutout.Width < 1 || cutout.Height < 1)
        {
            ScrimPath.Data = fullGeom;
            SelectionBorder.Visibility = Visibility.Collapsed;
            SizeBadge.Visibility = Visibility.Collapsed;
            AnnotationCanvas.Clip = null;
        }
        else
        {
            ScrimPath.Data = new CombinedGeometry(GeometryCombineMode.Exclude, fullGeom, new RectangleGeometry(cutout));
            SelectionBorder.Visibility = Visibility.Visible;
            Canvas.SetLeft(SelectionBorder, cutout.X);
            Canvas.SetTop(SelectionBorder, cutout.Y);
            SelectionBorder.Width = cutout.Width;
            SelectionBorder.Height = cutout.Height;
            AnnotationCanvas.Clip = new RectangleGeometry(cutout);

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

        _sampledHex = $"#{centerR:X2}{centerG:X2}{centerB:X2}";
        MagnifierHexText.Text = _sampledHex;
        _magnifierSwatchBrush.Color = MediaColor.FromRgb(centerR, centerG, centerB);
        MagnifierCoordText.Text = $"{centerPx}, {centerPy} · C";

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

    private void UpdateCursorForPoint(Point pt)
    {
        if (_phase is OverlayPhase.Hovering or OverlayPhase.DraggingNew)
        {
            CanvasHitLayer.Cursor = Cursors.Cross;
            return;
        }

        if (_phase == OverlayPhase.Selected)
        {
            var handle = HitTestResizeHandle(pt, _selectionRect);
            if (handle != ResizeHandle.None)
            {
                CanvasHitLayer.Cursor = handle switch
                {
                    ResizeHandle.TopLeft or ResizeHandle.BottomRight => Cursors.SizeNWSE,
                    ResizeHandle.TopRight or ResizeHandle.BottomLeft => Cursors.SizeNESW,
                    ResizeHandle.Top or ResizeHandle.Bottom => Cursors.SizeNS,
                    ResizeHandle.Left or ResizeHandle.Right => Cursors.SizeWE,
                    _ => Cursors.Cross
                };
                return;
            }

            if (_selectionRect.Contains(pt))
            {
                CanvasHitLayer.Cursor = _activeTool switch
                {
                    null => Cursors.SizeAll,
                    "text" => Cursors.IBeam,
                    _ => Cursors.Cross
                };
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
            _pendingClickPt = pt;
            _pendingClickSnap = FindSnapCandidateAt(pt);
            _dragAnchor = pt;
            CanvasHitLayer.CaptureMouse();
            return;
        }

        if (_phase == OverlayPhase.Selected)
        {
            // Double-click inside selection (when not annotating) -> instant Copy & Done
            if (e.ClickCount == 2 && _activeTool is null && _selectionRect.Contains(pt))
            {
                PerformCopy();
                return;
            }

            var handle = HitTestResizeHandle(pt, _selectionRect);
            if (handle != ResizeHandle.None)
            {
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
                if (_activeTool is not null)
                {
                    if (_activeTool == "text")
                    {
                        PlaceInlineTextInput(pt);
                        return;
                    }
                    BeginDrawingAnnotation(pt);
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
                _activeHandle = ResizeHandle.None;
                _phase = OverlayPhase.Selected;
                RenderOverlayState();
                break;

            case OverlayPhase.DrawingAnnotation:
                FinishDrawingAnnotation();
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

            case "mosaic":
                var group = new Canvas { IsHitTestVisible = false };
                AnnotationCanvas.Children.Add(group);
                _activeMosaicGroup = group;
                _activeElement = group;
                StampMosaicAt(pt);
                break;
        }
    }

    private void UpdateDrawingAnnotation(Point pt)
    {
        if (_activeElement is null) return;
        switch (_activeTool)
        {
            case "rect" when _activeElement is Rectangle rect:
                var r = MakeNormalizedRect(_dragAnchor, pt);
                Canvas.SetLeft(rect, r.X);
                Canvas.SetTop(rect, r.Y);
                rect.Width = r.Width;
                rect.Height = r.Height;
                break;

            case "arrow" when _activeElement is Path path:
                path.Data = BuildArrowGeometry(_dragAnchor, pt, _strokeSize * 3.4);
                break;

            case "pen" when _activePolyline is not null:
                _activePolyline.Points.Add(pt);
                break;

            case "mosaic" when _activeMosaicGroup is not null:
                StampMosaicAt(pt);
                break;
        }
    }

    private void FinishDrawingAnnotation()
    {
        if (_activeElement is not null)
        {
            _undoStack.Push(_activeElement);
            _redoStack.Clear();
        }
        _activeElement = null;
        _activePolyline = null;
        _activeMosaicGroup = null;
        _phase = OverlayPhase.Selected;
        RenderOverlayState();
    }

    private void PlaceInlineTextInput(Point pos)
    {
        CommitInlineTextIfActive();
        _isCancellingInlineText = false;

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

        void Commit()
        {
            if (_isCancellingInlineText || _inlineTextBox != tb) return;
            _inlineTextBox = null;
            InteractiveCanvas.Children.Remove(tb);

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
            UpdateToolButtonHighlight();
        }

        tb.PreviewKeyDown += (_, ke) =>
        {
            if (ke.Key == Key.Enter)
            {
                ke.Handled = true;
                Commit();
            }
            else if (ke.Key == Key.Escape)
            {
                ke.Handled = true;
                CancelInlineTextInput();
            }
        };
        tb.LostFocus += (_, _) => Commit();

        Canvas.SetLeft(tb, pos.X);
        Canvas.SetTop(tb, pos.Y);
        _inlineTextBox = tb;
        InteractiveCanvas.Children.Add(tb);
        tb.Focus();
    }

    private void CommitInlineTextIfActive()
    {
        if (_inlineTextBox is null) return;
        var tb = _inlineTextBox;
        double x = Canvas.GetLeft(tb);
        double y = Canvas.GetTop(tb);
        _inlineTextBox = null;
        InteractiveCanvas.Children.Remove(tb);

        var text = tb.Text.Trim();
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
        UpdateToolButtonHighlight();
    }

    private void CancelInlineTextInput()
    {
        if (_inlineTextBox is null) return;
        _isCancellingInlineText = true;
        InteractiveCanvas.Children.Remove(_inlineTextBox);
        _inlineTextBox = null;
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

    private static Geometry BuildArrowGeometry(Point start, Point end, double headLen)
    {
        var group = new GeometryGroup();
        group.Children.Add(new LineGeometry(start, end));

        double dx = end.X - start.X;
        double dy = end.Y - start.Y;
        if (Math.Sqrt(dx * dx + dy * dy) < 4) return group;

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

    private void ClearAllAnnotations()
    {
        CancelInlineTextInput();
        AnnotationCanvas.Children.Clear();
        _undoStack.Clear();
        _redoStack.Clear();
        UpdateToolButtonHighlight();
    }

    // MARK: - Full-Resolution PNG Export & Direct Actions

    private (BitmapSource Bitmap, uint PixelW, uint PixelH)? RenderSelectionBitmap()
    {
        CommitInlineTextIfActive();
        if (_sourceBitmap is null || _selectionRect.IsEmpty || _selectionRect.Width < 4 || _selectionRect.Height < 4)
        {
            return null;
        }

        double scaleX = _imgWidth / Math.Max(1, ActualWidth);
        double scaleY = _imgHeight / Math.Max(1, ActualHeight);

        int px = Math.Clamp((int)Math.Floor(_selectionRect.X * scaleX), 0, Math.Max(0, _imgWidth - 1));
        int py = Math.Clamp((int)Math.Floor(_selectionRect.Y * scaleY), 0, Math.Max(0, _imgHeight - 1));
        int pw = Math.Clamp((int)Math.Round(_selectionRect.Width * scaleX), 1, _imgWidth - px);
        int ph = Math.Clamp((int)Math.Round(_selectionRect.Height * scaleY), 1, _imgHeight - py);
        if (pw < 4 || ph < 4) return null;

        // Copy ONLY the cropped region into a standalone BitmapSource so we NEVER retain
        // a strong reference to the full-screen 4K _sourceBitmap (unlike CroppedBitmap!).
        int cropStride = pw * 4;
        var cropPixels = new byte[cropStride * ph];
        _sourceBitmap.CopyPixels(new Int32Rect(px, py, pw, ph), cropPixels, cropStride, 0);
        var cropped = BitmapSource.Create(pw, ph, 96, 96, PixelFormats.Bgr32, null, cropPixels, cropStride);
        cropped.Freeze();

        BitmapSource finalBitmap;

        if (AnnotationCanvas.Children.Count == 0)
        {
            finalBitmap = cropped;
        }
        else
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
            var rtb = new RenderTargetBitmap(pw, ph, 96, 96, PixelFormats.Pbgra32);
            rtb.Render(dv);
            rtb.Freeze();
            finalBitmap = rtb;
        }

        return (finalBitmap, (uint)pw, (uint)ph);
    }

    private (string Path, uint PixelW, uint PixelH)? ExportSelectionPng()
    {
        var rendered = RenderSelectionBitmap();
        if (rendered is not { } res) return null;

        var outPath = System.IO.Path.Combine(
            System.IO.Path.GetTempPath(),
            $"pinclip_capture_{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}_{Guid.NewGuid().ToString("N")[..6]}.png");

        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(res.Bitmap));
        using (var fs = File.Create(outPath))
        {
            encoder.Save(fs);
        }

        return (outPath, res.PixelW, res.PixelH);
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

    private void PerformCopy()
    {
        if (_isClosing) return;
        var rendered = RenderSelectionBitmap();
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
        if (_isClosing) return;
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
        if (_isClosing) return;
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

    private void PerformOcrCopy()
    {
        if (_isClosing) return;
        var exported = ExportSelectionPng();
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                OcrCopyRequested?.Invoke(res.Path);
            }
        });
    }

    private void PerformTranslate()
    {
        if (_isClosing) return;
        var exported = ExportSelectionPng();
        PlayConfirmFlashThen(() =>
        {
            Close();
            if (exported is { } res)
            {
                TranslateRequested?.Invoke(res.Path, res.PixelW, res.PixelH, true);
            }
        });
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
        _activeTool = _activeTool == tool ? null : tool;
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
        AnnotationCanvas.Children.Add(el);
        _undoStack.Push(el);
        UpdateToolButtonHighlight();
    }

    private void PinBtn_Click(object sender, RoutedEventArgs e) => PerformPin();
    private void OcrBtn_Click(object sender, RoutedEventArgs e) => PerformOcrCopy();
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
            if (_phase == OverlayPhase.Selected && _activeTool is not null)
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

        // 'C' in Hovering/Dragging/Resizing copies sampled HEX color directly
        if (e.Key == Key.C && mods == ModifierKeys.None && _phase is OverlayPhase.Hovering or OverlayPhase.DraggingNew or OverlayPhase.ResizingSelection)
        {
            e.Handled = true;
            var hex = _sampledHex;
            Close();
            ColorCopied?.Invoke(hex);
            return;
        }

        if (_phase != OverlayPhase.Selected) return;

        if (mods == ModifierKeys.None)
        {
            switch (e.Key)
            {
                case Key.D1: e.Handled = true; ToggleTool("rect"); break;
                case Key.D2: e.Handled = true; ToggleTool("arrow"); break;
                case Key.D3: e.Handled = true; ToggleTool("pen"); break;
                case Key.D4: e.Handled = true; ToggleTool("mosaic"); break;
                case Key.D5: e.Handled = true; ToggleTool("text"); break;
                case Key.Enter: e.Handled = true; PerformCopy(); break;
                case Key.P: e.Handled = true; PerformPin(); break;
                case Key.O: e.Handled = true; PerformOcrCopy(); break;
                case Key.T: e.Handled = true; PerformTranslate(); break;
                case Key.S: e.Handled = true; PerformSave(); break;
            }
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
