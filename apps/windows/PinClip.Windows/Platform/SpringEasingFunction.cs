using System;
using System.Windows.Media.Animation;

namespace PinClip.Windows.Platform;

/// <summary>
/// Damped-spring easing curve.
///
/// Ports the <c>CASpringAnimation</c> physics used by the macOS client
/// (<c>PinMotion.springAnimation</c>) so both platforms share the same hand-feel.
/// All parameters come from <c>DesignTokens.Motion.Spring</c>
/// (generated from <c>shared/design/tokens.json</c>) — never hardcoded here.
/// </summary>
public sealed class SpringEasingFunction : IEasingFunction
{
    /// <summary>Spring period in seconds (tokens.json -> motion.spring.*.response).</summary>
    public double Response { get; set; } = 0.38;

    /// <summary>Damping fraction (tokens.json -> motion.spring.*.damping).</summary>
    public double Damping { get; set; } = 0.68;

    /// <summary>Overshoot amplification (tokens.json -> motion.spring.*.back_amplitude).</summary>
    public double BackAmplitude { get; set; } = 0.35;

    public SpringEasingFunction()
    {
    }

    public SpringEasingFunction(double response, double damping, double backAmplitude)
    {
        Response = response;
        Damping = damping;
        BackAmplitude = backAmplitude;
    }

    private double ResponseSeconds => Math.Max(0.05, Response);
    private double DampingFraction => Math.Clamp(Damping, 0.05, 1.0);

    // Lower effective damping slightly when BackAmplitude > 0 so the spring
    // produces a crisp, visible overshoot while staying a pure C-infinity
    // damped oscillator with Raw(0) == 0.
    private double EffectiveDamping =>
        Math.Clamp(DampingFraction - Math.Max(0.0, BackAmplitude) * 0.32, 0.05, 1.0);

    /// <summary>Raw (un-normalised) spring displacement for a normalized time.</summary>
    private double Raw(double t)
    {
        double omega = 2.0 * Math.PI / ResponseSeconds;
        double zeta = EffectiveDamping;
        if (zeta < 1.0)
        {
            double wd = omega * Math.Sqrt(1.0 - zeta * zeta);
            return 1.0 - Math.Exp(-zeta * omega * t) *
                (Math.Cos(wd * t) + (zeta * omega / wd) * Math.Sin(wd * t));
        }

        // Critically damped / overdamped
        return 1.0 - Math.Exp(-omega * t) * (1.0 + omega * t);
    }

    public double Ease(double normalizedTime)
    {
        double t = Math.Clamp(normalizedTime, 0.0, 1.0);
        if (t <= 0.0) return 0.0;
        if (t >= 1.0) return 1.0;

        // Raw(0) == 0 identically; divide by Raw(1) so Ease(1) == 1 with no end jump.
        double end = Raw(1.0);
        double y = Raw(t);
        return Math.Abs(end) < 1e-6 ? y : y / end;
    }
}
