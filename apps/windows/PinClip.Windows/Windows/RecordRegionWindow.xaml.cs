using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using Cursors = System.Windows.Input.Cursors;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MediaColor = System.Windows.Media.Color;
using MouseEventArgs = System.Windows.Input.MouseEventArgs;
using Point = System.Windows.Point;
using Rectangle = System.Windows.Shapes.Rectangle;

namespace PinClip.Windows.Windows;

/// <summary>
/// Lightweight frameless transparent recording HUD:
/// - Draws a crisp border 3px outside the captured rect (never included in the video)
/// - Keeps the recording interior 100% click-through via WM_NCHITTEST when Draw Mode is off
/// - Supports live recording annotations (auto-fading laser pointer, pen, arrow, rectangle)
///   with click-to-select, drag-to-move, handle resize, Delete single removal, Undo, and one-click Quick Clear
/// - Spawns/stops the built-in short-lived `pinclip-recorder` helper via PinClipCore FFI (0 idle RAM)
/// </summary>
public partial class RecordRegionWindow : Window
{
    private enum LiveDrawTool
    {
        Laser,
        Pen,
        Arrow,
        Rect
    }

    private enum HandleKind
    {
        None,
        TopLeft,
        Top,
        TopRight,
        Right,
        BottomRight,
        Bottom,
        BottomLeft,
        Left,
        ArrowStart,
        ArrowEnd
    }

    private enum InteractionMode
    {
        None,
        Drawing,
        Moving,
        Resizing
    }

    private sealed class LiveAnnotation
    {
        public required LiveDrawTool Kind { get; init; }
        public required UIElement Visual { get; init; }
        public Rect Rect { get; set; }
        public Point Start { get; set; }
        public Point End { get; set; }
        public List<Point> Points { get; set; } = [];

        public Rect GetBounds() => Kind switch
        {
            LiveDrawTool.Rect => Rect,
            LiveDrawTool.Arrow => new Rect(
                Math.Min(Start.X, End.X),
                Math.Min(Start.Y, End.Y),
                Math.Abs(End.X - Start.X),
                Math.Abs(End.Y - Start.Y)),
            LiveDrawTool.Pen => ComputePointsBounds(Points),
            _ => Rect.Empty
        };

        public LiveAnnotationSnapshot Snapshot() => new(
            Rect,
            Start,
            End,
            Points.Count > 0 ? [.. Points] : [],
            GetBounds());

        public void SyncVisual()
        {
            switch (Kind)
            {
                case LiveDrawTool.Rect when Visual is Rectangle r:
                    Canvas.SetLeft(r, Rect.X);
                    Canvas.SetTop(r, Rect.Y);
                    r.Width = Math.Max(0, Rect.Width);
                    r.Height = Math.Max(0, Rect.Height);
                    break;

                case LiveDrawTool.Arrow when Visual is Canvas c:
                    UpdateArrowCanvas(c, Start, End);
                    break;

                case LiveDrawTool.Pen when Visual is Polyline line:
                    var col = new PointCollection(Points.Count + 1);
                    foreach (var p in Points) col.Add(p);
                    if (Points.Count == 1)
                    {
                        col.Add(new Point(Points[0].X + 0.1, Points[0].Y + 0.1));
                    }
                    line.Points = col;
                    break;
            }
        }
    }

    private readonly record struct LiveAnnotationSnapshot(
        Rect Rect,
        Point Start,
        Point End,
        List<Point> Points,
        Rect Bounds);

    private static readonly SolidColorBrush ActiveChipBg = CreateFrozen(MediaColor.FromRgb(0x3B, 0x82, 0xF6));
    private static readonly SolidColorBrush InactiveChipText = CreateFrozen(MediaColor.FromRgb(0xD1, 0xD5, 0xDB));
    private static readonly SolidColorBrush MutedChipBg = CreateFrozen(MediaColor.FromArgb(0x1C, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush CursorActiveBg = CreateFrozen(MediaColor.FromArgb(0x55, 0x3B, 0x82, 0xF6));
    private static readonly SolidColorBrush ActiveToolBg = CreateFrozen(MediaColor.FromArgb(0x66, 0x3B, 0x82, 0xF6));
    private static readonly SolidColorBrush RecordingFrameBrush = CreateFrozen(MediaColor.FromRgb(0xEF, 0x44, 0x44));
    private static readonly SolidColorBrush LaserWhiteCoreBrush = CreateFrozen(MediaColor.FromArgb(0xDC, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush SwatchBorderInactive = CreateFrozen(MediaColor.FromArgb(0x55, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush AdornerStrokeBrush = CreateFrozen(MediaColor.FromRgb(0x3B, 0x82, 0xF6));
    private static readonly DoubleCollection AdornerDashArray = CreateFrozenDashArray();

    private static readonly MediaColor[] DrawColors =
    [
        MediaColor.FromRgb(0xEF, 0x44, 0x44), // Red
        MediaColor.FromRgb(0xFA, 0xCC, 0x15), // Amber / Yellow
        MediaColor.FromRgb(0x38, 0xBD, 0xF8), // Sky Blue
    ];

    // Resolution cap presets: 0 = Original, 1920 = 1080p, 1280 = 720p
    private static readonly uint[] ResolutionCaps = [0, 1920, 1280];

    private static readonly HandleKind[] RectHandles =
    [
        HandleKind.TopLeft, HandleKind.Top, HandleKind.TopRight, HandleKind.Right,
        HandleKind.BottomRight, HandleKind.Bottom, HandleKind.BottomLeft, HandleKind.Left
    ];

    private static readonly HandleKind[] CornerHandles =
    [
        HandleKind.TopLeft, HandleKind.TopRight, HandleKind.BottomRight, HandleKind.BottomLeft
    ];

    private static SolidColorBrush CreateFrozen(MediaColor c)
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

    private static Rect ComputePointsBounds(List<Point> pts)
    {
        if (pts.Count == 0) return Rect.Empty;
        double minX = pts[0].X, maxX = pts[0].X;
        double minY = pts[0].Y, maxY = pts[0].Y;
        for (int i = 1; i < pts.Count; i++)
        {
            if (pts[i].X < minX) minX = pts[i].X;
            if (pts[i].X > maxX) maxX = pts[i].X;
            if (pts[i].Y < minY) minY = pts[i].Y;
            if (pts[i].Y > maxY) maxY = pts[i].Y;
        }
        return new Rect(minX, minY, maxX - minX, maxY - minY);
    }

    private readonly PinClipClient _core;
    private readonly int _physX;
    private readonly int _physY;
    private readonly uint _physW;
    private readonly uint _physH;
    private readonly Rect _dipRect;
    private readonly int _monX;
    private readonly int _monY;
    private readonly int _monW;
    private readonly int _monH;
    private readonly DispatcherTimer _tickTimer;

    private HwndSource? _hwndSource;
    private readonly System.Diagnostics.Stopwatch _recordingClock = new();
    private string _format = "mp4";
    private uint _mp4Fps = 30;
    private uint _gifFps = 15;
    private int _resIndex; // 0 = Original, 1 = 1080p, 2 = 720p
    private bool _showCursor = true;
    private bool _isRecording;
    private bool _isBusy;
    private bool _dotDim;
    private bool _checkingRecorder;
    private bool _closed;

    internal bool IsTransitioning => _isBusy;

    // Live recording annotation state
    private bool _annotateMode;
    private LiveDrawTool _drawTool = LiveDrawTool.Laser;
    private int _drawColorIndex;
    private InteractionMode _interactionMode = InteractionMode.None;
    private Point _dragStartPt;
    private Point _dragLastPt;
    private LiveAnnotation? _activeDrawingAnnotation;
    private LiveAnnotation? _selectedAnnotation;
    private LiveAnnotationSnapshot? _editSnapshot;
    private HandleKind _activeHandle = HandleKind.None;
    private UIElement? _activeLaserGroup;
    private Polyline? _activeLaserGlow;
    private Polyline? _activeLaserMid;
    private Polyline? _activeLaserCore;
    private readonly List<LiveAnnotation> _persistentAnnotations = [];
    private readonly HashSet<UIElement> _activeLaserElements = [];

    public event Action<RecorderFinishResult>? RecordingSaved;
    public event Action<string>? RecordingFailed;

    public RecordRegionWindow(
        PinClipClient core,
        int physX,
        int physY,
        uint physW,
        uint physH,
        Rect dipRect,
        int monX,
        int monY,
        int monW,
        int monH)
    {
        InitializeComponent();
        _core = core;
        _physX = physX;
        _physY = physY;
        _physW = physW;
        _physH = physH;
        _dipRect = dipRect;
        _monX = monX;
        _monY = monY;
        _monW = monW;
        _monH = monH;

        _tickTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        _tickTimer.Tick += async (_, _) =>
        {
            if (!_isRecording) return;
            int totalSec = (int)_recordingClock.Elapsed.TotalSeconds;
            TimerText.Text = $"{totalSec / 60:D2}:{totalSec % 60:D2}";
            _dotDim = !_dotDim;
            RecDot.Opacity = _dotDim ? 0.35 : 1.0;
            if (!_dotDim) await CheckRecorderStatusAsync();
        };

        ApplyLabels();
        BuildDrawColorSwatches();
        UpdateOptionsUi();
        UpdateDrawToolsUi();

        Loaded += (_, _) =>
        {
            Win32Interop.SetPhysicalBoundsTopmost(this, _monX, _monY, _monW, _monH);
            _hwndSource = PresentationSource.FromVisual(this) as HwndSource;
            _hwndSource?.AddHook(WndProc);
            LayoutHud();
            Activate();
        };
    }

    protected override void OnClosed(EventArgs e)
    {
        _closed = true;
        _tickTimer.Stop();
        ClearAllAnnotations(refreshUi: false);
        _hwndSource?.RemoveHook(WndProc);
        _hwndSource = null;
        if (_isRecording && !_isBusy)
        {
            _isRecording = false;
            try { _core.CancelRecorder(); } catch { /* ignore on close */ }
        }
        base.OnClosed(e);
    }

    private uint CurrentFps => _format == "gif" ? _gifFps : _mp4Fps;
    private uint? CurrentMaxEdge => ResolutionCaps[_resIndex] == 0 ? null : ResolutionCaps[_resIndex];
    private MediaColor ActiveDrawColor => DrawColors[_drawColorIndex];
    private bool HasAnyAnnotations => _persistentAnnotations.Count > 0 || _activeLaserElements.Count > 0;

    private void ApplyLabels()
    {
        Mp4Btn.Content = L10n.RecordFormatMp4;
        GifBtn.Content = L10n.RecordFormatGif;
        FpsBtn.ToolTip = L10n.RecordFpsTooltip;
        ResBtn.ToolTip = L10n.RecordResTooltip;
        CursorBtn.ToolTip = L10n.RecordCursorTooltip;
        CursorBtnLabel.Text = L10n.RecordCursorOn;
        StartBtnLabel.Text = L10n.RecordStart;
        StopBtnLabel.Text = L10n.RecordStop;
        CancelReadyBtn.ToolTip = L10n.RecordCancel;
        CancelRecBtn.ToolTip = L10n.RecordCancel;

        AnnotateToggleLabel.Text = L10n.RecordAnnotate;
        AnnotateToggleBtn.ToolTip = L10n.RecordAnnotateTooltip;
        QuickClearBtn.ToolTip = L10n.RecordClear;
        LaserToolBtn.ToolTip = $"{L10n.RecordToolLaser} (1)";
        PenToolBtn.ToolTip = $"{L10n.RecordToolPen} (2)";
        ArrowToolBtn.ToolTip = $"{L10n.RecordToolArrow} (3)";
        RectToolBtn.ToolTip = $"{L10n.RecordToolRect} (4)";
        DrawUndoBtn.ToolTip = $"{L10n.RecordUndo} (Ctrl+Z)";
        DrawClearBtn.ToolTip = $"{L10n.RecordClear} (C)";
    }

    private void BuildDrawColorSwatches()
    {
        DrawColorsPanel.Children.Clear();
        for (int idx = 0; idx < DrawColors.Length; idx++)
        {
            int captured = idx;
            bool selected = idx == _drawColorIndex;
            var swatch = new Border
            {
                Width = 14,
                Height = 14,
                CornerRadius = new CornerRadius(7),
                Margin = new Thickness(2, 0, 2, 0),
                Background = CreateFrozen(DrawColors[idx]),
                BorderThickness = new Thickness(selected ? 2 : 1),
                BorderBrush = selected ? System.Windows.Media.Brushes.White : SwatchBorderInactive,
                Cursor = Cursors.Hand
            };
            swatch.MouseLeftButtonDown += (_, e) =>
            {
                e.Handled = true;
                _drawColorIndex = captured;
                BuildDrawColorSwatches();
            };
            DrawColorsPanel.Children.Add(swatch);
        }
    }

    private void UpdateDrawToolsUi()
    {
        if (!_annotateMode || _drawTool == LiveDrawTool.Laser)
        {
            _selectedAnnotation = null;
            _editSnapshot = null;
            _activeHandle = HandleKind.None;
        }

        AnnotateToggleBtn.Background = _annotateMode ? ActiveChipBg : MutedChipBg;
        AnnotateToggleBtn.Foreground = System.Windows.Media.Brushes.White;
        AnnotateToolsPanel.Visibility = _annotateMode ? Visibility.Visible : Visibility.Collapsed;
        QuickClearBtn.Visibility = (_isRecording && !_annotateMode && HasAnyAnnotations)
            ? Visibility.Visible
            : Visibility.Collapsed;
        DrawHitLayer.Visibility = (_isRecording && _annotateMode) ? Visibility.Visible : Visibility.Collapsed;

        var idle = System.Windows.Media.Brushes.Transparent;
        LaserToolBtn.Background = _drawTool == LiveDrawTool.Laser ? ActiveToolBg : idle;
        PenToolBtn.Background = _drawTool == LiveDrawTool.Pen ? ActiveToolBg : idle;
        ArrowToolBtn.Background = _drawTool == LiveDrawTool.Arrow ? ActiveToolBg : idle;
        RectToolBtn.Background = _drawTool == LiveDrawTool.Rect ? ActiveToolBg : idle;

        DrawUndoBtn.IsEnabled = _persistentAnnotations.Count > 0;
        DrawClearBtn.IsEnabled = HasAnyAnnotations;

        UpdateSelectionAdorner();

        if (IsLoaded && _isRecording)
        {
            PositionControlBar();
        }
    }

    private void UpdateSelectionAdorner()
    {
        AnnotationAdornerCanvas.Children.Clear();
        if (!_isRecording || !_annotateMode || _selectedAnnotation is null
            || !_persistentAnnotations.Contains(_selectedAnnotation))
        {
            return;
        }

        var ann = _selectedAnnotation;
        if (ann.Kind != LiveDrawTool.Arrow)
        {
            var b = ann.GetBounds();
            if (!b.IsEmpty && (b.Width >= 1 || b.Height >= 1))
            {
                var box = new Rectangle
                {
                    Width = Math.Max(4, b.Width + 6),
                    Height = Math.Max(4, b.Height + 6),
                    Stroke = AdornerStrokeBrush,
                    StrokeThickness = 1.2,
                    StrokeDashArray = AdornerDashArray,
                    Fill = System.Windows.Media.Brushes.Transparent,
                    IsHitTestVisible = false
                };
                Canvas.SetLeft(box, b.X - 3);
                Canvas.SetTop(box, b.Y - 3);
                AnnotationAdornerCanvas.Children.Add(box);
            }
        }

        foreach (var (kind, pt) in GetAnnotationHandles(ann))
        {
            var dot = new Ellipse
            {
                Width = 9,
                Height = 9,
                Fill = System.Windows.Media.Brushes.White,
                Stroke = AdornerStrokeBrush,
                StrokeThickness = 1.8,
                IsHitTestVisible = false
            };
            Canvas.SetLeft(dot, pt.X - 4.5);
            Canvas.SetTop(dot, pt.Y - 4.5);
            AnnotationAdornerCanvas.Children.Add(dot);
            _ = kind;
        }
    }

    private static IEnumerable<(HandleKind Kind, Point Pt)> GetAnnotationHandles(LiveAnnotation ann)
    {
        if (ann.Kind == LiveDrawTool.Arrow)
        {
            yield return (HandleKind.ArrowStart, ann.Start);
            yield return (HandleKind.ArrowEnd, ann.End);
            yield break;
        }

        var b = ann.GetBounds();
        if (b.IsEmpty) yield break;

        var kinds = ann.Kind == LiveDrawTool.Rect ? RectHandles : CornerHandles;
        foreach (var k in kinds)
        {
            yield return (k, HandlePointForRect(b, k));
        }
    }

    private static Point HandlePointForRect(Rect r, HandleKind kind) => kind switch
    {
        HandleKind.TopLeft => new Point(r.Left, r.Top),
        HandleKind.Top => new Point(r.Left + r.Width / 2, r.Top),
        HandleKind.TopRight => new Point(r.Right, r.Top),
        HandleKind.Right => new Point(r.Right, r.Top + r.Height / 2),
        HandleKind.BottomRight => new Point(r.Right, r.Bottom),
        HandleKind.Bottom => new Point(r.Left + r.Width / 2, r.Bottom),
        HandleKind.BottomLeft => new Point(r.Left, r.Bottom),
        HandleKind.Left => new Point(r.Left, r.Top + r.Height / 2),
        _ => new Point(r.Left, r.Top)
    };

    private HandleKind HitTestSelectedHandle(Point pt)
    {
        if (_selectedAnnotation is null) return HandleKind.None;
        const double hitRadiusSq = 9.5 * 9.5;
        foreach (var (kind, hp) in GetAnnotationHandles(_selectedAnnotation))
        {
            if (DistanceSquared(pt, hp) <= hitRadiusSq)
            {
                return kind;
            }
        }
        return HandleKind.None;
    }

    private LiveAnnotation? HitTestAnnotation(Point pt)
    {
        const double tol = 9.0;
        for (int i = _persistentAnnotations.Count - 1; i >= 0; i--)
        {
            var ann = _persistentAnnotations[i];
            bool isSelected = ReferenceEquals(ann, _selectedAnnotation);
            switch (ann.Kind)
            {
                case LiveDrawTool.Rect:
                {
                    var r = ann.Rect;
                    var outer = new Rect(r.X - tol, r.Y - tol, r.Width + tol * 2, r.Height + tol * 2);
                    if (!outer.Contains(pt)) break;
                    if (isSelected) return ann;
                    // For unselected rects, only hit near the 4 borders so users can draw new shapes inside.
                    var inner = new Rect(
                        r.X + tol,
                        r.Y + tol,
                        Math.Max(0, r.Width - tol * 2),
                        Math.Max(0, r.Height - tol * 2));
                    if (inner.Width <= 0 || inner.Height <= 0 || !inner.Contains(pt))
                    {
                        return ann;
                    }
                    break;
                }
                case LiveDrawTool.Arrow:
                    if (PointToSegmentDistanceSq(pt, ann.Start, ann.End) <= tol * tol)
                    {
                        return ann;
                    }
                    break;

                case LiveDrawTool.Pen:
                {
                    var b = ann.GetBounds();
                    var outer = new Rect(b.X - tol, b.Y - tol, b.Width + tol * 2, b.Height + tol * 2);
                    if (!outer.Contains(pt)) break;
                    if (isSelected) return ann;
                    if (ann.Points.Count == 1 && DistanceSquared(pt, ann.Points[0]) <= tol * tol)
                    {
                        return ann;
                    }
                    for (int s = 1; s < ann.Points.Count; s++)
                    {
                        if (PointToSegmentDistanceSq(pt, ann.Points[s - 1], ann.Points[s]) <= tol * tol)
                        {
                            return ann;
                        }
                    }
                    break;
                }
            }
        }
        return null;
    }

    private static double PointToSegmentDistanceSq(Point p, Point a, Point b)
    {
        double vx = b.X - a.X;
        double vy = b.Y - a.Y;
        double lenSq = vx * vx + vy * vy;
        if (lenSq < 1e-4) return DistanceSquared(p, a);
        double t = Math.Clamp(((p.X - a.X) * vx + (p.Y - a.Y) * vy) / lenSq, 0.0, 1.0);
        double px = a.X + t * vx;
        double py = a.Y + t * vy;
        double dx = p.X - px;
        double dy = p.Y - py;
        return dx * dx + dy * dy;
    }

    private static System.Windows.Input.Cursor CursorForHandle(HandleKind kind) => kind switch
    {
        HandleKind.TopLeft or HandleKind.BottomRight => Cursors.SizeNWSE,
        HandleKind.TopRight or HandleKind.BottomLeft => Cursors.SizeNESW,
        HandleKind.Top or HandleKind.Bottom => Cursors.SizeNS,
        HandleKind.Left or HandleKind.Right => Cursors.SizeWE,
        HandleKind.ArrowStart or HandleKind.ArrowEnd => Cursors.SizeAll,
        _ => Cursors.Cross
    };

    private (uint W, uint H) ComputePreviewDimensions()
    {
        uint sw = Math.Max(16u, _physW & ~1u);
        uint sh = Math.Max(16u, _physH & ~1u);
        bool isGif = _format == "gif";
        uint? cap = CurrentMaxEdge is { } limit
            ? (isGif ? Math.Min(limit, 1280u) : limit)
            : (isGif ? 1080u : null);
        if (cap is null) return (sw, sh);
        uint longEdge = Math.Max(sw, sh);
        if (longEdge <= cap.Value) return (sw, sh);
        double ratio = (double)cap.Value / longEdge;
        uint ow = Math.Max(16u, ((uint)Math.Round(sw * ratio)) & ~1u);
        uint oh = Math.Max(16u, ((uint)Math.Round(sh * ratio)) & ~1u);
        return (ow, oh);
    }

    private void UpdateOptionsUi()
    {
        bool mp4 = _format == "mp4";
        Mp4Btn.Background = mp4 ? ActiveChipBg : System.Windows.Media.Brushes.Transparent;
        Mp4Btn.Foreground = mp4 ? System.Windows.Media.Brushes.White : InactiveChipText;
        GifBtn.Background = !mp4 ? ActiveChipBg : System.Windows.Media.Brushes.Transparent;
        GifBtn.Foreground = !mp4 ? System.Windows.Media.Brushes.White : InactiveChipText;

        FpsBtn.Content = $"{CurrentFps}fps";
        ResBtn.Content = _resIndex switch
        {
            1 => L10n.RecordRes1080p,
            2 => L10n.RecordRes720p,
            _ => L10n.RecordResOriginal
        };

        CursorBtn.Background = _showCursor ? CursorActiveBg : MutedChipBg;
        CursorBtn.Foreground = _showCursor ? System.Windows.Media.Brushes.White : InactiveChipText;
        CursorBtn.Opacity = _showCursor ? 1.0 : 0.65;

        var (pw, ph) = ComputePreviewDimensions();
        SizeText.Text = $"{pw}×{ph}";

        string fmtText = mp4 ? L10n.RecordFormatMp4 : L10n.RecordFormatGif;
        FormatBadgeText.Text = $"{fmtText} · {CurrentFps}fps";

        if (IsLoaded)
        {
            PositionControlBar();
        }
    }

    private void LayoutHud()
    {
        const double borderOffset = 3.0;
        Canvas.SetLeft(RegionFrame, _dipRect.X - borderOffset);
        Canvas.SetTop(RegionFrame, _dipRect.Y - borderOffset);
        RegionFrame.Width = _dipRect.Width + borderOffset * 2;
        RegionFrame.Height = _dipRect.Height + borderOffset * 2;

        // Clip live annotations strictly inside the captured rectangle so strokes never bleed onto the outer border.
        var clipGeom = new RectangleGeometry(_dipRect);
        clipGeom.Freeze();
        AnnotationCanvas.Clip = clipGeom;
        AnnotationCanvas.Width = Math.Max(1, ActualWidth);
        AnnotationCanvas.Height = Math.Max(1, ActualHeight);

        var adornerClip = new RectangleGeometry(new Rect(
            _dipRect.X - 6, _dipRect.Y - 6, _dipRect.Width + 12, _dipRect.Height + 12));
        adornerClip.Freeze();
        AnnotationAdornerCanvas.Clip = adornerClip;
        AnnotationAdornerCanvas.Width = Math.Max(1, ActualWidth);
        AnnotationAdornerCanvas.Height = Math.Max(1, ActualHeight);

        Canvas.SetLeft(DrawHitLayer, _dipRect.X);
        Canvas.SetTop(DrawHitLayer, _dipRect.Y);
        DrawHitLayer.Width = _dipRect.Width;
        DrawHitLayer.Height = _dipRect.Height;

        PositionControlBar();
    }

    private void PositionControlBar()
    {
        double fullW = Math.Max(1, ActualWidth);
        double fullH = Math.Max(1, ActualHeight);
        ControlBar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        double barW = ControlBar.DesiredSize.Width;
        double barH = ControlBar.DesiredSize.Height;

        double bx = Math.Clamp(_dipRect.Left + (_dipRect.Width - barW) / 2.0, 8, Math.Max(8, fullW - barW - 8));
        double by;
        if (_dipRect.Bottom + 10 + barH <= fullH - 8)
        {
            by = _dipRect.Bottom + 10;
        }
        else if (_dipRect.Top - 10 - barH >= 8)
        {
            by = _dipRect.Top - 10 - barH;
        }
        else
        {
            by = 14;
        }

        Canvas.SetLeft(ControlBar, bx);
        Canvas.SetTop(ControlBar, by);
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        const int WmNcHitTest = 0x0084;
        if (msg == WmNcHitTest)
        {
            long lp = lParam.ToInt64();
            int screenX = (short)(lp & 0xFFFF);
            int screenY = (short)((lp >> 16) & 0xFFFF);
            var screenPt = new Point(screenX, screenY);
            try
            {
                var localBar = ControlBar.PointFromScreen(screenPt);
                if (localBar.X >= 0 && localBar.Y >= 0
                    && localBar.X <= ControlBar.ActualWidth
                    && localBar.Y <= ControlBar.ActualHeight)
                {
                    return IntPtr.Zero;
                }

                // When live Draw Mode is active, intercept mouse events ONLY inside the capture rect.
                if (_isRecording && _annotateMode)
                {
                    var localRoot = RootCanvas.PointFromScreen(screenPt);
                    if (_dipRect.Contains(localRoot))
                    {
                        return IntPtr.Zero;
                    }
                }
            }
            catch
            {
                // Fall through to click-through if visual not yet connected.
            }
            handled = true;
            return new IntPtr(-1); // HTTRANSPARENT
        }
        return IntPtr.Zero;
    }

    // MARK: - Live Drawing & Editing Input Handlers

    private Point ClampToRecordRegion(Point pt) => new(
        Math.Clamp(pt.X, _dipRect.Left, _dipRect.Right),
        Math.Clamp(pt.Y, _dipRect.Top, _dipRect.Bottom));

    private void DrawHitLayer_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (!_isRecording || !_annotateMode) return;
        e.Handled = true;
        var pt = ClampToRecordRegion(e.GetPosition(RootCanvas));
        _dragStartPt = pt;
        _dragLastPt = pt;

        // When using persistent tools (Pen / Arrow / Rect), allow selecting, moving, or resizing existing annotations.
        if (_drawTool != LiveDrawTool.Laser)
        {
            var handle = HitTestSelectedHandle(pt);
            if (handle != HandleKind.None && _selectedAnnotation is not null)
            {
                _interactionMode = InteractionMode.Resizing;
                _activeHandle = handle;
                _editSnapshot = _selectedAnnotation.Snapshot();
                DrawHitLayer.CaptureMouse();
                return;
            }

            var hit = HitTestAnnotation(pt);
            if (hit is not null)
            {
                _selectedAnnotation = hit;
                _interactionMode = InteractionMode.Moving;
                _activeHandle = HandleKind.None;
                _editSnapshot = hit.Snapshot();
                UpdateSelectionAdorner();
                DrawHitLayer.CaptureMouse();
                return;
            }
        }

        // Start drawing a new annotation
        _selectedAnnotation = null;
        _editSnapshot = null;
        _activeHandle = HandleKind.None;
        _interactionMode = InteractionMode.Drawing;
        _activeDrawingAnnotation = null;
        _activeLaserGroup = null;
        _activeLaserGlow = null;
        _activeLaserMid = null;
        _activeLaserCore = null;

        var color = ActiveDrawColor;
        switch (_drawTool)
        {
            case LiveDrawTool.Laser:
            {
                var glowBrush = CreateFrozen(MediaColor.FromArgb(0x52, color.R, color.G, color.B));
                var midBrush = CreateFrozen(MediaColor.FromArgb(0xF2, color.R, color.G, color.B));
                var group = new Canvas { IsHitTestVisible = false };
                var glow = MakeStrokePolyline(glowBrush, 11.0, pt);
                var mid = MakeStrokePolyline(midBrush, 4.2, pt);
                var core = MakeStrokePolyline(LaserWhiteCoreBrush, 1.8, pt);
                group.Children.Add(glow);
                group.Children.Add(mid);
                group.Children.Add(core);
                AnnotationCanvas.Children.Add(group);
                _activeLaserElements.Add(group);
                _activeLaserGroup = group;
                _activeLaserGlow = glow;
                _activeLaserMid = mid;
                _activeLaserCore = core;
                break;
            }
            case LiveDrawTool.Pen:
            {
                var line = MakeStrokePolyline(CreateFrozen(color), 3.6, pt);
                AnnotationCanvas.Children.Add(line);
                _activeDrawingAnnotation = new LiveAnnotation
                {
                    Kind = LiveDrawTool.Pen,
                    Visual = line,
                    Points = [pt]
                };
                break;
            }
            case LiveDrawTool.Arrow:
            {
                var arrow = BuildArrowCanvas(pt, pt, CreateFrozen(color));
                AnnotationCanvas.Children.Add(arrow);
                _activeDrawingAnnotation = new LiveAnnotation
                {
                    Kind = LiveDrawTool.Arrow,
                    Visual = arrow,
                    Start = pt,
                    End = pt
                };
                break;
            }
            case LiveDrawTool.Rect:
            {
                var rect = new Rectangle
                {
                    Stroke = CreateFrozen(color),
                    StrokeThickness = 3.0,
                    RadiusX = 3,
                    RadiusY = 3,
                    Fill = System.Windows.Media.Brushes.Transparent,
                    IsHitTestVisible = false,
                    Width = 0,
                    Height = 0
                };
                Canvas.SetLeft(rect, pt.X);
                Canvas.SetTop(rect, pt.Y);
                AnnotationCanvas.Children.Add(rect);
                _activeDrawingAnnotation = new LiveAnnotation
                {
                    Kind = LiveDrawTool.Rect,
                    Visual = rect,
                    Rect = new Rect(pt, new System.Windows.Size(0, 0))
                };
                break;
            }
        }

        DrawHitLayer.CaptureMouse();
        UpdateDrawToolsUi();
    }

    private void DrawHitLayer_MouseMove(object sender, MouseEventArgs e)
    {
        var pt = ClampToRecordRegion(e.GetPosition(RootCanvas));
        _dragLastPt = pt;

        if (_interactionMode == InteractionMode.None)
        {
            // Hover cursor feedback in Draw Mode
            if (_drawTool != LiveDrawTool.Laser)
            {
                var h = HitTestSelectedHandle(pt);
                if (h != HandleKind.None)
                {
                    DrawHitLayer.Cursor = CursorForHandle(h);
                    return;
                }
                if (HitTestAnnotation(pt) is not null)
                {
                    DrawHitLayer.Cursor = Cursors.SizeAll;
                    return;
                }
            }
            DrawHitLayer.Cursor = Cursors.Cross;
            return;
        }

        if (_interactionMode == InteractionMode.Moving && _selectedAnnotation is not null && _editSnapshot is { } moveSnap)
        {
            ApplyMove(_selectedAnnotation, moveSnap, pt.X - _dragStartPt.X, pt.Y - _dragStartPt.Y);
            UpdateSelectionAdorner();
            return;
        }

        if (_interactionMode == InteractionMode.Resizing && _selectedAnnotation is not null && _editSnapshot is { } resizeSnap)
        {
            ApplyResize(_selectedAnnotation, resizeSnap, _activeHandle, pt);
            UpdateSelectionAdorner();
            return;
        }

        // InteractionMode.Drawing
        if (_activeLaserGlow is not null && _activeLaserMid is not null && _activeLaserCore is not null)
        {
            var pts = _activeLaserCore.Points;
            if (pts.Count == 0 || DistanceSquared(pts[^1], pt) >= 4.0)
            {
                _activeLaserGlow.Points.Add(pt);
                _activeLaserMid.Points.Add(pt);
                _activeLaserCore.Points.Add(pt);
            }
            return;
        }

        if (_activeDrawingAnnotation is null) return;
        switch (_activeDrawingAnnotation.Kind)
        {
            case LiveDrawTool.Pen:
                if (_activeDrawingAnnotation.Points.Count == 0
                    || DistanceSquared(_activeDrawingAnnotation.Points[^1], pt) >= 4.0)
                {
                    _activeDrawingAnnotation.Points.Add(pt);
                    _activeDrawingAnnotation.SyncVisual();
                }
                break;

            case LiveDrawTool.Arrow:
                _activeDrawingAnnotation.End = pt;
                _activeDrawingAnnotation.SyncVisual();
                break;

            case LiveDrawTool.Rect:
                _activeDrawingAnnotation.Rect = new Rect(
                    Math.Min(_dragStartPt.X, pt.X),
                    Math.Min(_dragStartPt.Y, pt.Y),
                    Math.Abs(pt.X - _dragStartPt.X),
                    Math.Abs(pt.Y - _dragStartPt.Y));
                _activeDrawingAnnotation.SyncVisual();
                break;
        }
    }

    private void ApplyMove(LiveAnnotation ann, LiveAnnotationSnapshot snap, double dx, double dy)
    {
        // Clamp delta so annotation stays inside the capture rect
        var b = snap.Bounds;
        if (!b.IsEmpty)
        {
            dx = Math.Clamp(dx, _dipRect.Left - b.Left, _dipRect.Right - b.Right);
            dy = Math.Clamp(dy, _dipRect.Top - b.Top, _dipRect.Bottom - b.Bottom);
        }

        switch (ann.Kind)
        {
            case LiveDrawTool.Rect:
                ann.Rect = new Rect(snap.Rect.X + dx, snap.Rect.Y + dy, snap.Rect.Width, snap.Rect.Height);
                break;

            case LiveDrawTool.Arrow:
                ann.Start = new Point(snap.Start.X + dx, snap.Start.Y + dy);
                ann.End = new Point(snap.End.X + dx, snap.End.Y + dy);
                break;

            case LiveDrawTool.Pen:
                var moved = new List<Point>(snap.Points.Count);
                foreach (var p in snap.Points) moved.Add(new Point(p.X + dx, p.Y + dy));
                ann.Points = moved;
                break;
        }
        ann.SyncVisual();
    }

    private void ApplyResize(LiveAnnotation ann, LiveAnnotationSnapshot snap, HandleKind handle, Point pt)
    {
        if (ann.Kind == LiveDrawTool.Arrow)
        {
            if (handle == HandleKind.ArrowStart) ann.Start = pt;
            else if (handle == HandleKind.ArrowEnd) ann.End = pt;
            ann.SyncVisual();
            return;
        }

        double left = snap.Bounds.Left;
        double top = snap.Bounds.Top;
        double right = snap.Bounds.Right;
        double bottom = snap.Bounds.Bottom;

        switch (handle)
        {
            case HandleKind.TopLeft: left = pt.X; top = pt.Y; break;
            case HandleKind.Top: top = pt.Y; break;
            case HandleKind.TopRight: right = pt.X; top = pt.Y; break;
            case HandleKind.Right: right = pt.X; break;
            case HandleKind.BottomRight: right = pt.X; bottom = pt.Y; break;
            case HandleKind.Bottom: bottom = pt.Y; break;
            case HandleKind.BottomLeft: left = pt.X; bottom = pt.Y; break;
            case HandleKind.Left: left = pt.X; break;
        }

        double nx = Math.Min(left, right);
        double ny = Math.Min(top, bottom);
        double nw = Math.Max(8.0, Math.Abs(right - left));
        double nh = Math.Max(8.0, Math.Abs(bottom - top));
        var nextRect = new Rect(nx, ny, nw, nh);

        if (ann.Kind == LiveDrawTool.Rect)
        {
            ann.Rect = nextRect;
        }
        else if (ann.Kind == LiveDrawTool.Pen)
        {
            double oldW = Math.Max(1.0, snap.Bounds.Width);
            double oldH = Math.Max(1.0, snap.Bounds.Height);
            var scaled = new List<Point>(snap.Points.Count);
            foreach (var p in snap.Points)
            {
                double rx = (p.X - snap.Bounds.Left) / oldW;
                double ry = (p.Y - snap.Bounds.Top) / oldH;
                scaled.Add(new Point(nextRect.Left + rx * nextRect.Width, nextRect.Top + ry * nextRect.Height));
            }
            ann.Points = scaled;
        }
        ann.SyncVisual();
    }

    private void DrawHitLayer_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_interactionMode == InteractionMode.None) return;
        e.Handled = true;
        FinishActiveInteraction(ClampToRecordRegion(e.GetPosition(RootCanvas)));
    }

    private void DrawHitLayer_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isRecording || !_annotateMode) return;
        e.Handled = true;
        CancelInProgressInteraction();
        _annotateMode = false;
        UpdateDrawToolsUi();
    }

    private void DrawHitLayer_LostMouseCapture(object sender, MouseEventArgs e)
    {
        if (_interactionMode != InteractionMode.None)
        {
            FinishActiveInteraction(_dragLastPt);
        }
    }

    private void FinishActiveInteraction(Point endPt)
    {
        var mode = _interactionMode;
        _interactionMode = InteractionMode.None;
        _activeHandle = HandleKind.None;
        _editSnapshot = null;

        if (DrawHitLayer.IsMouseCaptured)
        {
            DrawHitLayer.ReleaseMouseCapture();
        }

        if (mode != InteractionMode.Drawing)
        {
            UpdateSelectionAdorner();
            return;
        }

        if (_activeLaserGroup is { } laserEl)
        {
            _activeLaserGroup = null;
            _activeLaserGlow = null;
            _activeLaserMid = null;
            _activeLaserCore = null;
            ScheduleLaserFadeOut(laserEl);
            UpdateDrawToolsUi();
            return;
        }

        var ann = _activeDrawingAnnotation;
        _activeDrawingAnnotation = null;
        if (ann is null) return;

        // Discard accidental micro-clicks for Arrow and Rect
        if (ann.Kind is LiveDrawTool.Arrow or LiveDrawTool.Rect
            && DistanceSquared(_dragStartPt, endPt) < 25.0)
        {
            AnnotationCanvas.Children.Remove(ann.Visual);
            UpdateDrawToolsUi();
            return;
        }

        _persistentAnnotations.Add(ann);
        UpdateDrawToolsUi();
    }

    private void CancelInProgressInteraction()
    {
        if (_interactionMode == InteractionMode.None) return;
        var mode = _interactionMode;
        _interactionMode = InteractionMode.None;
        _activeHandle = HandleKind.None;
        _editSnapshot = null;

        if (DrawHitLayer.IsMouseCaptured)
        {
            DrawHitLayer.ReleaseMouseCapture();
        }

        if (mode == InteractionMode.Drawing)
        {
            if (_activeLaserGroup is not null)
            {
                AnnotationCanvas.Children.Remove(_activeLaserGroup);
                _activeLaserElements.Remove(_activeLaserGroup);
            }
            if (_activeDrawingAnnotation is not null)
            {
                AnnotationCanvas.Children.Remove(_activeDrawingAnnotation.Visual);
            }
        }
        _activeLaserGroup = null;
        _activeLaserGlow = null;
        _activeLaserMid = null;
        _activeLaserCore = null;
        _activeDrawingAnnotation = null;
    }

    private void ScheduleLaserFadeOut(UIElement element)
    {
        var fade = new DoubleAnimation
        {
            From = 1.0,
            To = 0.0,
            BeginTime = TimeSpan.FromMilliseconds(1100),
            Duration = TimeSpan.FromMilliseconds(450),
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut }
        };
        fade.Completed += (_, _) =>
        {
            if (_activeLaserElements.Remove(element))
            {
                AnnotationCanvas.Children.Remove(element);
                UpdateDrawToolsUi();
            }
        };
        element.BeginAnimation(OpacityProperty, fade);
    }

    private void UndoLastAnnotation()
    {
        if (_persistentAnnotations.Count == 0) return;
        var last = _persistentAnnotations[^1];
        _persistentAnnotations.RemoveAt(_persistentAnnotations.Count - 1);
        AnnotationCanvas.Children.Remove(last.Visual);
        if (ReferenceEquals(last, _selectedAnnotation))
        {
            _selectedAnnotation = null;
        }
        UpdateDrawToolsUi();
    }

    private void DeleteSelectedAnnotation()
    {
        if (_selectedAnnotation is null) return;
        if (_persistentAnnotations.Remove(_selectedAnnotation))
        {
            AnnotationCanvas.Children.Remove(_selectedAnnotation.Visual);
        }
        _selectedAnnotation = null;
        UpdateDrawToolsUi();
    }

    private void ClearAllAnnotations(bool refreshUi = true)
    {
        CancelInProgressInteraction();
        foreach (var laser in _activeLaserElements)
        {
            laser.BeginAnimation(OpacityProperty, null);
        }
        _activeLaserElements.Clear();
        _persistentAnnotations.Clear();
        _selectedAnnotation = null;
        AnnotationCanvas.Children.Clear();
        AnnotationAdornerCanvas.Children.Clear();
        if (refreshUi && IsLoaded)
        {
            UpdateDrawToolsUi();
        }
    }

    private static double DistanceSquared(Point a, Point b)
    {
        double dx = a.X - b.X;
        double dy = a.Y - b.Y;
        return dx * dx + dy * dy;
    }

    private static Polyline MakeStrokePolyline(System.Windows.Media.Brush stroke, double thickness, Point startPt)
    {
        var line = new Polyline
        {
            Stroke = stroke,
            StrokeThickness = thickness,
            StrokeLineJoin = PenLineJoin.Round,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            IsHitTestVisible = false
        };
        line.Points.Add(startPt);
        line.Points.Add(new Point(startPt.X + 0.1, startPt.Y + 0.1));
        return line;
    }

    private static Canvas BuildArrowCanvas(Point start, Point end, System.Windows.Media.Brush brush)
    {
        var canvas = new Canvas { IsHitTestVisible = false };
        var shaft = new Line
        {
            Stroke = brush,
            StrokeThickness = 3.5,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            IsHitTestVisible = false
        };
        var head = new Polygon
        {
            Fill = brush,
            IsHitTestVisible = false
        };
        canvas.Children.Add(shaft);
        canvas.Children.Add(head);
        UpdateArrowCanvas(canvas, start, end);
        return canvas;
    }

    private static void UpdateArrowCanvas(Canvas canvas, Point start, Point end)
    {
        if (canvas.Children.Count < 2
            || canvas.Children[0] is not Line shaft
            || canvas.Children[1] is not Polygon head)
        {
            return;
        }

        double dx = end.X - start.X;
        double dy = end.Y - start.Y;
        double len = Math.Sqrt(dx * dx + dy * dy);
        if (len < 1.0)
        {
            shaft.X1 = start.X;
            shaft.Y1 = start.Y;
            shaft.X2 = start.X;
            shaft.Y2 = start.Y;
            head.Points = [];
            return;
        }

        double ux = dx / len;
        double uy = dy / len;
        double headLen = Math.Min(15.0, Math.Max(8.0, len * 0.35));
        double halfWidth = headLen * 0.48;
        double baseX = end.X - ux * headLen;
        double baseY = end.Y - uy * headLen;

        shaft.X1 = start.X;
        shaft.Y1 = start.Y;
        shaft.X2 = baseX + ux * 2.0;
        shaft.Y2 = baseY + uy * 2.0;

        double px = -uy * halfWidth;
        double py = ux * halfWidth;
        head.Points = new PointCollection
        {
            end,
            new Point(baseX + px, baseY + py),
            new Point(baseX - px, baseY - py)
        };
    }

    // MARK: - Control Bar Handlers

    private void Mp4Btn_Click(object sender, RoutedEventArgs e)
    {
        if (_isRecording || _isBusy) return;
        _format = "mp4";
        UpdateOptionsUi();
    }

    private void GifBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isRecording || _isBusy) return;
        _format = "gif";
        UpdateOptionsUi();
    }

    private void FpsBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isRecording || _isBusy) return;
        if (_format == "gif")
        {
            _gifFps = _gifFps == 15u ? 10u : 15u;
        }
        else
        {
            _mp4Fps = _mp4Fps == 30u ? 60u : 30u;
        }
        UpdateOptionsUi();
    }

    private void ResBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isRecording || _isBusy) return;
        _resIndex = (_resIndex + 1) % ResolutionCaps.Length;
        UpdateOptionsUi();
    }

    private void CursorBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isRecording || _isBusy) return;
        _showCursor = !_showCursor;
        UpdateOptionsUi();
    }

    private void AnnotateToggleBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!_isRecording || _isBusy) return;
        CancelInProgressInteraction();
        _annotateMode = !_annotateMode;
        UpdateDrawToolsUi();
        if (_annotateMode)
        {
            Activate();
        }
    }

    private void DrawToolBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!_isRecording || sender is not System.Windows.Controls.Button { Tag: string tag }) return;
        CancelInProgressInteraction();
        _drawTool = tag switch
        {
            "pen" => LiveDrawTool.Pen,
            "arrow" => LiveDrawTool.Arrow,
            "rect" => LiveDrawTool.Rect,
            _ => LiveDrawTool.Laser
        };
        UpdateDrawToolsUi();
    }

    private void DrawUndoBtn_Click(object sender, RoutedEventArgs e) => UndoLastAnnotation();

    private void DrawClearBtn_Click(object sender, RoutedEventArgs e) => ClearAllAnnotations();

    private async void StartBtn_Click(object sender, RoutedEventArgs e)
    {
        await StartRecordingAsync();
    }

    private void SetReadyControlsEnabled(bool enabled)
    {
        StartBtn.IsEnabled = enabled;
        Mp4Btn.IsEnabled = enabled;
        GifBtn.IsEnabled = enabled;
        FpsBtn.IsEnabled = enabled;
        ResBtn.IsEnabled = enabled;
        CursorBtn.IsEnabled = enabled;
    }

    private async Task StartRecordingAsync()
    {
        if (_closed || _isRecording || _isBusy) return;
        _isBusy = true;
        SetReadyControlsEnabled(false);

        try
        {
            _ = await _core.StartRecorderAsync(
                _physX,
                _physY,
                _physW,
                _physH,
                _format,
                CurrentFps,
                CurrentMaxEdge,
                _showCursor);
            if (_closed)
            {
                await Task.Run(_core.CancelRecorder);
                return;
            }
            _isRecording = true;
            _annotateMode = false;
            _recordingClock.Restart();
            TimerText.Text = "00:00";
            RecDot.Opacity = 1.0;
            RegionFrame.BorderBrush = RecordingFrameBrush;
            ReadyPanel.Visibility = Visibility.Collapsed;
            RecordingPanel.Visibility = Visibility.Visible;
            UpdateDrawToolsUi();
            PositionControlBar();
            _tickTimer.Start();
        }
        catch (Exception ex)
        {
            _isRecording = false;
            if (_closed) return;
            RecordingFailed?.Invoke(string.IsNullOrWhiteSpace(ex.Message) ? L10n.RecordFailed : ex.Message);
            Close();
        }
        finally
        {
            _isBusy = false;
            if (!_closed) SetReadyControlsEnabled(true);
        }
    }

    private async Task CheckRecorderStatusAsync()
    {
        if (_checkingRecorder || _isBusy) return;
        _checkingRecorder = true;
        RecorderStatus status;
        try
        {
            status = await Task.Run(_core.GetRecorderStatus);
        }
        catch
        {
            // Retry on the next tick if the status request itself failed.
            return;
        }
        finally
        {
            _checkingRecorder = false;
        }
        if (!_closed && _isRecording && !_isBusy && !status.Recording)
        {
            await StopRecordingAsync();
        }
    }

    private async void StopBtn_Click(object sender, RoutedEventArgs e)
    {
        await StopRecordingAsync();
    }

    private async Task StopRecordingAsync()
    {
        if (_closed || !_isRecording || _isBusy) return;
        _isBusy = true;
        _annotateMode = false;
        ClearAllAnnotations(refreshUi: false);
        _tickTimer.Stop();
        StopBtn.IsEnabled = false;
        CancelRecBtn.IsEnabled = false;
        AnnotateToggleBtn.IsEnabled = false;
        QuickClearBtn.Visibility = Visibility.Collapsed;
        StopBtnLabel.Text = L10n.RecordSaving;

        try
        {
            var result = await _core.StopRecorderAsync();
            _isRecording = false;
            if (_closed) return;
            Close();
            RecordingSaved?.Invoke(result);
        }
        catch (Exception ex)
        {
            _isRecording = false;
            if (_closed) return;
            Close();
            RecordingFailed?.Invoke(string.IsNullOrWhiteSpace(ex.Message) ? L10n.RecordFailed : ex.Message);
        }
    }

    private void CancelBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isBusy) return;
        Close();
    }

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_isBusy) return;

        if (_isRecording && _annotateMode)
        {
            var mods = Keyboard.Modifiers;
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                if (_selectedAnnotation is not null)
                {
                    _selectedAnnotation = null;
                    UpdateSelectionAdorner();
                }
                else
                {
                    CancelInProgressInteraction();
                    _annotateMode = false;
                    UpdateDrawToolsUi();
                }
                return;
            }
            if (_selectedAnnotation is not null && (e.Key == Key.Delete || e.Key == Key.Back))
            {
                e.Handled = true;
                DeleteSelectedAnnotation();
                return;
            }
            if (mods == ModifierKeys.Control && e.Key == Key.Z)
            {
                e.Handled = true;
                UndoLastAnnotation();
                return;
            }
            if (mods == ModifierKeys.None)
            {
                switch (e.Key)
                {
                    case Key.D1: e.Handled = true; _drawTool = LiveDrawTool.Laser; UpdateDrawToolsUi(); return;
                    case Key.D2: e.Handled = true; _drawTool = LiveDrawTool.Pen; UpdateDrawToolsUi(); return;
                    case Key.D3: e.Handled = true; _drawTool = LiveDrawTool.Arrow; UpdateDrawToolsUi(); return;
                    case Key.D4: e.Handled = true; _drawTool = LiveDrawTool.Rect; UpdateDrawToolsUi(); return;
                    case Key.C: e.Handled = true; ClearAllAnnotations(); return;
                }
            }
        }

        if (e.Key == Key.Escape && !_isRecording)
        {
            e.Handled = true;
            Close();
        }
        else if ((e.Key == Key.Enter || e.Key == Key.Space) && !_isRecording)
        {
            e.Handled = true;
            await StartRecordingAsync();
        }
    }
}
