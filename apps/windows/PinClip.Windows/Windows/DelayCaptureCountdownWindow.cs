using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using Cursors = System.Windows.Input.Cursors;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Windows;

/// <summary>
/// Non-activating top-center Vivid Glass countdown pill for delayed screenshots (3s / 5s).
/// Click anywhere on the pill or press Esc to cancel; hides before firing so it never appears in the frame.
/// </summary>
public sealed class DelayCaptureCountdownWindow : Window
{
    private readonly TextBlock _numberText;
    private readonly Border _badge;
    private readonly DispatcherTimer _timer;
    private readonly Action _onFire;
    private readonly Action _onCancel;
    private CancellationTokenSource? _fireCts;
    private int _remaining;
    private bool _finished;

    public DelayCaptureCountdownWindow(int seconds, bool canCancelWithEscape, Action onFire, Action onCancel)
    {
        _remaining = Math.Max(1, seconds);
        _onFire = onFire;
        _onCancel = onCancel;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = System.Windows.Media.Brushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        SizeToContent = SizeToContent.WidthAndHeight;
        Cursor = Cursors.Hand;

        _numberText = new TextBlock
        {
            Text = _remaining.ToString(),
            Foreground = System.Windows.Media.Brushes.White,
            FontSize = 15,
            FontWeight = FontWeights.Bold,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };

        _badge = new Border
        {
            Width = 26,
            Height = 26,
            CornerRadius = new CornerRadius(13),
            Background = PinBrushes.Aurora(),
            Margin = new Thickness(0, 0, 8, 0),
            Child = _numberText
        };

        var hint = new TextBlock
        {
            Text = canCancelWithEscape ? L10n.CaptureDelayHint : L10n.CaptureDelayClickHint,
            Foreground = new SolidColorBrush(MediaColor.FromRgb(0xF1, 0xF5, 0xF9)),
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        };

        var row = new StackPanel
        {
            Orientation = System.Windows.Controls.Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center
        };
        row.Children.Add(_badge);
        row.Children.Add(hint);

        Content = new Border
        {
            CornerRadius = new CornerRadius(20),
            Background = new SolidColorBrush(MediaColor.FromArgb(0xEC, 0x11, 0x15, 0x1E)),
            BorderBrush = new SolidColorBrush(MediaColor.FromArgb(0x40, 0xFF, 0xFF, 0xFF)),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12, 7, 14, 7),
            Margin = new Thickness(8),
            Child = row
        };

        MouseLeftButtonDown += (_, _) => Cancel();
        PreviewKeyDown += OnPreviewKeyDown;
        Loaded += (_, _) => PositionAtTopCenter();

        _timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        _timer.Tick += OnTick;
    }

    public void Start()
    {
        Show();
        PositionAtTopCenter();
        PinMotion.Pop(_badge, 1.18, PinMotion.Instant, PinMotion.Snappy());
        _timer.Start();
    }

    public void Cancel()
    {
        _fireCts?.Cancel();
        if (_finished) return;
        _finished = true;
        _timer.Stop();
        Hide();
        Close();
        _onCancel();
    }

    protected override void OnClosed(EventArgs e)
    {
        _timer.Stop();
        if (!_finished)
        {
            _finished = true;
            _onCancel();
        }
        base.OnClosed(e);
    }

    private void OnPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Cancel();
        }
    }

    private async void OnTick(object? sender, EventArgs e)
    {
        if (_finished) return;
        _remaining--;
        if (_remaining <= 0)
        {
            _finished = true;
            _timer.Stop();
            Hide();
            Close();
            using var cts = new CancellationTokenSource();
            _fireCts = cts;
            try
            {
                await Task.Delay(75, cts.Token);
                if (!cts.IsCancellationRequested) _onFire();
            }
            catch (OperationCanceledException) when (cts.IsCancellationRequested) { }
            finally
            {
                _fireCts = null;
            }
            return;
        }

        _numberText.Text = _remaining.ToString();
        PinMotion.Pop(_badge, 1.18, PinMotion.Instant, PinMotion.Snappy());
    }

    private void PositionAtTopCenter()
    {
        UpdateLayout();
        var (workArea, _, _) = Win32Interop.GetMonitorInfoAtCursor(this);
        double w = ActualWidth > 0 ? ActualWidth : DesiredSize.Width;
        Left = Math.Round(workArea.Left + (workArea.Width - w) / 2.0);
        Top = Math.Round(workArea.Top + 14.0);
    }
}
