using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using Cursors = System.Windows.Input.Cursors;
using StackTokens = PinClip.Windows.Generated.DesignTokens.PasteStack;
using Orientation = System.Windows.Controls.Orientation;

namespace PinClip.Windows.Windows;

/// <summary>
/// Non-activating bottom-center Vivid Glass floating HUD for sequential Paste Stack (FIFO / LIFO).
/// Uses WS_EX_NOACTIVATE + WM_MOUSEACTIVATE (MA_NOACTIVATE) so clicking Paste Next / Skip / Order / Pause
/// never steals focus from the target application.
/// </summary>
public sealed class PasteStackWindow : Window
{
    private const int GWL_EXSTYLE = -20;
    private const int WS_EX_NOACTIVATE = 0x08000000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int WM_MOUSEACTIVATE = 0x0021;
    private const int MA_NOACTIVATE = 3;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    private readonly Action _onPasteNext;
    private readonly Action _onSkip;
    private readonly Action _onToggleRecording;
    private readonly Action _onToggleOrder;
    private readonly Action _onClear;
    private readonly Action _onClose;

    private readonly System.Windows.Controls.Button _recordBtn;
    private readonly TextBlock _titleText;
    private readonly Border _countBadge;
    private readonly TextBlock _countText;
    private readonly System.Windows.Controls.Button _orderBtn;
    private readonly Border _hotkeyBadge;
    private readonly TextBlock _hotkeyText;
    private readonly System.Windows.Controls.Button _skipBtn;
    private readonly System.Windows.Controls.Button _clearBtn;
    private readonly System.Windows.Controls.Button _closeBtn;
    private readonly TextBlock _previewText;
    private readonly System.Windows.Controls.Button _pasteNextBtn;
    private readonly Border _card;

    private PasteStackSnapshot _snapshot;
    private bool _hasHotkey;
    private bool _positioned;

    public PasteStackWindow(
        PasteStackSnapshot snapshot,
        bool hasHotkey,
        Action onPasteNext,
        Action onSkip,
        Action onToggleRecording,
        Action onToggleOrder,
        Action onClear,
        Action onClose)
    {
        _snapshot = snapshot;
        _hasHotkey = hasHotkey;
        _onPasteNext = onPasteNext;
        _onSkip = onSkip;
        _onToggleRecording = onToggleRecording;
        _onToggleOrder = onToggleOrder;
        _onClear = onClear;
        _onClose = onClose;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = System.Windows.Media.Brushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        var (workArea, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
        Width = Math.Min(StackTokens.Width + DesignTokens.Space.S4 * 2, workArea.Width);
        Height = StackTokens.Height + DesignTokens.Space.S4 * 2;

        _recordBtn = MakeIconButton(PinClipIcons.StackRecord);
        _recordBtn.Click += (_, _) => _onToggleRecording();

        _titleText = new TextBlock
        {
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Margin = new Thickness(DesignTokens.Space.S1, 0, DesignTokens.Space.S1, 0)
        };
        _titleText.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");

        _countText = new TextBlock
        {
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        };
        _countText.SetResourceReference(TextBlock.ForegroundProperty, "PinAccentBrush");
        _countBadge = new Border
        {
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(6, 2, 6, 2),
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = _countText
        };
        _countBadge.SetResourceReference(Border.BackgroundProperty, "PinAccentSoftBrush");

        _orderBtn = new System.Windows.Controls.Button
        {
            FontSize = 10.5,
            FontWeight = FontWeights.SemiBold,
            Padding = new Thickness(7, 2, 7, 2),
            Margin = new Thickness(0, 0, 6, 0),
            BorderThickness = new Thickness(1),
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center
        };
        _orderBtn.SetResourceReference(System.Windows.Controls.Control.BackgroundProperty, "PinCardRestBrush");
        _orderBtn.SetResourceReference(System.Windows.Controls.Control.BorderBrushProperty, "PinBorderBrush");
        _orderBtn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "PinTextSecondaryBrush");
        _orderBtn.Click += (_, _) => _onToggleOrder();

        _hotkeyText = new TextBlock
        {
            FontSize = 10,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        };
        _hotkeyText.SetResourceReference(TextBlock.ForegroundProperty, "PinTextTertiaryBrush");
        _hotkeyBadge = new Border
        {
            CornerRadius = new CornerRadius(5),
            Padding = new Thickness(6, 2, 6, 2),
            VerticalAlignment = VerticalAlignment.Center,
            Child = _hotkeyText
        };
        _hotkeyBadge.SetResourceReference(Border.BackgroundProperty, "PinKeycapBrush");

        _skipBtn = MakeIconButton(PinClipIcons.StackSkip);
        _skipBtn.Click += (_, _) => _onSkip();
        _clearBtn = MakeIconButton(PinClipIcons.Trash);
        _clearBtn.Click += (_, _) => _onClear();
        _closeBtn = MakeIconButton(PinClipIcons.Dismiss);
        _closeBtn.Click += (_, _) => _onClose();

        var topGrid = new Grid { Margin = new Thickness(0, 0, 0, DesignTokens.Space.S2) };
        topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leftGroup = new Grid { VerticalAlignment = VerticalAlignment.Center };
        leftGroup.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        leftGroup.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (int index = 0; index < 3; index++)
            leftGroup.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        UIElement[] leadingControls = [_recordBtn, _titleText, _countBadge, _orderBtn, _hotkeyBadge];
        for (int index = 0; index < leadingControls.Length; index++)
        {
            Grid.SetColumn(leadingControls[index], index);
            leftGroup.Children.Add(leadingControls[index]);
        }
        Grid.SetColumn(leftGroup, 0);

        var rightGroup = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center
        };
        rightGroup.Children.Add(_skipBtn);
        rightGroup.Children.Add(_clearBtn);
        rightGroup.Children.Add(_closeBtn);
        Grid.SetColumn(rightGroup, 1);

        topGrid.Children.Add(leftGroup);
        topGrid.Children.Add(rightGroup);

        _previewText = new TextBlock
        {
            FontSize = 12,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(2, 0, 10, 0)
        };
        _previewText.SetResourceReference(TextBlock.ForegroundProperty, "PinTextSecondaryBrush");

        _pasteNextBtn = new System.Windows.Controls.Button
        {
            FontSize = 11.5,
            FontWeight = FontWeights.SemiBold,
            Padding = new Thickness(12, 5, 12, 5),
            BorderThickness = new Thickness(0),
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center
        };
        _pasteNextBtn.SetResourceReference(System.Windows.Controls.Control.BackgroundProperty, "PinAccentFillBrush");
        _pasteNextBtn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "PinTextOnaccentBrush");
        _pasteNextBtn.Click += (_, _) => _onPasteNext();

        var bottomGrid = new Grid();
        bottomGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bottomGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_previewText, 0);
        Grid.SetColumn(_pasteNextBtn, 1);
        bottomGrid.Children.Add(_previewText);
        bottomGrid.Children.Add(_pasteNextBtn);

        var body = new StackPanel();
        body.Children.Add(topGrid);
        body.Children.Add(bottomGrid);

        _card = new Border
        {
            CornerRadius = new CornerRadius(DesignTokens.Radius.Window),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(DesignTokens.Space.S3, DesignTokens.Space.S2, DesignTokens.Space.S3, DesignTokens.Space.S2),
            Margin = new Thickness(DesignTokens.Space.S4),
            Child = body
        };
        _card.SetResourceReference(Border.BackgroundProperty, "PinSurfaceSolidBrush");
        _card.SetResourceReference(Border.BorderBrushProperty, "PinBorderStrongBrush");
        _card.Effect = new System.Windows.Media.Effects.DropShadowEffect
        {
            BlurRadius = DesignTokens.Shadow.FloatBlur,
            ShadowDepth = DesignTokens.Shadow.FloatY,
            Opacity = DesignTokens.Shadow.FloatOpacity,
            Color = Colors.Black
        };
        _card.MouseLeftButtonDown += Card_MouseLeftButtonDown;

        Content = _card;

        SourceInitialized += OnSourceInitialized;
        Loaded += (_, _) =>
        {
            if (!_positioned)
            {
                _positioned = true;
                PositionAtBottomCenter();
            }
        };

        UpdateState(snapshot, hasHotkey);
    }

    private static System.Windows.Controls.Button MakeIconButton(string glyph)
    {
        var btn = new System.Windows.Controls.Button
        {
            Content = new TextBlock
            {
                Text = glyph,
                FontSize = StackTokens.IconSize,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            },
            Width = DesignTokens.Space.S6,
            Height = DesignTokens.Space.S6,
            Margin = new Thickness(2, 0, 0, 0),
            Padding = new Thickness(0),
            Background = System.Windows.Media.Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Cursor = Cursors.Hand,
            VerticalAlignment = VerticalAlignment.Center
        };
        btn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "PinTextSecondaryBrush");
        btn.SetResourceReference(System.Windows.Controls.Control.FontFamilyProperty, "PinIconFont");
        return btn;
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        int exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        _ = SetWindowLong(hwnd, GWL_EXSTYLE, exStyle | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW);
        HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);
    }

    private static IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_MOUSEACTIVATE)
        {
            handled = true;
            return new IntPtr(MA_NOACTIVATE);
        }
        return IntPtr.Zero;
    }

    private void Card_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is DependencyObject d)
        {
            var cur = d;
            while (cur is not null)
            {
                if (cur is System.Windows.Controls.Primitives.ButtonBase) return;
                cur = VisualTreeHelper.GetParent(cur);
            }
        }
        try { DragMove(); } catch { /* ignore */ }
    }

    private void PositionAtBottomCenter()
    {
        var (work, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
        Left = Math.Round(work.Left + (work.Width - ActualWidth) * 0.5);
        Top = Math.Round(work.Bottom - ActualHeight - StackTokens.BottomOffset + DesignTokens.Space.S4);
    }

    public void RefreshLocalizedText() => UpdateState(_snapshot, _hasHotkey);

    public void UpdateState(PasteStackSnapshot snapshot, bool hasHotkey)
    {
        _snapshot = snapshot;
        _hasHotkey = hasHotkey;

        _titleText.Text = L10n.StackTitle;
        _countText.Text = $"{snapshot.Count} {L10n.StackItemsUnit}";

        if (_recordBtn.Content is TextBlock recTb)
        {
            recTb.Text = snapshot.Recording ? PinClipIcons.StackRecord : PinClipIcons.StackResume;
        }
        _recordBtn.SetResourceReference(
            System.Windows.Controls.Control.ForegroundProperty,
            snapshot.Recording ? "PinDangerBrush" : "PinTextTertiaryBrush");
        _recordBtn.ToolTip = snapshot.Recording ? L10n.StackRecordingTooltip : L10n.StackPausedTooltip;

        bool isFifo = string.Equals(snapshot.Order, "fifo", StringComparison.OrdinalIgnoreCase);
        _orderBtn.Content = isFifo ? L10n.StackFifo : L10n.StackLifo;
        _orderBtn.ToolTip = isFifo ? L10n.StackFifoTooltip : L10n.StackLifoTooltip;

        _hotkeyText.Text = L10n.StackHotkeyWin;
        _hotkeyBadge.Visibility = hasHotkey ? Visibility.Visible : Visibility.Collapsed;

        _skipBtn.ToolTip = L10n.StackSkip;
        _clearBtn.ToolTip = L10n.StackClear;
        _closeBtn.ToolTip = L10n.StackClose;

        bool hasItems = snapshot.Count > 0;
        _skipBtn.IsEnabled = hasItems;
        _clearBtn.IsEnabled = hasItems;
        _pasteNextBtn.IsEnabled = hasItems;
        _pasteNextBtn.Opacity = hasItems ? 1.0 : 0.45;
        _pasteNextBtn.Content = L10n.StackPasteNext;

        if (snapshot.NextItem is { } next)
        {
            string desc = string.Equals(next.Kind, "image", StringComparison.OrdinalIgnoreCase)
                ? $"{L10n.StackImageTag} {next.Preview}"
                : next.Preview;
            _previewText.Text = $"{L10n.StackNextPrefix}{desc}";
        }
        else
        {
            _previewText.Text = L10n.StackEmptyHintWin;
        }
    }
}
