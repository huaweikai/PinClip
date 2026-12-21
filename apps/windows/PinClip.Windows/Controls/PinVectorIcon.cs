using System;
using System.Collections.Concurrent;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using WpfPath = System.Windows.Shapes.Path;

namespace PinClip.Windows.Controls;

/// <summary>
/// Cross-platform geometric two-layer vector icon backed by <see cref="PinVectorIcons"/>
/// (shared/icons/vectors.json). Renders crisp rounded-stroke paths on a 24x24 Viewbox
/// and automatically plays press compression + per-action multi-part click micro-animations
/// when hosted inside any WPF <see cref="ButtonBase"/>.
/// </summary>
public sealed class PinVectorIcon : Grid
{
    private static readonly ConcurrentDictionary<string, Geometry> GeometryCache = new();

    public static readonly DependencyProperty IconNameProperty =
        DependencyProperty.Register(
            nameof(IconName),
            typeof(string),
            typeof(PinVectorIcon),
            new PropertyMetadata(null, OnIconNameChanged));

    public static readonly DependencyProperty IconSpecProperty =
        DependencyProperty.Register(
            nameof(IconSpec),
            typeof(PinVectorIconSpec),
            typeof(PinVectorIcon),
            new PropertyMetadata(null, OnSpecChanged));

    public static readonly DependencyProperty IconSizeProperty =
        DependencyProperty.Register(
            nameof(IconSize),
            typeof(double),
            typeof(PinVectorIcon),
            new PropertyMetadata(13.5, OnSizeChanged));

    public static readonly DependencyProperty IconBrushProperty =
        DependencyProperty.Register(
            nameof(IconBrush),
            typeof(Brush),
            typeof(PinVectorIcon),
            new PropertyMetadata(null, OnBrushChanged));

    public static readonly DependencyProperty AnimateOnParentButtonClickProperty =
        DependencyProperty.Register(
            nameof(AnimateOnParentButtonClick),
            typeof(bool),
            typeof(PinVectorIcon),
            new PropertyMetadata(true));

    private static readonly DependencyProperty InheritedForegroundProperty =
        DependencyProperty.Register(
            nameof(InheritedForeground),
            typeof(Brush),
            typeof(PinVectorIcon),
            new PropertyMetadata(null, OnBrushChanged));

    private readonly Viewbox _viewbox;
    private readonly Canvas _canvas;
    private readonly WpfPath _basePath;
    private readonly WpfPath _accentPath;

    private readonly ScaleTransform _rootScale = new(1.0, 1.0);
    private readonly RotateTransform _rootRotate = new(0.0);
    private readonly TranslateTransform _rootTranslate = new(0.0, 0.0);

    private readonly TranslateTransform _baseTranslate = new(0.0, 0.0);

    private readonly ScaleTransform _accentScale = new(1.0, 1.0);
    private readonly RotateTransform _accentRotate = new(0.0);
    private readonly TranslateTransform _accentTranslate = new(0.0, 0.0);

    private ButtonBase? _parentButton;

    public PinVectorIcon()
    {
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        IsHitTestVisible = false;
        SnapsToDevicePixels = true;

        var rootGroup = new TransformGroup();
        rootGroup.Children.Add(_rootScale);
        rootGroup.Children.Add(_rootRotate);
        rootGroup.Children.Add(_rootTranslate);

        var accentGroup = new TransformGroup();
        accentGroup.Children.Add(_accentScale);
        accentGroup.Children.Add(_accentRotate);
        accentGroup.Children.Add(_accentTranslate);

        _basePath = new WpfPath
        {
            Width = 24,
            Height = 24,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = _baseTranslate
        };

        _accentPath = new WpfPath
        {
            Width = 24,
            Height = 24,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = accentGroup
        };

        _canvas = new Canvas
        {
            Width = 24,
            Height = 24,
            ClipToBounds = false,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = rootGroup
        };
        _canvas.Children.Add(_basePath);
        _canvas.Children.Add(_accentPath);

        _viewbox = new Viewbox
        {
            Stretch = Stretch.Uniform,
            Width = IconSize,
            Height = IconSize,
            Child = _canvas
        };
        Children.Add(_viewbox);

        SetBinding(InheritedForegroundProperty, new Binding
        {
            Path = new PropertyPath(TextElement.ForegroundProperty),
            RelativeSource = new RelativeSource(RelativeSourceMode.Self)
        });

        Loaded += PinVectorIcon_Loaded;
        Unloaded += PinVectorIcon_Unloaded;
    }

    public PinVectorIcon(PinVectorIconSpec spec, double size = 13.5) : this()
    {
        IconSize = size;
        IconSpec = spec;
    }

    public string? IconName
    {
        get => (string?)GetValue(IconNameProperty);
        set => SetValue(IconNameProperty, value);
    }

    public PinVectorIconSpec? IconSpec
    {
        get => (PinVectorIconSpec?)GetValue(IconSpecProperty);
        set => SetValue(IconSpecProperty, value);
    }

    public double IconSize
    {
        get => (double)GetValue(IconSizeProperty);
        set => SetValue(IconSizeProperty, value);
    }

    public Brush? IconBrush
    {
        get => (Brush?)GetValue(IconBrushProperty);
        set => SetValue(IconBrushProperty, value);
    }

    public bool AnimateOnParentButtonClick
    {
        get => (bool)GetValue(AnimateOnParentButtonClickProperty);
        set => SetValue(AnimateOnParentButtonClickProperty, value);
    }

    private Brush? InheritedForeground => (Brush?)GetValue(InheritedForegroundProperty);

    private static void OnIconNameChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is PinVectorIcon icon)
        {
            icon.IconSpec = PinVectorIcons.ByName(e.NewValue as string);
        }
    }

    private static void OnSpecChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is PinVectorIcon icon)
        {
            icon.ApplySpec();
        }
    }

    private static void OnSizeChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is PinVectorIcon icon && e.NewValue is double sz && sz > 0)
        {
            icon._viewbox.Width = sz;
            icon._viewbox.Height = sz;
        }
    }

    private static void OnBrushChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is PinVectorIcon icon)
        {
            icon.ApplyBrush();
        }
    }

    private void ApplySpec()
    {
        var spec = IconSpec;
        if (spec is null)
        {
            _basePath.Data = null;
            _accentPath.Data = null;
            return;
        }

        double vb = spec.ViewBox > 0 ? spec.ViewBox : 24.0;
        _canvas.Width = vb;
        _canvas.Height = vb;
        _basePath.Width = vb;
        _basePath.Height = vb;
        _accentPath.Width = vb;
        _accentPath.Height = vb;

        _basePath.Data = ParseCached(spec.BasePath);
        _basePath.StrokeThickness = spec.StrokeWidth;

        _accentPath.Data = ParseCached(spec.AccentPath);
        _accentPath.StrokeThickness = spec.FilledAccent ? 0.0 : spec.StrokeWidth;

        ApplyBrush();
    }

    private void ApplyBrush()
    {
        var spec = IconSpec;
        var brush = IconBrush ?? InheritedForeground ?? Brushes.Gray;

        _basePath.Stroke = brush;
        _basePath.Fill = null;

        if (spec?.FilledAccent == true)
        {
            _accentPath.Fill = brush;
            _accentPath.Stroke = null;
        }
        else
        {
            _accentPath.Fill = null;
            _accentPath.Stroke = brush;
        }
    }

    private static Geometry? ParseCached(string? data)
    {
        if (string.IsNullOrWhiteSpace(data)) return null;
        return GeometryCache.GetOrAdd(data, static raw =>
        {
            var g = Geometry.Parse(raw);
            if (g.CanFreeze) g.Freeze();
            return g;
        });
    }

    private void PinVectorIcon_Loaded(object sender, RoutedEventArgs e)
    {
        ApplySpec();
        DetachParentButton();
        if (!AnimateOnParentButtonClick) return;

        var parent = FindAncestorButton(this);
        if (parent is not null)
        {
            _parentButton = parent;
            parent.Click += ParentButton_Click;
            parent.PreviewMouseLeftButtonDown += ParentButton_PreviewMouseLeftButtonDown;
            parent.PreviewMouseLeftButtonUp += ParentButton_PreviewMouseLeftButtonUp;
            parent.MouseLeave += ParentButton_MouseLeave;
        }
    }

    private void PinVectorIcon_Unloaded(object sender, RoutedEventArgs e)
    {
        DetachParentButton();
        StopAllAnimations();
    }

    private void DetachParentButton()
    {
        if (_parentButton is null) return;
        _parentButton.Click -= ParentButton_Click;
        _parentButton.PreviewMouseLeftButtonDown -= ParentButton_PreviewMouseLeftButtonDown;
        _parentButton.PreviewMouseLeftButtonUp -= ParentButton_PreviewMouseLeftButtonUp;
        _parentButton.MouseLeave -= ParentButton_MouseLeave;
        _parentButton = null;
    }

    private static ButtonBase? FindAncestorButton(DependencyObject start)
    {
        DependencyObject? cur = VisualTreeHelper.GetParent(start);
        while (cur is not null)
        {
            if (cur is ButtonBase btn) return btn;
            cur = VisualTreeHelper.GetParent(cur);
        }
        return null;
    }

    private void ParentButton_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        AnimatePress(down: true);
    }

    private void ParentButton_PreviewMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        AnimatePress(down: false);
    }

    private void ParentButton_MouseLeave(object sender, MouseEventArgs e)
    {
        AnimatePress(down: false);
    }

    private void ParentButton_Click(object sender, RoutedEventArgs e)
    {
        if (IconSpec?.Id == PinVectorIcons.Check.Id) return;
        PlayClickAnimation();
    }

    private void AnimatePress(bool down)
    {
        if (!PinMotion.AllowsTransform) return;

        double target = down ? 0.85 : 1.0;
        var dur = down ? PinMotion.Instant : PinMotion.Normal;
        IEasingFunction easing = down ? PinMotion.Snappy() : PinMotion.Bouncy();

        _rootScale.ScaleX = target;
        _rootScale.ScaleY = target;

        var ax = new DoubleAnimation(target, dur) { EasingFunction = easing, FillBehavior = FillBehavior.Stop };
        var ay = new DoubleAnimation(target, dur) { EasingFunction = easing, FillBehavior = FillBehavior.Stop };
        _rootScale.BeginAnimation(ScaleTransform.ScaleXProperty, ax, HandoffBehavior.SnapshotAndReplace);
        _rootScale.BeginAnimation(ScaleTransform.ScaleYProperty, ay, HandoffBehavior.SnapshotAndReplace);
    }

    public void StopAllAnimations()
    {
        _rootScale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
        _rootScale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
        _rootRotate.BeginAnimation(RotateTransform.AngleProperty, null);
        _rootTranslate.BeginAnimation(TranslateTransform.XProperty, null);
        _rootTranslate.BeginAnimation(TranslateTransform.YProperty, null);
        _baseTranslate.BeginAnimation(TranslateTransform.XProperty, null);
        _accentScale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
        _accentScale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
        _accentRotate.BeginAnimation(RotateTransform.AngleProperty, null);
        _accentTranslate.BeginAnimation(TranslateTransform.XProperty, null);
        _accentTranslate.BeginAnimation(TranslateTransform.YProperty, null);

        _rootScale.ScaleX = 1.0;
        _rootScale.ScaleY = 1.0;
        _rootRotate.Angle = 0.0;
        _rootTranslate.X = 0.0;
        _rootTranslate.Y = 0.0;
        _baseTranslate.X = 0.0;
        _accentScale.ScaleX = 1.0;
        _accentScale.ScaleY = 1.0;
        _accentRotate.Angle = 0.0;
        _accentTranslate.X = 0.0;
        _accentTranslate.Y = 0.0;
    }

    /// <summary>Plays the semantic multi-part click micro-animation matching macOS.</summary>
    public void PlayClickAnimation()
    {
        if (!PinMotion.AllowsTransform || IconSpec is null) return;
        var dur = PinMotion.Normal.TimeSpan;

        switch (IconSpec.Motion)
        {
            case PinIconMotionKind.Copy:
                PlayKeyframes(_accentTranslate, TranslateTransform.XProperty, dur, (0, 0), (0.38, 2.2), (0.75, -0.5), (1.0, 0));
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, dur, (0, 0), (0.38, -2.2), (0.75, 0.5), (1.0, 0));
                PlayKeyframes(_rootScale, ScaleTransform.ScaleXProperty, dur, (0, 1.0), (0.42, 1.14), (1.0, 1.0));
                PlayKeyframes(_rootScale, ScaleTransform.ScaleYProperty, dur, (0, 1.0), (0.42, 1.14), (1.0, 1.0));
                break;

            case PinIconMotionKind.Blink:
                PlayKeyframes(_rootScale, ScaleTransform.ScaleYProperty, TimeSpan.FromMilliseconds(dur.TotalMilliseconds * 1.1),
                    (0, 1.0), (0.35, 0.16), (0.72, 1.1), (1.0, 1.0));
                break;

            case PinIconMotionKind.Wiggle:
                var wiggleDur = TimeSpan.FromMilliseconds(dur.TotalMilliseconds * 1.25);
                PlayKeyframes(_accentRotate, RotateTransform.AngleProperty, wiggleDur, (0, 0), (0.28, -15), (0.58, 10), (0.82, -5), (1.0, 0));
                PlayKeyframes(_accentTranslate, TranslateTransform.XProperty, wiggleDur, (0, 0), (0.35, 1.4), (0.7, -1.0), (1.0, 0));
                break;

            case PinIconMotionKind.Tilt:
                PlayKeyframes(_accentRotate, RotateTransform.AngleProperty, dur, (0, 0), (0.35, -10), (0.72, 7), (1.0, 0));
                PlayKeyframes(_rootScale, ScaleTransform.ScaleXProperty, dur, (0, 1.0), (0.45, 1.16), (1.0, 1.0));
                PlayKeyframes(_rootScale, ScaleTransform.ScaleYProperty, dur, (0, 1.0), (0.45, 1.16), (1.0, 1.0));
                break;

            case PinIconMotionKind.Pin:
                var pinDur = TimeSpan.FromMilliseconds(dur.TotalMilliseconds * 1.2);
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, pinDur, (0, 0), (0.35, -3.2), (0.72, 1.4), (1.0, 0));
                PlayKeyframes(_accentRotate, RotateTransform.AngleProperty, pinDur, (0, 0), (0.35, -16), (0.75, 4), (1.0, 0));
                break;

            case PinIconMotionKind.Trash:
                var trashDur = TimeSpan.FromMilliseconds(dur.TotalMilliseconds * 1.25);
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, trashDur, (0, 0), (0.32, -3.0), (0.68, -1.6), (1.0, 0));
                PlayKeyframes(_accentRotate, RotateTransform.AngleProperty, trashDur, (0, 0), (0.32, -16), (0.68, 7), (1.0, 0));
                PlayKeyframes(_baseTranslate, TranslateTransform.XProperty, trashDur, (0, 0), (0.25, -1.4), (0.55, 1.4), (0.8, -0.6), (1.0, 0));
                break;

            case PinIconMotionKind.Launch:
                var launchDur = TimeSpan.FromMilliseconds(dur.TotalMilliseconds * 1.15);
                PlayKeyframes(_accentTranslate, TranslateTransform.XProperty, launchDur, (0, 0), (0.42, 3.4), (0.78, -0.5), (1.0, 0));
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, launchDur, (0, 0), (0.42, -3.4), (0.78, 0.5), (1.0, 0));
                break;

            case PinIconMotionKind.Drop:
                var dropDur = TimeSpan.FromMilliseconds(dur.TotalMilliseconds * 1.15);
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, dropDur, (0, 0), (0.42, 3.2), (0.78, -0.8), (1.0, 0));
                break;

            case PinIconMotionKind.TiltLeft:
                PlayKeyframes(_rootRotate, RotateTransform.AngleProperty, dur, (0, 0), (0.42, -26), (0.78, 6), (1.0, 0));
                break;

            case PinIconMotionKind.TiltRight:
                PlayKeyframes(_rootRotate, RotateTransform.AngleProperty, dur, (0, 0), (0.42, 26), (0.78, -6), (1.0, 0));
                break;

            case PinIconMotionKind.Spin:
                var spin = new DoubleAnimation(0, -360, TimeSpan.FromMilliseconds(PinMotion.Slow.TimeSpan.TotalMilliseconds * 1.2))
                {
                    EasingFunction = PinMotion.Snappy(),
                    FillBehavior = FillBehavior.Stop
                };
                _rootRotate.BeginAnimation(RotateTransform.AngleProperty, spin, HandoffBehavior.SnapshotAndReplace);
                break;

            case PinIconMotionKind.Flip:
                var flip = new DoubleAnimation(0, 180, dur)
                {
                    EasingFunction = PinMotion.Snappy(),
                    FillBehavior = FillBehavior.Stop
                };
                _rootRotate.BeginAnimation(RotateTransform.AngleProperty, flip, HandoffBehavior.SnapshotAndReplace);
                break;

            case PinIconMotionKind.NudgeUp:
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, dur, (0, 0), (0.42, -3.4), (0.78, 0.6), (1.0, 0));
                break;

            case PinIconMotionKind.NudgeDown:
                PlayKeyframes(_accentTranslate, TranslateTransform.YProperty, dur, (0, 0), (0.42, 3.4), (0.78, -0.6), (1.0, 0));
                break;

            case PinIconMotionKind.Bounce:
            default:
                PlayKeyframes(_rootScale, ScaleTransform.ScaleXProperty, dur, (0, 1.0), (0.4, 1.18), (0.75, 0.94), (1.0, 1.0));
                PlayKeyframes(_rootScale, ScaleTransform.ScaleYProperty, dur, (0, 1.0), (0.4, 1.18), (0.75, 0.94), (1.0, 1.0));
                break;
        }
    }

    private static void PlayKeyframes(
        Animatable target,
        DependencyProperty property,
        TimeSpan duration,
        params (double Percent, double Value)[] frames)
    {
        var kf = new DoubleAnimationUsingKeyFrames
        {
            Duration = duration,
            FillBehavior = FillBehavior.Stop
        };
        var ease = PinMotion.Snappy();
        for (int i = 0; i < frames.Length; i++)
        {
            var (pct, val) = frames[i];
            kf.KeyFrames.Add(i == 0
                ? new EasingDoubleKeyFrame(val, KeyTime.FromPercent(pct))
                : new EasingDoubleKeyFrame(val, KeyTime.FromPercent(pct), ease));
        }
        target.BeginAnimation(property, kf, HandoffBehavior.SnapshotAndReplace);
    }
}
