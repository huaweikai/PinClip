using System;
using System.Windows.Media.Animation;

namespace PinClip.Windows.Platform;

/// <summary>
/// Cubic-bezier easing curve (CSS-style) for WPF.
///
/// WPF ships only the classic easing set (BackEase, BounceEase, ...), so the
/// <c>spring.*.bezier</c> control points from <c>shared/design/tokens.json</c>
/// are evaluated here with the standard Newton-Raphson solve.
/// </summary>
public sealed class CubicBezierEasingFunction : IEasingFunction
{
    /// <summary>First control point x (tokens.json -> motion.spring.*.bezier).</summary>
    public double X1 { get; set; } = 0.25;

    /// <summary>First control point y.</summary>
    public double Y1 { get; set; } = 0.1;

    /// <summary>Second control point x.</summary>
    public double X2 { get; set; } = 0.25;

    /// <summary>Second control point y.</summary>
    public double Y2 { get; set; } = 1.0;

    public CubicBezierEasingFunction()
    {
    }

    public CubicBezierEasingFunction(double x1, double y1, double x2, double y2)
    {
        X1 = x1;
        Y1 = y1;
        X2 = x2;
        Y2 = y2;
    }

    public double Ease(double normalizedTime)
    {
        double t = Math.Clamp(normalizedTime, 0.0, 1.0);
        if (t <= 0.0) return 0.0;
        if (t >= 1.0) return 1.0;

        // Newton-Raphson: find the curve parameter u where x(u) == t.
        double u = t;
        for (int i = 0; i < 8; i++)
        {
            double slope = Slope(u, X1, X2);
            if (Math.Abs(slope) < 1e-6) break;
            double error = Curve(u, X1, X2) - t;
            u -= error / slope;
            u = Math.Clamp(u, 0.0, 1.0);
        }

        return Curve(u, Y1, Y2);
    }

    private static double Curve(double t, double p1, double p2)
    {
        double c = 3.0 * p1;
        double b = 3.0 * (p2 - p1) - c;
        double a = 1.0 - c - b;
        return ((a * t + b) * t + c) * t;
    }

    private static double Slope(double t, double p1, double p2)
    {
        double c = 3.0 * p1;
        double b = 3.0 * (p2 - p1) - c;
        double a = 1.0 - c - b;
        return (3.0 * a * t + 2.0 * b) * t + c;
    }
}
