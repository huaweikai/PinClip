using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Animation;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;

namespace PinClip.Windows.Controls;

/// <summary>One entry of a <see cref="PinSegmented"/> control.</summary>
public sealed class PinSegmentItem
{
    public string Key { get; }
    public string Label { get; }

    public PinSegmentItem(string key, string label)
    {
        Key = key;
        Label = label;
    }
}

/// <summary>
/// Capsule segmented control with the ⭐2 aurora indicator — a single gradient
/// block that springs between the options.
/// Spec: docs/design-overhaul.md §2.3 (⭐2) + §3 (<c>PinSegmented</c>).
/// </summary>
public sealed class PinSegmented : Grid
{
    private readonly Border _track = new();
    private readonly Canvas _canvas = new();
    private readonly Border _indicator = new();
    private readonly StackPanel _stack = new();
    private readonly List<RadioButton> _buttons = new();
    private readonly Dictionary<RadioButton, string> _keys = new();
    private readonly string _groupName = $"PinSegment_{Guid.NewGuid():N}";

    private string _selectedKey = string.Empty;
    private bool _indicatorReady;
    private bool _suppressLayout;

    public PinSegmented()
    {
        _track.CornerRadius = new CornerRadius(DesignTokens.Radius.Control + 2);
        _track.SetResourceReference(Border.BackgroundProperty, "PinPillTrackBrush");

        _indicator.CornerRadius = new CornerRadius(DesignTokens.Radius.Control);
        _indicator.Background = PinBrushes.Aurora();
        _indicator.Opacity = 0.0;

        _stack.Orientation = Orientation.Horizontal;
        _stack.HorizontalAlignment = HorizontalAlignment.Center;
        _stack.VerticalAlignment = VerticalAlignment.Center;

        Children.Add(_track);
        Children.Add(_canvas);
        Children.Add(_stack);

        _canvas.Children.Add(_indicator);

        _stack.LayoutUpdated += (_, _) => UpdateIndicator(animated: _indicatorReady);
        Loaded += (_, _) =>
        {
            RefreshAuroraBrush();
            ThemeService.ThemeChanged += RefreshAuroraBrush;
        };
        Unloaded += (_, _) => ThemeService.ThemeChanged -= RefreshAuroraBrush;
    }

    private void RefreshAuroraBrush() => _indicator.Background = PinBrushes.Aurora();

    /// <summary>Raised whenever the selected option changes.</summary>
    public event Action<string>? SelectionChanged;

    /// <summary>The option buttons (exposed for tooling / preview).</summary>
    public IReadOnlyList<RadioButton> Buttons => _buttons;

    /// <summary>Rebuilds the control from the given options.</summary>
    public void SetItems(IEnumerable<PinSegmentItem> items)
    {
        _suppressLayout = true;
        try
        {
            _stack.Children.Clear();
            _buttons.Clear();
            _keys.Clear();

            foreach (PinSegmentItem item in items)
            {
                var button = CreateButton(item);
                _buttons.Add(button);
                _keys[button] = item.Key;
                _stack.Children.Add(button);
            }
        }
        finally
        {
            _suppressLayout = false;
        }

        // Reset the selection so the caller can re-apply it to the fresh buttons.
        _selectedKey = string.Empty;
        _indicatorReady = false;
        UpdateIndicator(animated: false);
    }

    public string SelectedKey
    {
        get => _selectedKey;
        set
        {
            if (_selectedKey == value) return;
            _selectedKey = value;

            foreach (RadioButton button in _buttons)
            {
                bool isSelected = _keys.TryGetValue(button, out string? key) && key == value;
                if (button.IsChecked != isSelected)
                {
                    button.IsChecked = isSelected;
                }
            }

            UpdateIndicator(animated: true);
            SelectionChanged?.Invoke(value);
        }
    }

    private RadioButton CreateButton(PinSegmentItem item)
    {
        // RadioButton (not ToggleButton): a radio can never be unchecked by
        // clicking it again, so the aurora indicator always has a target.
        var button = new RadioButton
        {
            Content = new TextBlock { Text = item.Label },
            GroupName = _groupName,
            Focusable = false,
            Padding = new Thickness(12, 0, 12, 0),
            MinHeight = 24,
            // The WPF theme (Application.ThemeMode -> Fluent) puts MinWidth=120 on
            // every RadioButton. This control owns its own template, so it must own
            // its metrics too — otherwise 4 chips x 120pt overflow the panel row
            // and push the last tab (and the count badge) out of the window.
            MinWidth = 0,
            HorizontalAlignment = HorizontalAlignment.Left,
            HorizontalContentAlignment = HorizontalAlignment.Center,
            VerticalContentAlignment = VerticalAlignment.Center,
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            Template = CreateToggleTemplate()
        };

        button.SetResourceReference(Control.ForegroundProperty, "PinTextSecondaryBrush");

        button.Checked += (_, _) =>
        {
            if (_keys.TryGetValue(button, out string? key))
            {
                button.SetResourceReference(Control.ForegroundProperty, "PinTextOnaccentBrush");
                if (_selectedKey != key)
                {
                    _selectedKey = key;
                    UpdateIndicator(animated: true);
                    SelectionChanged?.Invoke(key);
                }
            }
        };

        button.Unchecked += (_, _) =>
        {
            button.SetResourceReference(Control.ForegroundProperty, "PinTextSecondaryBrush");
        };

        return button;
    }

    private static ControlTemplate CreateToggleTemplate()
    {
        var template = new ControlTemplate(typeof(RadioButton));

        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(DesignTokens.Radius.Control));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);
        border.SetValue(Border.PaddingProperty, new Thickness(12, 0, 12, 0));

        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(ContentPresenter.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        presenter.SetValue(ContentPresenter.VerticalAlignmentProperty, VerticalAlignment.Center);

        border.AppendChild(presenter);
        template.VisualTree = border;
        return template;
    }

    private void UpdateIndicator(bool animated)
    {
        if (_suppressLayout) return;

        RadioButton? selected = null;
        foreach (RadioButton button in _buttons)
        {
            if (button.IsChecked == true)
            {
                selected = button;
                break;
            }
        }

        if (selected is null || selected.ActualWidth <= 0)
        {
            _indicator.Opacity = 0.0;
            return;
        }

        Point origin;
        try
        {
            origin = selected.TransformToAncestor(this).Transform(new Point(0, 0));
        }
        catch (InvalidOperationException)
        {
            return;
        }

        double left = origin.X;
        double top = origin.Y;

        double currentLeft = Canvas.GetLeft(_indicator);
        double currentTop = Canvas.GetTop(_indicator);

        // Bail out when nothing moved — writing Canvas.Left again would
        // re-trigger layout on every pass.
        if (Math.Abs(currentLeft - left) < 0.5 &&
            Math.Abs(currentTop - top) < 0.5 &&
            Math.Abs(_indicator.Width - selected.ActualWidth) < 0.5 &&
            Math.Abs(_indicator.Height - selected.ActualHeight) < 0.5)
        {
            // Nothing moved — keep the indicator visible and skip the write
            // (writing Canvas.Left again would re-trigger layout every pass).
            _indicator.Opacity = 1.0;
            return;
        }

        _indicator.Width = selected.ActualWidth;
        _indicator.Height = selected.ActualHeight;
        Canvas.SetLeft(_indicator, left);
        Canvas.SetTop(_indicator, top);
        _indicatorReady = true;

        bool canAnimate = animated
            && PinMotion.AllowsTransform
            && !double.IsNaN(currentLeft)
            && !double.IsNaN(currentTop);

        if (!canAnimate)
        {
            _indicator.Opacity = 1.0;
            _indicator.RenderTransform = null;
            return;
        }

        var translate = _indicator.RenderTransform as TranslateTransform ?? new TranslateTransform();
        _indicator.RenderTransform = translate;

        double dx = currentLeft - left;
        double dy = currentTop - top;

        // Resting offset must be 0 — the animation runs from the old position
        // back to the new one, and FillBehavior.Stop falls back to this value.
        translate.X = 0.0;
        translate.Y = 0.0;

        var ease = PinMotion.Snappy();
        var animX = new DoubleAnimation(dx, 0.0, PinMotion.Normal)
        {
            EasingFunction = ease,
            FillBehavior = FillBehavior.Stop
        };
        var animY = new DoubleAnimation(dy, 0.0, PinMotion.Normal)
        {
            EasingFunction = ease,
            FillBehavior = FillBehavior.Stop
        };

        _indicator.BeginAnimation(OpacityProperty, null);
        _indicator.Opacity = 1.0;
        translate.BeginAnimation(TranslateTransform.XProperty, animX);
        translate.BeginAnimation(TranslateTransform.YProperty, animY);
    }
}
