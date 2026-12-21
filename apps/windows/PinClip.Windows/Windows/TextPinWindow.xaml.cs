using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;

namespace PinClip.Windows.Windows;

public partial class TextPinWindow : Window
{
    private readonly string _rawText;
    private readonly bool _isCode;
    private double _fontSize;
    private bool _semiTransparent;
    private bool _autoDimmedForClickThrough;
    private bool _clickThrough;
    private HwndSource? _hwndSource;

    public event Action<TextPinWindow, bool>? ClickThroughChanged;

    public TextPinWindow(string text, bool isCode)
    {
        InitializeComponent();
        _rawText = text;
        _isCode = isCode;
        _fontSize = isCode ? 12.0 : 13.0;

        ContentTextBox.Text = text;
        ContentTextBox.FontFamily = (System.Windows.Media.FontFamily)FindResource(isCode ? "PinMonoFont" : "PinUiFont");
        ContentTextBox.FontSize = _fontSize;

        var lines = text.Split('\n');
        int maxLineChars = lines.Length > 0 ? lines.Max(l => l.Length) : 20;
        Width = Math.Round(Math.Clamp(maxLineChars * (isCode ? 7.6 : 8.2) + 56, 280, 560));
        Height = Math.Round(Math.Clamp(lines.Length * 19 + 72, 128, 420));

        var (workArea, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
        Left = Math.Round(workArea.Left + (workArea.Width - Width) / 2.0);
        Top = Math.Round(workArea.Top + (workArea.Height - Height) / 2.0);

        RefreshLocalizedText();

        Loaded += (_, _) =>
        {
            _hwndSource = PresentationSource.FromVisual(this) as HwndSource;
            _hwndSource?.AddHook(WndProc);
        };
    }

    protected override void OnClosed(EventArgs e)
    {
        _hwndSource?.RemoveHook(WndProc);
        _hwndSource = null;
        if (_clickThrough)
        {
            _clickThrough = false;
            ClickThroughChanged?.Invoke(this, false);
        }
        HudToast.Teardown();
        base.OnClosed(e);
    }

    public void RefreshLocalizedText()
    {
        TitleLabel.Text = L10n.PinTextTitle;
        OpacityBtn.ToolTip = L10n.PinToggleOpacity;
        ClickThroughBtn.ToolTip = L10n.PinClickThrough;
        CopyBtn.ToolTip = L10n.CommonCopy;
        CloseBtn.ToolTip = L10n.PinClose;
    }

    public void SetClickThrough(bool enabled)
    {
        if (_clickThrough == enabled) return;
        _clickThrough = enabled;
        if (enabled)
        {
            if (!_semiTransparent)
            {
                _semiTransparent = true;
                _autoDimmedForClickThrough = true;
                Opacity = 0.68;
            }
            FrameBorder.SetResourceReference(Border.BorderBrushProperty, "PinAccentBrush");
        }
        else
        {
            if (_autoDimmedForClickThrough)
            {
                _autoDimmedForClickThrough = false;
                _semiTransparent = false;
                Opacity = 1.0;
            }
            FrameBorder.SetResourceReference(Border.BorderBrushProperty, "PinBorderStrongBrush");
        }
        ClickThroughBtn.ToolTip = enabled ? L10n.PinUnlockClickThrough : L10n.PinClickThrough;
        ClickThroughChanged?.Invoke(this, enabled);
        HudToast.Show(enabled ? L10n.PinClickThroughOnWin : L10n.PinClickThroughOff, "\uE8B0");
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        const int WmNcHitTest = 0x0084;
        if (msg == WmNcHitTest && _clickThrough)
        {
            long lp = lParam.ToInt64();
            int screenX = (short)(lp & 0xFFFF);
            int screenY = (short)((lp >> 16) & 0xFFFF);
            try
            {
                var local = HeaderActionsPanel.PointFromScreen(new System.Windows.Point(screenX, screenY));
                if (local.X >= 0 && local.Y >= 0 && local.X <= HeaderActionsPanel.ActualWidth && local.Y <= HeaderActionsPanel.ActualHeight)
                {
                    return IntPtr.Zero;
                }
            }
            catch
            {
                // Fall through to transparent.
            }
            handled = true;
            return new IntPtr(-1); // HTTRANSPARENT
        }
        return IntPtr.Zero;
    }

    private void Header_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2)
        {
            Close();
            return;
        }
        try { DragMove(); } catch { }
    }

    private void OpacityBtn_Click(object sender, RoutedEventArgs e)
    {
        _semiTransparent = !_semiTransparent;
        Opacity = _semiTransparent ? 0.68 : 1.0;
        HudToast.Show(_semiTransparent ? "68%" : "100%", "\uE793");
    }

    private void ClickThroughBtn_Click(object sender, RoutedEventArgs e) => SetClickThrough(!_clickThrough);

    private void CopyBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            System.Windows.Clipboard.SetText(_rawText);
            CheckMorph.Play(CopyBtn, CopyBtnIcon, PinVectorIcons.Copy);
            HudToast.Show(L10n.PinTextCopied, "\uE73E");
        }
        catch
        {
            HudToast.Show(L10n.PinToastCopyFailed, "\uE783");
        }
    }

    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        var mods = Keyboard.Modifiers;
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
        else if (e.Key == Key.X && mods == ModifierKeys.None)
        {
            e.Handled = true;
            SetClickThrough(!_clickThrough);
        }
        else if ((e.Key == Key.OemPlus || e.Key == Key.Add) && mods == ModifierKeys.Control)
        {
            e.Handled = true;
            _fontSize = Math.Clamp(_fontSize + 1, 10, 24);
            ContentTextBox.FontSize = _fontSize;
        }
        else if ((e.Key == Key.OemMinus || e.Key == Key.Subtract) && mods == ModifierKeys.Control)
        {
            e.Handled = true;
            _fontSize = Math.Clamp(_fontSize - 1, 10, 24);
            ContentTextBox.FontSize = _fontSize;
        }
        else if (e.Key == Key.D0 && mods == ModifierKeys.Control)
        {
            e.Handled = true;
            _fontSize = _isCode ? 12.0 : 13.0;
            ContentTextBox.FontSize = _fontSize;
        }
    }
}
