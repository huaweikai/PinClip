using System.IO;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;

namespace PinClip.Windows.Windows;

/// <summary>
/// Frameless click-through Scrolling Screenshot HUD backed by `ScrollCaptureStateMachine`:
/// - Draws a 2px outer border 3px outside the captured rect (never included in stitched output)
/// - Waits for confirmed first frame before enabling Auto-Scroll / Export / Enter
/// - Stops Auto-Scroll immediately on `too_fast` / error / cursor movement on the worker thread
/// - Preserves generated PNG on export failure with Retry / Save As / Discard
/// - Adapts compactly down to 540 DIP narrow portrait / 200% DPI screens
/// </summary>
public partial class ScrollCaptureWindow : Window
{
    private sealed class Win32WheelDriver : IScrollWheelDriver
    {
        public (int X, int Y) GetCursorPosition() => Win32Interop.GetPhysicalCursorPos();
        public void SetCursorPosition(int x, int y) => Win32Interop.SetPhysicalCursorPos(x, y);
        public void SendVerticalWheel(int delta) => Win32Interop.SendVerticalMouseWheel(delta);
    }

    private Brush CaptureBrush(string name) => (Brush)FindResource($"PinCapture{name}Brush");

    private readonly ScrollCaptureStateMachine _sm;
    private readonly int _physX;
    private readonly int _physY;
    private readonly uint _physW;
    private readonly uint _physH;
    private readonly Rect _dipRect;
    private readonly int _monX;
    private readonly int _monY;
    private readonly int _monW;
    private readonly int _monH;
    private readonly bool _startCaptureOnLoad;

    private HwndSource? _hwndSource;
    private CancellationTokenSource? _cts;
    private Task? _workerTask;
    private volatile bool _previewVisible = true;
    private TaskCompletionSource<ScrollFinalFrameStatus>? _finalFrameSettledTcs;
    private string? _lastRenderedPreviewB64;

    public bool IsExportLocked => _sm.Phase is ScrollUiPhase.Finishing or ScrollUiPhase.ExportRetry;
    internal ScrollCaptureStateMachine StateMachine => _sm;

    public event Action<string>? ExportSucceededToast;
    public event Action<string>? CaptureNotice;

    public ScrollCaptureWindow(
        PinClipClient core,
        IScrollResultExporter exporter,
        int physX,
        int physY,
        uint physW,
        uint physH,
        Rect dipRect,
        int monX,
        int monY,
        int monW,
        int monH,
        bool startCaptureOnLoad = true)
    {
        InitializeComponent();
        _physX = physX;
        _physY = physY;
        _physW = physW;
        _physH = physH;
        _dipRect = dipRect;
        _monX = monX;
        _monY = monY;
        _monW = monW;
        _monH = monH;
        _startCaptureOnLoad = startCaptureOnLoad;

        _sm = new ScrollCaptureStateMachine(
            new PinClipScrollBackend(core),
            new Win32WheelDriver(),
            exporter,
            physW,
            physH,
            physX + (int)(physW / 2),
            physY + (int)(physH / 2));

        ApplyLabels();
        SyncUiFromState();

        Loaded += (_, _) =>
        {
            Win32Interop.SetPhysicalBoundsTopmost(this, _monX, _monY, _monW, _monH);
            _hwndSource = PresentationSource.FromVisual(this) as HwndSource;
            _hwndSource?.AddHook(WndProc);
            LayoutHud();
            if (_startCaptureOnLoad)
            {
                StartCaptureLoop();
            }
        };
    }

    internal void ShutdownAndDrain(int timeoutMs = 1500)
    {
        _cts?.Cancel();
        _finalFrameSettledTcs?.TrySetResult(ScrollFinalFrameStatus.Failed);
        _sm.TryCancelOrDiscard(force: true);
        if (_workerTask is { } worker && !worker.IsCompleted)
        {
            try { worker.Wait(timeoutMs); } catch { /* ignore */ }
        }
        if (IsLoaded)
        {
            Close();
        }
    }

    protected override void OnClosing(System.ComponentModel.CancelEventArgs e)
    {
        // An OS close request must not discard an export or interrupt an active writer.
        if (!_sm.IsClosed && IsExportLocked)
        {
            e.Cancel = true;
        }
        base.OnClosing(e);
    }

    protected override void OnClosed(EventArgs e)
    {
        _cts?.Cancel();
        _finalFrameSettledTcs?.TrySetResult(ScrollFinalFrameStatus.Failed);
        // Never synchronously block the UI thread; force-cancel owns cleanup safely.
        _sm.TryCancelOrDiscard(force: true);
        PreviewImage.Source = null;
        _hwndSource?.RemoveHook(WndProc);
        _hwndSource = null;
        base.OnClosed(e);
    }

    private void ApplyLabels()
    {
        AutoScrollLabel.Text = L10n.ScrollAutoOn;
        AutoScrollBtn.ToolTip = L10n.ScrollAutoTooltip;
        AutomationProperties.SetName(AutoScrollBtn, L10n.ScrollAutoOn);

        PinBtnLabel.Text = L10n.ScrollFinishPin;
        PinBtn.ToolTip = L10n.ScrollFinishPin;
        AutomationProperties.SetName(PinBtn, L10n.ScrollFinishPin);

        SaveBtnLabel.Text = L10n.ScrollFinishSave;
        SaveBtn.ToolTip = L10n.ScrollFinishSave;
        AutomationProperties.SetName(SaveBtn, L10n.ScrollFinishSave);

        CopyBtnLabel.Text = L10n.ScrollFinishCopy;
        CopyBtn.ToolTip = $"{L10n.ScrollFinishCopy} (Enter)";
        AutomationProperties.SetName(CopyBtn, L10n.ScrollFinishCopy);

        CancelBtn.ToolTip = L10n.ScrollCancel;
        AutomationProperties.SetName(CancelBtn, L10n.ScrollCancel);

        RetryExportBtn.Content = L10n.ScrollRetry;
        SaveAsBtn.Content = L10n.ScrollSaveAs;
        DiscardBtn.Content = L10n.ScrollDiscard;
        RetryMessageText.Text = L10n.ScrollExportRetry;

        PartialConfirmText.Text = L10n.ScrollConfirmPartialHint;
        ContinueAdjustBtn.Content = L10n.ScrollContinueAdjust;
        ExportPartialBtn.Content = L10n.ScrollExportPartialBtn;
    }

    internal void ApplyResponsiveLayoutForWidth(double viewportW, double viewportH)
    {
        const double borderOffset = 3.0;
        Canvas.SetLeft(RegionFrame, _dipRect.X - borderOffset);
        Canvas.SetTop(RegionFrame, _dipRect.Y - borderOffset);
        RegionFrame.Width = _dipRect.Width + borderOffset * 2;
        RegionFrame.Height = _dipRect.Height + borderOffset * 2;

        double fullW = Math.Max(1, viewportW);
        double fullH = Math.Max(1, viewportH);

        const double previewW = 148;
        if (_dipRect.Right + 14 + previewW <= fullW - 8)
        {
            PreviewCard.Visibility = Visibility.Visible;
            _previewVisible = true;
            Canvas.SetLeft(PreviewCard, _dipRect.Right + 14);
            Canvas.SetTop(PreviewCard, Math.Clamp(_dipRect.Top, 10, Math.Max(10, fullH - 260)));
        }
        else if (_dipRect.Left - 14 - previewW >= 8)
        {
            PreviewCard.Visibility = Visibility.Visible;
            _previewVisible = true;
            Canvas.SetLeft(PreviewCard, _dipRect.Left - 14 - previewW);
            Canvas.SetTop(PreviewCard, Math.Clamp(_dipRect.Top, 10, Math.Max(10, fullH - 260)));
        }
        else
        {
            PreviewCard.Visibility = Visibility.Collapsed;
            _previewVisible = false;
        }

        PositionControlBar(fullW, fullH);
    }

    private void LayoutHud() => ApplyResponsiveLayoutForWidth(ActualWidth, ActualHeight);

    private void PositionControlBar(double? overrideW = null, double? overrideH = null)
    {
        double fullW = Math.Max(1, overrideW ?? ActualWidth);
        double fullH = Math.Max(1, overrideH ?? ActualHeight);
        double maxBarW = Math.Max(220, fullW - 16);

        // Keep Retry / Partial messages bounded so action buttons never clip on narrow screens.
        RetryMessageText.MaxWidth = Math.Max(80, maxBarW - 250);
        PartialConfirmText.MaxWidth = Math.Max(80, maxBarW - 230);

        // Probe natural width without MaxWidth clamping so folding steps trigger accurately.
        ControlBar.MaxWidth = double.PositiveInfinity;

        // Step 1: full layout
        HintText.Visibility = Visibility.Visible;
        SetCompactLabels(compact: false);
        ControlBar.InvalidateMeasure();
        ControlBar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));

        // Step 2: fold HintText first when narrow (e.g. 540 DIP / 200% DPI / English warnings)
        if (ControlBar.DesiredSize.Width > maxBarW)
        {
            HintText.Visibility = Visibility.Collapsed;
            ControlBar.InvalidateMeasure();
            ControlBar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        }

        // Step 3: switch action buttons to icon-only compact pills while keeping Auto/Pin/Save/Copy/Cancel accessible
        if (ControlBar.DesiredSize.Width > maxBarW)
        {
            SetCompactLabels(compact: true);
            ControlBar.InvalidateMeasure();
            ControlBar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        }

        ControlBar.MaxWidth = maxBarW;
        ControlBar.InvalidateMeasure();
        ControlBar.Measure(new System.Windows.Size(maxBarW, double.PositiveInfinity));

        double barW = Math.Min(ControlBar.DesiredSize.Width, maxBarW);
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

    private void SetCompactLabels(bool compact)
    {
        var vis = compact ? Visibility.Collapsed : Visibility.Visible;
        AutoScrollLabel.Visibility = vis;
        PinBtnLabel.Visibility = vis;
        SaveBtnLabel.Visibility = vis;
        CopyBtnLabel.Visibility = vis;
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        const int WmNcHitTest = 0x0084;
        if (msg == WmNcHitTest)
        {
            long lp = lParam.ToInt64();
            int screenX = (short)(lp & 0xFFFF);
            int screenY = (short)((lp >> 16) & 0xFFFF);
            var screenPt = new System.Windows.Point(screenX, screenY);
            try
            {
                if (HitElement(ControlBar, screenPt))
                {
                    return IntPtr.Zero;
                }
                if (PreviewCard.Visibility == Visibility.Visible && HitElement(PreviewCard, screenPt))
                {
                    return IntPtr.Zero;
                }
            }
            catch
            {
                // Fall through to click-through.
            }
            handled = true;
            return new IntPtr(-1); // HTTRANSPARENT
        }
        return IntPtr.Zero;
    }

    private static bool HitElement(FrameworkElement el, System.Windows.Point screenPt)
    {
        var local = el.PointFromScreen(screenPt);
        return local.X >= 0 && local.Y >= 0 && local.X <= el.ActualWidth && local.Y <= el.ActualHeight;
    }

    private void StartCaptureLoop()
    {
        if (!_sm.Start())
        {
            SyncUiFromState();
            return;
        }

        SyncUiFromState();
        _cts = new CancellationTokenSource();
        var token = _cts.Token;
        _workerTask = Task.Run(() => CaptureWorker(token), token);
    }

    private void CaptureWorker(CancellationToken token)
    {
        Win32Interop.RegionBgraCapturer? capturer = null;
        try
        {
            capturer = new Win32Interop.RegionBgraCapturer(_physX, _physY, (int)_physW, (int)_physH);
            int autoTickMod = 0;
            var lastValidFrameAt = DateTime.UtcNow;

            while (!token.IsCancellationRequested)
            {
                // Take the request and its completion together. A late result
                // must never complete the next attempt after a timeout.
                var request = Interlocked.Exchange(ref _finalFrameSettledTcs, null);
                if (request is not null)
                {
                    if (!request.Task.IsCompleted)
                    {
                        var status = CaptureFinalSettledFrame(capturer, request, token);
                        request.TrySetResult(status);
                    }
                    continue;
                }

                if (!_sm.ShouldContinueSampling)
                {
                    if (_sm.ShouldReleaseCapturer)
                    {
                        break;
                    }
                    // Finishing is published before the final-frame request.
                    // Wait for the request, user confirmation or cancellation.
                    token.WaitHandle.WaitOne(30);
                    continue;
                }

                var buf = CaptureFrame(capturer);
                var tick = _sm.ProcessCapturedFrame(buf, includePreview: _previewVisible);
                if (tick is not null)
                {
                    lastValidFrameAt = DateTime.UtcNow;
                }
                else
                {
                    _sm.CheckNoFrameTimeout((DateTime.UtcNow - lastValidFrameAt).TotalSeconds);
                }

                // Schedule at most one wheel step AFTER processing frame feedback (too_fast already halted Auto).
                if (_sm.AutoScrollEnabled)
                {
                    autoTickMod = (autoTickMod + 1) % 2;
                    if (autoTickMod == 0)
                    {
                        _ = _sm.TryStepAutoScroll();
                    }
                }
                else
                {
                    autoTickMod = 0;
                }

                // Decode preview bitmap off the UI thread when visible and changed.
                BitmapImage? decodedPreview = null;
                if (_previewVisible && !_sm.IsFinishing
                    && tick?.PreviewPngB64 is { Length: > 0 } b64 && b64 != _lastRenderedPreviewB64)
                {
                    decodedPreview = TryDecodeFrozenBitmap(b64);
                    if (decodedPreview is not null)
                    {
                        _lastRenderedPreviewB64 = b64;
                    }
                }

                Dispatcher.BeginInvoke(() =>
                {
                    if (_sm.IsClosed) return;
                    if (decodedPreview is not null)
                    {
                        PreviewImage.Source = decodedPreview;
                    }
                    SyncUiFromState();
                });

                token.WaitHandle.WaitOne(90);
            }
        }
        catch (Exception ex)
        {
            if (!token.IsCancellationRequested)
            {
                // Unrecoverable startup/worker exception must immediately transition to Error (P1-5).
                _sm.RecordCaptureFailure(ex.Message, immediate: true);
                _finalFrameSettledTcs?.TrySetResult(ScrollFinalFrameStatus.Failed);
                Dispatcher.BeginInvoke(() =>
                {
                    if (!_sm.IsClosed) SyncUiFromState();
                });
            }
        }
        finally
        {
            capturer?.Dispose();
            _finalFrameSettledTcs?.TrySetResult(ScrollFinalFrameStatus.Failed);
        }
    }

    private static ScrollFrameBuffer? CaptureFrame(Win32Interop.RegionBgraCapturer capturer)
    {
        return capturer.CaptureFrame() ? new ScrollFrameBuffer(
            capturer.BitsPtr,
            (nuint)(capturer.Stride * capturer.Height),
            capturer.Width,
            capturer.Height,
            capturer.Stride) : null;
    }

    private ScrollFinalFrameStatus CaptureFinalSettledFrame(
        Win32Interop.RegionBgraCapturer capturer,
        TaskCompletionSource<ScrollFinalFrameStatus> request,
        CancellationToken token)
    {
        while (!request.Task.IsCompleted && !token.IsCancellationRequested)
        {
            if (_sm.TakeFinalFrameStatus(allowSettled: false) is { } terminal) return terminal;
            var frame = CaptureFrame(capturer);
            if (request.Task.IsCompleted || token.IsCancellationRequested) break;
            var tick = _sm.ProcessCapturedFrame(frame, includePreview: false, allowDuringFinishing: true);
            if (request.Task.IsCompleted || token.IsCancellationRequested) break;
            if (_sm.TakeFinalFrameStatus(allowSettled: tick is not null) is { } resolved) return resolved;
            if (tick is null) return ScrollFinalFrameStatus.Failed;
            token.WaitHandle.WaitOne(60);
        }
        return ScrollFinalFrameStatus.Failed;
    }

    private static BitmapImage? TryDecodeFrozenBitmap(string b64)
    {
        try
        {
            byte[] bytes = Convert.FromBase64String(b64);
            var bmp = new BitmapImage();
            using (var ms = new MemoryStream(bytes))
            {
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.StreamSource = ms;
                bmp.EndInit();
            }
            bmp.Freeze();
            return bmp;
        }
        catch
        {
            return null;
        }
    }

    internal void SyncUiFromState()
    {
        string dims = $"{_sm.CurrentWidth}×{_sm.CurrentHeight}";
        SizeText.Text = dims;
        PreviewMetaText.Text = dims;

        bool isRetry = _sm.Phase == ScrollUiPhase.ExportRetry;
        bool isPartialConfirm = !isRetry && _sm.PendingPartialConfirmation;
        CaptureControlsPanel.Visibility = (!isRetry && !isPartialConfirm) ? Visibility.Visible : Visibility.Collapsed;
        ExportRetryPanel.Visibility = isRetry ? Visibility.Visible : Visibility.Collapsed;
        PartialConfirmPanel.Visibility = isPartialConfirm ? Visibility.Visible : Visibility.Collapsed;

        if (isRetry)
        {
            RetryMessageText.Text = string.IsNullOrWhiteSpace(_sm.LastErrorMessage)
                ? L10n.ScrollExportRetry
                : $"{L10n.ScrollExportRetry} ({_sm.LastErrorMessage})";
            if (IsLoaded) PositionControlBar();
            return;
        }

        if (isPartialConfirm)
        {
            bool interrupted = _sm.ShouldReleaseCapturer;
            PartialConfirmText.Text = interrupted ? L10n.ScrollConfirmInterrupted : L10n.ScrollConfirmPartialHint;
            PartialConfirmText.ToolTip = PartialConfirmText.Text;
            ContinueAdjustBtn.Content = interrupted ? L10n.ScrollBack : L10n.ScrollContinueAdjust;
            if (IsLoaded) PositionControlBar();
            return;
        }

        AutoScrollBtn.IsEnabled = _sm.CanAutoScroll;
        AutoScrollBtn.Background = _sm.AutoScrollEnabled ? CaptureBrush("Active") : CaptureBrush("Control");
        AutoScrollLabel.Text = _sm.AutoScrollEnabled ? L10n.ScrollAutoStop : L10n.ScrollAutoOn;
        AutomationProperties.SetName(AutoScrollBtn, _sm.AutoScrollEnabled ? L10n.ScrollAutoStop : L10n.ScrollAutoOn);

        bool canExport = _sm.CanExport;
        CopyBtn.IsEnabled = canExport;
        SaveBtn.IsEnabled = canExport;
        PinBtn.IsEnabled = canExport;
        CancelBtn.IsEnabled = _sm.Phase != ScrollUiPhase.Finishing;

        string statusHint;
        switch (_sm.Phase)
        {
            case ScrollUiPhase.Preparing:
                StatusGlyph.Text = PinClipIcons.ScrollWait;
                StatusGlyph.Foreground = CaptureBrush("Muted");
                HintText.Foreground = CaptureBrush("Muted");
                statusHint = L10n.ScrollPreparing;
                break;

            case ScrollUiPhase.NeedRollback:
                StatusGlyph.Text = PinClipIcons.ScrollWarning;
                StatusGlyph.Foreground = CaptureBrush("Warning");
                HintText.Foreground = CaptureBrush("Warning");
                statusHint = L10n.ScrollTooFast;
                break;

            case ScrollUiPhase.LimitReached:
                StatusGlyph.Text = PinClipIcons.ScrollLimit;
                StatusGlyph.Foreground = CaptureBrush("Limit");
                HintText.Foreground = CaptureBrush("Limit");
                statusHint = L10n.ScrollLimitReached;
                break;

            case ScrollUiPhase.Error:
                StatusGlyph.Text = PinClipIcons.ScrollError;
                StatusGlyph.Foreground = CaptureBrush("Error");
                HintText.Foreground = CaptureBrush("Warning");
                statusHint = canExport
                    ? L10n.ScrollCaptureInterrupted
                    : (_sm.LastErrorMessage ?? L10n.ScrollFailed);
                break;

            case ScrollUiPhase.Finishing:
                StatusGlyph.Text = PinClipIcons.ScrollWait;
                StatusGlyph.Foreground = CaptureBrush("Success");
                HintText.Foreground = CaptureBrush("Muted");
                statusHint = L10n.RecordSaving;
                break;

            default:
                StatusGlyph.Text = PinClipIcons.ScrollReady;
                StatusGlyph.Foreground = CaptureBrush("Success");
                HintText.Foreground = CaptureBrush("Muted");
                statusHint = L10n.ScrollHint;
                break;
        }
        HintText.Text = statusHint;
        StatusGlyph.ToolTip = statusHint;
        AutomationProperties.SetName(StatusGlyph, statusHint);

        if (IsLoaded)
        {
            PositionControlBar();
        }
    }

    private void AutoScrollBtn_Click(object sender, RoutedEventArgs e)
    {
        _ = _sm.ToggleAutoScroll();
        SyncUiFromState();
    }

    private async void CopyBtn_Click(object sender, RoutedEventArgs e) => await FinishAsync(ScrollFinishAction.Copy);
    private async void SaveBtn_Click(object sender, RoutedEventArgs e) => await FinishAsync(ScrollFinishAction.Save);
    private async void PinBtn_Click(object sender, RoutedEventArgs e) => await FinishAsync(ScrollFinishAction.Pin);

    private void CancelBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!_sm.TryCancelOrDiscard()) return;
        _cts?.Cancel();
        Close();
    }

    private void RetryExportBtn_Click(object sender, RoutedEventArgs e)
    {
        var (completed, savedPath, error) = _sm.RetryPendingExport();
        HandleExportOutcome(completed, _sm.PendingAction, savedPath, error);
    }

    private void SaveAsBtn_Click(object sender, RoutedEventArgs e)
    {
        var (completed, savedPath, error) = _sm.RetryPendingExport(saveAs: true);
        HandleExportOutcome(completed, ScrollFinishAction.Save, savedPath, error);
    }

    private void DiscardBtn_Click(object sender, RoutedEventArgs e)
    {
        _sm.TryCancelOrDiscard(force: true);
        Close();
    }

    private void ContinueAdjustBtn_Click(object sender, RoutedEventArgs e)
    {
        _sm.DismissPartialConfirmation();
        SyncUiFromState();
    }

    private async void ExportPartialBtn_Click(object sender, RoutedEventArgs e)
    {
        await FinishAsync(_sm.PendingAction, allowPartialExport: true);
    }

    private async Task FinishAsync(ScrollFinishAction action, bool allowPartialExport = false)
    {
        if (!_sm.CanExport) return;

        bool wasPartial = allowPartialExport || _sm.Phase is ScrollUiPhase.NeedRollback or ScrollUiPhase.Error;
        var outcome = await _sm.FinishAndExportAsync(
            action,
            async () =>
            {
                if (_workerTask is not { } worker) return ScrollFinalFrameStatus.Failed;
                var tcs = new TaskCompletionSource<ScrollFinalFrameStatus>(TaskCreationOptions.RunContinuationsAsynchronously);
                Interlocked.Exchange(ref _finalFrameSettledTcs, tcs);
                SyncUiFromState();
                // The worker owns the observation deadline. Allow for an in-flight OS capture before bailing out.
                var timeout = TimeSpan.FromSeconds(ScrollFinalFrameObservation.TimeoutSeconds + 0.75);
                var finished = await Task.WhenAny(tcs.Task, worker, Task.Delay(timeout));
                if (finished != tcs.Task)
                {
                    tcs.TrySetResult(finished == worker ? ScrollFinalFrameStatus.Failed : ScrollFinalFrameStatus.TimedOut);
                }
                Interlocked.CompareExchange(ref _finalFrameSettledTcs, null, tcs);
                var status = await tcs.Task;
                if (status is ScrollFinalFrameStatus.Settled or ScrollFinalFrameStatus.SkippedAtLimit)
                {
                    _cts?.Cancel();
                }
                return status;
            },
            allowPartialExport: allowPartialExport);

        if (outcome.NeedsPartialConfirmation)
        {
            SyncUiFromState();
            return;
        }

        if (allowPartialExport)
        {
            _cts?.Cancel();
        }
        if (wasPartial && outcome.Completed)
        {
            CaptureNotice?.Invoke(L10n.ScrollExportPartial);
        }
        HandleExportOutcome(outcome.Completed, action, outcome.SavedPath, outcome.Error);
    }

    private void HandleExportOutcome(bool completed, ScrollFinishAction action, string? savedPath, string? error)
    {
        if (completed)
        {
            if (action == ScrollFinishAction.Copy)
            {
                ExportSucceededToast?.Invoke($"{L10n.ScrollCopied} ({_sm.CurrentWidth}×{_sm.CurrentHeight})");
            }
            else if (action == ScrollFinishAction.Save && !string.IsNullOrWhiteSpace(savedPath))
            {
                ExportSucceededToast?.Invoke($"{L10n.EditorSavedPrefix}{savedPath}");
            }
            Close();
            return;
        }

        if (!string.IsNullOrWhiteSpace(error))
        {
            SyncUiFromState();
        }
    }

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_sm.PendingPartialConfirmation && e.Key == Key.Escape)
        {
            e.Handled = true;
            _sm.DismissPartialConfirmation();
            SyncUiFromState();
            return;
        }
        if (_sm.Phase == ScrollUiPhase.Finishing)
        {
            e.Handled = true;
            return;
        }
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            if (_sm.Phase == ScrollUiPhase.ExportRetry)
            {
                _sm.TryCancelOrDiscard(force: true);
                Close();
            }
            else if (_sm.TryCancelOrDiscard())
            {
                _cts?.Cancel();
                Close();
            }
        }
        else if (e.Key == Key.Enter && !_sm.PendingPartialConfirmation && _sm.CanExport)
        {
            e.Handled = true;
            await FinishAsync(ScrollFinishAction.Copy);
        }
    }
}
