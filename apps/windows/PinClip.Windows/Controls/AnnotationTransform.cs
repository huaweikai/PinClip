using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace PinClip.Windows.Controls;

/// <summary>
/// Geometry helpers for editable screenshot annotations: bounds, state snapshots and affine transforms.
/// Keeps the overlay window focused on interaction while every annotation type stays movable/resizable.
/// </summary>
internal static class AnnotationTransform
{
    internal sealed class Snapshot
    {
        internal UIElement Element { get; init; } = null!;
        internal string Kind { get; init; } = string.Empty;
        internal Rect Bounds { get; init; }
        internal Point Start { get; init; }
        internal Point End { get; init; }
        internal Point[] Points { get; init; } = [];
        internal (double X, double Y, double Width, double Height)[] Cells { get; init; } = [];
        internal double FontSize { get; init; }
        internal double Diameter { get; init; }
    }

    public static bool IsSpotlight(UIElement element) =>
        element is Rectangle rect && rect.Tag as string == "spotlight";

    public static bool IsMosaicCanvas(UIElement element) =>
        element is Canvas canvas && canvas.Tag is "mosaic" or "privacy";

    public static Rect? GetBounds(UIElement element)
    {
        switch (element)
        {
            case Rectangle rect:
                return FromCanvas(rect, rect.Width, rect.Height);
            case Ellipse ellipse:
                return FromCanvas(ellipse, ellipse.Width, ellipse.Height);
            case Line line:
                double lMinX = Math.Min(line.X1, line.X2);
                double lMinY = Math.Min(line.Y1, line.Y2);
                double lPad = Math.Max(4.0, line.StrokeThickness * 1.2);
                return new Rect(
                    lMinX - lPad,
                    lMinY - lPad,
                    Math.Max(2, Math.Abs(line.X2 - line.X1) + lPad * 2),
                    Math.Max(2, Math.Abs(line.Y2 - line.Y1) + lPad * 2));
            case Path path:
                if (path.Data is null) return null;
                var bounds = path.Data.Bounds;
                if (bounds.IsEmpty) return null;
                double pad = Math.Max(1.0, path.StrokeThickness * 0.5);
                return new Rect(
                    bounds.X - pad,
                    bounds.Y - pad,
                    Math.Max(2, bounds.Width + pad * 2),
                    Math.Max(2, bounds.Height + pad * 2));
            case Polyline polyline:
                if (polyline.Points.Count == 0) return null;
                double minX = double.MaxValue, minY = double.MaxValue;
                double maxX = double.MinValue, maxY = double.MinValue;
                foreach (var p in polyline.Points)
                {
                    minX = Math.Min(minX, p.X);
                    minY = Math.Min(minY, p.Y);
                    maxX = Math.Max(maxX, p.X);
                    maxY = Math.Max(maxY, p.Y);
                }
                double half = Math.Max(1.0, polyline.StrokeThickness * 0.5);
                return new Rect(
                    minX - half,
                    minY - half,
                    Math.Max(2, maxX - minX + half * 2),
                    Math.Max(2, maxY - minY + half * 2));
            case Canvas mosaic when IsMosaicCanvas(mosaic):
                return GetMosaicBounds(mosaic);
            case TextBlock text:
                double left = Canvas.GetLeft(text);
                double top = Canvas.GetTop(text);
                if (double.IsNaN(left)) left = 0;
                if (double.IsNaN(top)) top = 0;
                text.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                return new Rect(
                    left,
                    top,
                    Math.Max(1, text.DesiredSize.Width),
                    Math.Max(1, text.DesiredSize.Height));
            case Border badge when badge.Tag as string == "step":
                return FromCanvas(badge, badge.Width, badge.Height);
            default:
                return null;
        }
    }

    public static Snapshot? Capture(UIElement element, Rect bounds)
    {
        switch (element)
        {
            case Rectangle:
                return new Snapshot { Element = element, Kind = "rect", Bounds = bounds };
            case Ellipse:
                return new Snapshot { Element = element, Kind = "ellipse", Bounds = bounds };
            case Line line:
                return new Snapshot
                {
                    Element = element,
                    Kind = "line",
                    Bounds = bounds,
                    Start = new Point(line.X1, line.Y1),
                    End = new Point(line.X2, line.Y2),
                };
            case Path path:
                if (path.Data is GeometryGroup group)
                {
                    foreach (var child in group.Children)
                    {
                        if (child is LineGeometry line)
                        {
                            return new Snapshot
                            {
                                Element = element,
                                Kind = "arrow",
                                Bounds = bounds,
                                Start = line.StartPoint,
                                End = line.EndPoint,
                            };
                        }
                    }
                }
                return null;
            case Polyline polyline:
                return new Snapshot
                {
                    Element = element,
                    Kind = "pen",
                    Bounds = bounds,
                    Points = polyline.Points.ToArray(),
                };
            case Canvas mosaic when IsMosaicCanvas(mosaic):
                var cells = new List<(double X, double Y, double Width, double Height)>();
                foreach (var child in mosaic.Children)
                {
                    if (child is not Rectangle cell) continue;
                    double x = Canvas.GetLeft(cell);
                    double y = Canvas.GetTop(cell);
                    if (double.IsNaN(x)) x = 0;
                    if (double.IsNaN(y)) y = 0;
                    cells.Add((x, y, cell.Width, cell.Height));
                }
                return cells.Count == 0
                    ? null
                    : new Snapshot
                    {
                        Element = element,
                        Kind = "mosaic",
                        Bounds = bounds,
                        Cells = cells.ToArray(),
                    };
            case TextBlock text:
                return new Snapshot
                {
                    Element = element,
                    Kind = "text",
                    Bounds = bounds,
                    FontSize = text.FontSize,
                };
            case Border badge when badge.Tag as string == "step":
                return new Snapshot
                {
                    Element = element,
                    Kind = "step",
                    Bounds = bounds,
                    Diameter = badge.Width,
                    FontSize = (badge.Child as TextBlock)?.FontSize ?? Math.Max(11.0, badge.Width * 0.54),
                };
            default:
                return null;
        }
    }

    public static bool ApplyTransform(Snapshot snapshot, Rect target, Rect limit)
    {
        double srcW = Math.Max(0.001, snapshot.Bounds.Width);
        double srcH = Math.Max(0.001, snapshot.Bounds.Height);
        double scaleX = target.Width / srcW;
        double scaleY = target.Height / srcH;
        double uniformScale = ResolveUniformScale(scaleX, scaleY);

        switch (snapshot.Kind)
        {
            case "rect":
                if (snapshot.Element is not Rectangle rect) return false;
                Canvas.SetLeft(rect, target.X);
                Canvas.SetTop(rect, target.Y);
                rect.Width = Math.Max(1, target.Width);
                rect.Height = Math.Max(1, target.Height);
                return true;
            case "ellipse":
                if (snapshot.Element is not Ellipse ellipse) return false;
                Canvas.SetLeft(ellipse, target.X);
                Canvas.SetTop(ellipse, target.Y);
                ellipse.Width = Math.Max(1, target.Width);
                ellipse.Height = Math.Max(1, target.Height);
                return true;
            case "line":
                if (snapshot.Element is not Line line) return false;
                var lStart = MapPoint(snapshot.Start, snapshot.Bounds, target);
                var lEnd = MapPoint(snapshot.End, snapshot.Bounds, target);
                line.X1 = lStart.X;
                line.Y1 = lStart.Y;
                line.X2 = lEnd.X;
                line.Y2 = lEnd.Y;
                return true;
            case "arrow":
                if (snapshot.Element is not Path path) return false;
                var start = MapPoint(snapshot.Start, snapshot.Bounds, target);
                var end = MapPoint(snapshot.End, snapshot.Bounds, target);
                path.Data = BuildArrowGeometry(start, end, path.StrokeThickness * 3.4);
                return true;
            case "pen":
                if (snapshot.Element is not Polyline polyline) return false;
                polyline.Points.Clear();
                foreach (var p in snapshot.Points)
                {
                    polyline.Points.Add(MapPoint(p, snapshot.Bounds, target));
                }
                return true;
            case "mosaic":
                if (snapshot.Element is not Canvas mosaic) return false;
                int count = Math.Min(mosaic.Children.Count, snapshot.Cells.Length);
                for (int i = 0; i < count; i++)
                {
                    if (mosaic.Children[i] is not Rectangle cell) continue;
                    var source = snapshot.Cells[i];
                    double x = target.X + (source.X - snapshot.Bounds.X) * scaleX;
                    double y = target.Y + (source.Y - snapshot.Bounds.Y) * scaleY;
                    Canvas.SetLeft(cell, x);
                    Canvas.SetTop(cell, y);
                    cell.Width = Math.Max(1.5, source.Width * scaleX);
                    cell.Height = Math.Max(1.5, source.Height * scaleY);
                }
                return true;
            case "text":
                if (snapshot.Element is not TextBlock text) return false;
                text.FontSize = Math.Clamp(snapshot.FontSize * uniformScale, 8, 160);
                text.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                double textW = Math.Max(1, text.DesiredSize.Width);
                double textH = Math.Max(1, text.DesiredSize.Height);
                double tx = Math.Clamp(target.X, limit.Left, Math.Max(limit.Left, limit.Right - textW));
                double ty = Math.Clamp(target.Y, limit.Top, Math.Max(limit.Top, limit.Bottom - textH));
                Canvas.SetLeft(text, tx);
                Canvas.SetTop(text, ty);
                return true;
            case "step":
                if (snapshot.Element is not Border badge) return false;
                double maxDiameter = Math.Max(16, Math.Min(limit.Width, limit.Height));
                double diameter = Math.Clamp(snapshot.Diameter * uniformScale, 16, maxDiameter);
                badge.Width = diameter;
                badge.Height = diameter;
                badge.CornerRadius = new CornerRadius(diameter / 2.0);
                double bx = target.X + (target.Width - diameter) / 2.0;
                double by = target.Y + (target.Height - diameter) / 2.0;
                bx = Math.Clamp(bx, limit.Left, Math.Max(limit.Left, limit.Right - diameter));
                by = Math.Clamp(by, limit.Top, Math.Max(limit.Top, limit.Bottom - diameter));
                Canvas.SetLeft(badge, bx);
                Canvas.SetTop(badge, by);
                if (badge.Child is TextBlock label)
                {
                    label.FontSize = Math.Max(9, snapshot.FontSize * (diameter / Math.Max(1.0, snapshot.Diameter)));
                }
                return true;
            default:
                return false;
        }
    }

    private static double ResolveUniformScale(double scaleX, double scaleY)
    {
        bool xChanged = Math.Abs(scaleX - 1.0) > 1e-4;
        bool yChanged = Math.Abs(scaleY - 1.0) > 1e-4;
        if (xChanged && !yChanged) return scaleX;
        if (yChanged && !xChanged) return scaleY;
        return Math.Min(scaleX, scaleY);
    }

    public static Geometry BuildArrowGeometry(Point start, Point end, double headLen)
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

    private static Point MapPoint(Point point, Rect source, Rect target)
    {
        double sx = target.Width / Math.Max(0.001, source.Width);
        double sy = target.Height / Math.Max(0.001, source.Height);
        return new Point(
            target.X + (point.X - source.X) * sx,
            target.Y + (point.Y - source.Y) * sy);
    }

    private static Rect? FromCanvas(FrameworkElement element, double width, double height)
    {
        if (width <= 0 || height <= 0) return null;
        double left = Canvas.GetLeft(element);
        double top = Canvas.GetTop(element);
        if (double.IsNaN(left)) left = 0;
        if (double.IsNaN(top)) top = 0;
        return new Rect(left, top, width, height);
    }

    private static Rect? GetMosaicBounds(Canvas mosaic)
    {
        double minX = double.MaxValue, minY = double.MaxValue;
        double maxX = double.MinValue, maxY = double.MinValue;
        bool any = false;
        foreach (var child in mosaic.Children)
        {
            if (child is not Rectangle cell) continue;
            double x = Canvas.GetLeft(cell);
            double y = Canvas.GetTop(cell);
            if (double.IsNaN(x)) x = 0;
            if (double.IsNaN(y)) y = 0;
            minX = Math.Min(minX, x);
            minY = Math.Min(minY, y);
            maxX = Math.Max(maxX, x + cell.Width);
            maxY = Math.Max(maxY, y + cell.Height);
            any = true;
        }
        return any ? new Rect(minX, minY, Math.Max(1, maxX - minX), Math.Max(1, maxY - minY)) : null;
    }
}
