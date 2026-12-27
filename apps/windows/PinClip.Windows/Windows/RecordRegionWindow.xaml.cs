using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Windows;

/// <summary>
/// Lightweight frameless transparent recording HUD:
/// - Draws a crisp border 3px outside the captured rect (never included in the video)
/// - Keeps the recording interior 100% click-through via WM_NCHITTEST so the user can operate apps inside
/// - Spawns/stops the built-in short-lived `pinclip-recorder` helper via PinClipCore FFI (0 idle RAM)
/// </summary>
public partial class RecordRegionWindow : Window
{
    private static readonly SolidColorBrush ActiveChipBg = CreateFrozen(MediaColor.FromRgb(0x3B, 0x82, 0xF6));
    private static readonly SolidColorBrush InactiveChipText = CreateFrozen(MediaColor.FromRgb(0xD1, 0xD5, 0xDB));
    private static readonly SolidColorBrush MutedChipBg = CreateFrozen(MediaColor.FromArgb(0x1C, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush CursorActiveBg = CreateFrozen(MediaColor.FromArgb(0x55, 0x3B, 0x82, 0xF6));
    private static readonly SolidColorBrush RecordingFrameBrush = CreateFrozen(MediaColor.FromRgb(0xEF, 0x44, 0x44));

    // Resolution cap presets: 0 = Original, 1920 = 1080p, 1280 = 720p
    private static readonly uint[] ResolutionCaps = [0, 1920, 1280];

    private static SolidColorBrush CreateFrozen(MediaColor c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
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
    private DateTime _startedUtc;
    private string _format = "mp4";
    private uint _mp4Fps = 30;
    private uint _gifFps = 15;
    private int _resIndex; // 0 = Original, 1 = 1080p, 2 = 720p
    private bool _showCursor = true;
    private bool _isRecording;
    private bool _isBusy;
    private bool _dotDim;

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
        _tickTimer.Tick += (_, _) =>
        {
            if (!_isRecording) return;
            var elapsed = DateTime.UtcNow - _startedUtc;
            int totalSec = Math.Max(0, (int)elapsed.TotalSeconds);
            TimerText.Text = $"{totalSec / 60:D2}:{totalSec % 60:D2}";
            _dotDim = !_dotDim;
            RecDot.Opacity = _dotDim ? 0.35 : 1.0;
        };

        ApplyLabels();
        UpdateOptionsUi();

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
        _tickTimer.Stop();
        _hwndSource?.RemoveHook(WndProc);
        _hwndSource = null;
        if (_isRecording)
        {
            _isRecording = false;
            try { _core.CancelRecorder(); } catch { /* ignore on close */ }
        }
        base.OnClosed(e);
    }

    private uint CurrentFps => _format == "gif" ? _gifFps : _mp4Fps;
    private uint? CurrentMaxEdge => ResolutionCaps[_resIndex] == 0 ? null : ResolutionCaps[_resIndex];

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
    }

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
            try
            {
                var local = ControlBar.PointFromScreen(new System.Windows.Point(screenX, screenY));
                if (local.X >= 0 && local.Y >= 0
                    && local.X <= ControlBar.ActualWidth
                    && local.Y <= ControlBar.ActualHeight)
                {
                    return IntPtr.Zero;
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
        if (_isRecording || _isBusy) return;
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
            _isRecording = true;
            _startedUtc = DateTime.UtcNow;
            TimerText.Text = "00:00";
            RecDot.Opacity = 1.0;
            RegionFrame.BorderBrush = RecordingFrameBrush;
            ReadyPanel.Visibility = Visibility.Collapsed;
            RecordingPanel.Visibility = Visibility.Visible;
            PositionControlBar();
            _tickTimer.Start();
        }
        catch (Exception ex)
        {
            _isRecording = false;
            RecordingFailed?.Invoke(string.IsNullOrWhiteSpace(ex.Message) ? L10n.RecordFailed : ex.Message);
            Close();
        }
        finally
        {
            _isBusy = false;
            SetReadyControlsEnabled(true);
        }
    }

    private async void StopBtn_Click(object sender, RoutedEventArgs e)
    {
        await StopRecordingAsync();
    }

    private async Task StopRecordingAsync()
    {
        if (!_isRecording || _isBusy) return;
        _isBusy = true;
        _tickTimer.Stop();
        StopBtn.IsEnabled = false;
        CancelRecBtn.IsEnabled = false;
        StopBtnLabel.Text = L10n.RecordSaving;

        try
        {
            var result = await _core.StopRecorderAsync();
            _isRecording = false;
            Close();
            RecordingSaved?.Invoke(result);
        }
        catch (Exception ex)
        {
            _isRecording = false;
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
        if (e.Key == Key.Escape && !_isBusy)
        {
            e.Handled = true;
            Close();
        }
        else if ((e.Key == Key.Enter || e.Key == Key.Space) && !_isRecording && !_isBusy)
        {
            e.Handled = true;
            await StartRecordingAsync();
        }
    }
}
