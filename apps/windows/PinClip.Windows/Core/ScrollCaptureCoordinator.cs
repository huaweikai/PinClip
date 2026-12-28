using System.Diagnostics;
using System.IO;

namespace PinClip.Windows.Core;

public enum ScrollFinishAction
{
    Copy,
    Save,
    Pin
}

public enum ScrollUiPhase
{
    Preparing,
    Manual,
    Stitched,
    WaitingChange,
    NeedRollback,
    LimitReached,
    Error,
    Finishing,
    ExportRetry
}

public enum ScrollFinalFrameStatus
{
    Settled,
    SkippedAtLimit,
    TooFast,
    TimedOut,
    Failed
}

internal sealed class ScrollFinalFrameObservation
{
    public const double TimeoutSeconds = 1.5;
    private const double MinimumObservationSeconds = 0.36;
    private const double QuietSeconds = 0.24;
    private readonly double _startedAt;
    private double _lastMovementAt;
    private bool _awaitingWheelMovement;
    private double? _lastUnchangedAt;
    public ScrollFinalFrameStatus? TerminalStatus { get; set; }

    public ScrollFinalFrameObservation(double startedAt, bool awaitingWheelMovement)
    {
        _startedAt = startedAt;
        _lastMovementAt = startedAt;
        _awaitingWheelMovement = awaitingWheelMovement;
    }

    public void Observe(string status, double receivedAt, bool afterWheelInput)
    {
        if (TerminalStatus is not null) return;
        _lastUnchangedAt = status == "unchanged" ? receivedAt : null;
        switch (status)
        {
            case "stitched":
                if (afterWheelInput) _awaitingWheelMovement = false;
                _lastMovementAt = receivedAt;
                break;
            case "too_fast":
                TerminalStatus = ScrollFinalFrameStatus.TooFast;
                break;
            case "limit_reached":
                TerminalStatus = ScrollFinalFrameStatus.SkippedAtLimit;
                break;
        }
    }

    public ScrollFinalFrameStatus? StatusAt(double now, bool allowSettled)
    {
        if (TerminalStatus is { } status) return status;
        if (now - _startedAt >= TimeoutSeconds) return ScrollFinalFrameStatus.TimedOut;
        // The pull-based Windows capturer can explicitly verify the final unchanged frame.
        if (allowSettled && !_awaitingWheelMovement && _lastUnchangedAt is { } unchangedAt
            && unchangedAt - _startedAt >= MinimumObservationSeconds && unchangedAt - _lastMovementAt >= QuietSeconds)
        {
            return ScrollFinalFrameStatus.Settled;
        }
        return null;
    }
}

public sealed record ScrollExportOutcome(
    bool Completed,
    bool NeedsPartialConfirmation,
    string? SavedPath,
    string? Error);

public sealed record ScrollFrameBuffer(IntPtr BitsPtr, nuint BufferLen, uint Width, uint Height, uint Stride);

public interface IScrollCaptureBackend
{
    ScrollStartResult Start(uint? maxHeight = null);
    ScrollTickResult PushFrame(ulong sessionId, ScrollFrameBuffer frame, bool includePreview);
    Task<ScrollFinishResult> FinishAsync(ulong sessionId);
    void Cancel(ulong sessionId);
}

public interface IScrollWheelDriver
{
    (int X, int Y) GetCursorPosition();
    void SetCursorPosition(int x, int y);
    void SendVerticalWheel(int delta);
}

public interface IScrollResultExporter
{
    bool TryCopyPng(string pngPath, out string? error);
    bool TrySaveToDesktop(string pngPath, out string? savedPath, out string? error);
    bool TryPinPng(string pngPath, uint width, uint height, out string? error);
    bool TrySaveAs(string pngPath, out string? savedPath, out string? error);
    void DeleteTempFile(string pngPath);
}

public sealed class PinClipScrollBackend(PinClipClient client) : IScrollCaptureBackend
{
    public ScrollStartResult Start(uint? maxHeight = null) => client.StartScrollCapture(maxHeight);

    public ScrollTickResult PushFrame(ulong sessionId, ScrollFrameBuffer frame, bool includePreview) =>
        client.PushScrollBgra(sessionId, frame.BitsPtr, frame.BufferLen, frame.Width, frame.Height, frame.Stride, includePreview);

    public Task<ScrollFinishResult> FinishAsync(ulong sessionId) => client.FinishScrollCaptureAsync(sessionId);

    public void Cancel(ulong sessionId) => client.CancelScrollCapture(sessionId);
}

/// <summary>
/// Platform-agnostic, deterministic state machine for Windows scrolling capture implementing
/// all 9 states from SCROLL_CAPTURE_FIX_PLAN.md (UI-01..UI-09):
/// - Guards pre-first-frame actions, isolates stale session callbacks, handles immediate rollback stop
/// - Separates unchanged frames from capture errors and missing callbacks
/// - Enforces single-flight final-frame drain + finish + retryable export preserving temp PNG ownership
/// </summary>
public sealed class ScrollCaptureStateMachine
{
    public const int MaxConsecutiveUnchangedForAutoStop = 6;
    public const int MaxConsecutiveCaptureErrors = 5;
    public const double FirstFrameTimeoutSeconds = 5.0;
    public const double AutoScrollNoFrameTimeoutSeconds = 1.5;

    private readonly IScrollCaptureBackend _backend;
    private readonly IScrollWheelDriver _wheel;
    private readonly IScrollResultExporter _exporter;
    private readonly uint _viewportHeight;
    private readonly int _anchorCenterX;
    private readonly int _anchorCenterY;
    private readonly Func<double> _now;
    internal const double StationaryWheelResponseSeconds = 0.45;

    private readonly object _sync = new();
    private ulong _sessionId;
    private bool _sessionActive;
    private bool _closed;
    private bool _hasFirstFrame;
    private bool _autoScrollEnabled;
    private bool _awaitingPostWheelFrame;
    private double _wheelSentAt;
    private int _consecutiveUnchanged;
    private int _consecutiveErrors;
    private int _adaptiveWheelDelta = -320;
    private uint _currentWidth;
    private uint _currentHeight;
    private string? _lastPreviewB64;
    private string? _lastErrorMessage;
    private ScrollFinishResult? _pendingFinish;
    private ScrollFinishAction _pendingAction = ScrollFinishAction.Copy;
    private volatile bool _pendingPartialConfirmation;
    private bool _resumeAfterSettleFailure;
    private bool _captureInterrupted;
    private ScrollFinalFrameObservation? _finalFrameObservation;

    private volatile ScrollUiPhase _phase = ScrollUiPhase.Preparing;
    public ScrollUiPhase Phase { get => _phase; private set => _phase = value; }
    public ulong SessionId => _sessionId;
    public bool HasFirstFrame => _hasFirstFrame;
    public bool AutoScrollEnabled => _autoScrollEnabled;
    internal bool ShouldReleaseCapturer
    {
        get
        {
            lock (_sync)
            {
                return _closed || Phase is ScrollUiPhase.ExportRetry or ScrollUiPhase.LimitReached
                    || (Phase == ScrollUiPhase.Error && !_resumeAfterSettleFailure);
            }
        }
    }

    public bool IsFinishing => Phase == ScrollUiPhase.Finishing;
    public bool IsClosed => _closed;
    public uint CurrentWidth => _currentWidth;
    public uint CurrentHeight => _currentHeight;
    public string? LastPreviewB64 => _lastPreviewB64;
    public string? LastErrorMessage => _lastErrorMessage;
    public ScrollFinishResult? PendingFinishResult => _pendingFinish;
    public ScrollFinishAction PendingAction => _pendingAction;
    public bool PendingPartialConfirmation => _pendingPartialConfirmation;

    public bool CanAutoScroll =>
        !_closed && _sessionActive && (_autoScrollEnabled || !_awaitingPostWheelFrame)
        && _hasFirstFrame && Phase is ScrollUiPhase.Manual or ScrollUiPhase.Stitched or ScrollUiPhase.WaitingChange;

    public bool CanExport =>
        !_closed && _sessionActive && _hasFirstFrame && Phase is ScrollUiPhase.Manual or ScrollUiPhase.Stitched or ScrollUiPhase.WaitingChange
            or ScrollUiPhase.NeedRollback or ScrollUiPhase.LimitReached or ScrollUiPhase.Error;

    public bool ShouldContinueSampling =>
        !_closed && _sessionActive && !_pendingPartialConfirmation
        && Phase is ScrollUiPhase.Preparing or ScrollUiPhase.Manual or ScrollUiPhase.Stitched
            or ScrollUiPhase.WaitingChange or ScrollUiPhase.NeedRollback;

    public ScrollCaptureStateMachine(
        IScrollCaptureBackend backend,
        IScrollWheelDriver wheel,
        IScrollResultExporter exporter,
        uint viewportWidth,
        uint viewportHeight,
        int anchorCenterX,
        int anchorCenterY,
        Func<double>? now = null)
    {
        _backend = backend;
        _wheel = wheel;
        _exporter = exporter;
        _currentWidth = viewportWidth;
        _currentHeight = viewportHeight;
        _viewportHeight = Math.Max(48u, viewportHeight);
        _anchorCenterX = anchorCenterX;
        _anchorCenterY = anchorCenterY;
        _now = now ?? (() => Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency);
    }

    public bool Start(uint? maxHeight = null)
    {
        lock (_sync)
        {
            if (_closed) return false;
            try
            {
                var started = _backend.Start(maxHeight);
                _sessionId = started.SessionId;
                _sessionActive = true;
                _captureInterrupted = false;
                _hasFirstFrame = false;
                _autoScrollEnabled = false;
                _awaitingPostWheelFrame = false;
                _finalFrameObservation = null;
                _consecutiveUnchanged = 0;
                _consecutiveErrors = 0;
                Phase = ScrollUiPhase.Preparing;
                _lastErrorMessage = null;
                return true;
            }
            catch (Exception ex)
            {
                _sessionActive = false;
                Phase = ScrollUiPhase.Error;
                _lastErrorMessage = ex.Message;
                return false;
            }
        }
    }

    public bool ToggleAutoScroll()
    {
        lock (_sync)
        {
            if (_autoScrollEnabled)
            {
                StopAutoScrollLocked();
                return false;
            }
            if (!CanAutoScroll) return false;

            _autoScrollEnabled = true;
            _consecutiveUnchanged = 0;
            _wheel.SetCursorPosition(_anchorCenterX, _anchorCenterY);
            return true;
        }
    }

    public void StopAutoScroll()
    {
        lock (_sync)
        {
            StopAutoScrollLocked();
        }
    }

    private void StopAutoScrollLocked()
    {
        // Input can stop before the OS has delivered the last wheel response.
        _autoScrollEnabled = false;
        _consecutiveUnchanged = 0;
    }

    /// <summary>
    /// Processes one captured frame synchronously on the worker thread.
    /// Immediately cancels auto-scroll on `too_fast` / `limit_reached` / error BEFORE returning.
    /// </summary>
    public ScrollTickResult? ProcessCapturedFrame(
        ScrollFrameBuffer? frame,
        bool includePreview,
        bool allowDuringFinishing = false)
    {
        ulong activeSid;
        double receivedAt;
        ScrollFinalFrameObservation? observationAtPush;
        lock (_sync)
        {
            bool canAccept = Phase == ScrollUiPhase.Finishing
                ? !_closed && _sessionActive && _finalFrameObservation is { TerminalStatus: null }
                : !allowDuringFinishing && ShouldContinueSampling;
            if (!canAccept) return null;
            activeSid = _sessionId;
            receivedAt = _now();
            observationAtPush = _finalFrameObservation;
            includePreview = includePreview && Phase != ScrollUiPhase.Finishing;
        }

        if (frame is null)
        {
            RecordCaptureFailure(Generated.L10n.ScrollFailed);
            return null;
        }

        ScrollTickResult tick;
        try
        {
            tick = _backend.PushFrame(activeSid, frame, includePreview);
        }
        catch (Exception ex)
        {
            if (string.Equals(ex.Message, "scroll_session_stale", StringComparison.Ordinal))
            {
                return null;
            }
            RecordCaptureFailure(ex.Message);
            return null;
        }

        lock (_sync)
        {
            // Ignore late ticks from a superseded or closed session.
            if (_closed || !_sessionActive || tick.SessionId != _sessionId || _pendingPartialConfirmation
                || (observationAtPush is not null && !ReferenceEquals(_finalFrameObservation, observationAtPush))
                || Phase is ScrollUiPhase.LimitReached or ScrollUiPhase.Error or ScrollUiPhase.ExportRetry)
            {
                return null;
            }
            var wheelAgeAtCapture = receivedAt - _wheelSentAt;
            if (Phase == ScrollUiPhase.Finishing)
            {
                // Include a normal sample whose push was already in flight when Finish was clicked.
                if (_finalFrameObservation is not { } observation) return null;
                _currentWidth = tick.Width;
                _currentHeight = tick.Height;
                observation.Observe(tick.Status, receivedAt, afterWheelInput: wheelAgeAtCapture >= 0);
                if (tick.Status == "stitched" && wheelAgeAtCapture >= 0) _awaitingPostWheelFrame = false;
                return tick;
            }
            if (allowDuringFinishing) return null;

            _consecutiveErrors = 0;
            _currentWidth = tick.Width;
            _currentHeight = tick.Height;
            if (!string.IsNullOrEmpty(tick.PreviewPngB64))
            {
                _lastPreviewB64 = tick.PreviewPngB64;
            }

            switch (tick.Status)
            {
                case "initialized":
                    _hasFirstFrame = true;
                    Phase = ScrollUiPhase.Manual;
                    _awaitingPostWheelFrame = false;
                    break;

                case "stitched":
                    _hasFirstFrame = true;
                    _consecutiveUnchanged = 0;
                    if (wheelAgeAtCapture >= 0) _awaitingPostWheelFrame = false;
                    if (Phase == ScrollUiPhase.NeedRollback)
                    {
                        // Recovery from rollback returns to Manual; user decides whether to re-enable Auto.
                        StopAutoScrollLocked();
                        Phase = ScrollUiPhase.Manual;
                    }
                    else
                    {
                        Phase = ScrollUiPhase.Stitched;
                        if (_autoScrollEnabled)
                        {
                            AdjustAdaptiveWheelStep(tick.AddedRows);
                        }
                    }
                    break;

                case "unchanged":
                    if (_awaitingPostWheelFrame && wheelAgeAtCapture < StationaryWheelResponseSeconds)
                    {
                        break;
                    }
                    _awaitingPostWheelFrame = false;
                    if (Phase == ScrollUiPhase.NeedRollback)
                    {
                        // Unchanged alone cannot clear rollback warning; wait for new stitched rows.
                        StopAutoScrollLocked();
                    }
                    else if (_hasFirstFrame)
                    {
                        Phase = ScrollUiPhase.WaitingChange;
                        if (_autoScrollEnabled)
                        {
                            _consecutiveUnchanged++;
                            if (_consecutiveUnchanged >= MaxConsecutiveUnchangedForAutoStop)
                            {
                                StopAutoScrollLocked();
                                Phase = ScrollUiPhase.Manual;
                            }
                        }
                    }
                    break;

                case "too_fast":
                    // Immediate rollback guard: stop auto-scroll before any next wheel event can be scheduled!
                    StopAutoScrollLocked();
                    Phase = ScrollUiPhase.NeedRollback;
                    break;

                case "limit_reached":
                    _hasFirstFrame = true;
                    StopAutoScrollLocked();
                    Phase = ScrollUiPhase.LimitReached;
                    break;
            }

            return tick;
        }
    }

    /// <summary>
    /// Emits at most ONE downward wheel step if Auto-Scroll is enabled, cursor stayed on anchor,
    /// there are no pending capture errors, and the previous wheel step has already received valid frame feedback.
    /// </summary>
    public bool TryStepAutoScroll()
    {
        lock (_sync)
        {
            if (!_autoScrollEnabled || _closed || !_sessionActive)
            {
                return false;
            }
            if (Phase is not (ScrollUiPhase.Manual or ScrollUiPhase.Stitched or ScrollUiPhase.WaitingChange))
            {
                StopAutoScrollLocked();
                return false;
            }

            // Always check cursor movement FIRST even while awaiting a frame (P1-5).
            var (cx, cy) = _wheel.GetCursorPosition();
            if (Math.Abs(cx - _anchorCenterX) > 28 || Math.Abs(cy - _anchorCenterY) > 28)
            {
                StopAutoScrollLocked();
                return false;
            }

            // Never emit another wheel step while awaiting feedback OR during capture error recovery (P1-5).
            if (_awaitingPostWheelFrame || _consecutiveErrors > 0)
            {
                return false;
            }

            _awaitingPostWheelFrame = true;
            _wheelSentAt = _now();
            _wheel.SendVerticalWheel(_adaptiveWheelDelta);
            return true;
        }
    }

    public void RecordCaptureFailure(string reason, bool immediate = false)
    {
        lock (_sync)
        {
            if (immediate)
            {
                _captureInterrupted = true;
                _resumeAfterSettleFailure = false;
            }
            if (_closed || Phase is ScrollUiPhase.ExportRetry or ScrollUiPhase.LimitReached)
            {
                return;
            }
            if (Phase == ScrollUiPhase.Finishing)
            {
                if (_finalFrameObservation is { TerminalStatus: null } observation)
                {
                    observation.TerminalStatus = ScrollFinalFrameStatus.Failed;
                    _lastErrorMessage = reason;
                }
                return;
            }
            // Capture failures are counted separately from unchanged frames and NEVER clear
            // `_awaitingPostWheelFrame` so wheel injection pauses until valid frame feedback resumes (P1-5).
            _consecutiveErrors++;
            if (immediate || _consecutiveErrors >= MaxConsecutiveCaptureErrors)
            {
                StopAutoScrollLocked();
                Phase = ScrollUiPhase.Error;
                _lastErrorMessage = reason;
            }
        }
    }

    // The capture worker calls this between pushes, so finishing cannot race its own last frame.
    internal ScrollFinalFrameStatus? TakeFinalFrameStatus(bool allowSettled = true)
    {
        lock (_sync)
        {
            if (_closed || _finalFrameObservation is not { } observation) return ScrollFinalFrameStatus.Failed;
            var status = observation.StatusAt(_now(), allowSettled);
            if (status is not null) _finalFrameObservation = null;
            return status;
        }
    }

    /// <summary>
    /// Evaluates elapsed time since the last valid frame callback to handle first-frame startup stalls
    /// or post-wheel no-frame stalls without falsely treating missing callbacks as bottom-of-page (P1-5).
    /// </summary>
    public void CheckNoFrameTimeout(double elapsedSecondsSinceLastFrame)
    {
        lock (_sync)
        {
            if (_closed || !_sessionActive) return;
            if (Phase == ScrollUiPhase.Preparing && !_hasFirstFrame && elapsedSecondsSinceLastFrame >= FirstFrameTimeoutSeconds)
            {
                StopAutoScrollLocked();
                Phase = ScrollUiPhase.Error;
                _lastErrorMessage = Generated.L10n.ScrollFirstFrameTimeout;
                return;
            }
            if (_autoScrollEnabled && _awaitingPostWheelFrame && elapsedSecondsSinceLastFrame >= AutoScrollNoFrameTimeoutSeconds)
            {
                StopAutoScrollLocked();
                if (Phase is ScrollUiPhase.Stitched or ScrollUiPhase.WaitingChange)
                {
                    Phase = ScrollUiPhase.Manual;
                }
            }
        }
    }

    public void DismissPartialConfirmation()
    {
        lock (_sync)
        {
            if (_pendingPartialConfirmation && _resumeAfterSettleFailure && !_closed && _sessionActive)
            {
                Phase = ScrollUiPhase.NeedRollback;
                _lastErrorMessage = null;
            }
            _resumeAfterSettleFailure = false;
            _pendingPartialConfirmation = false;
        }
    }

    private void AdjustAdaptiveWheelStep(uint addedRows)
    {
        // Keep each step roughly 20%-40% of viewport height so overlap stays generous.
        uint targetMin = Math.Max(36u, _viewportHeight / 5);
        uint targetMax = Math.Max(120u, (_viewportHeight * 2) / 5);
        if (addedRows > targetMax && _adaptiveWheelDelta < -120)
        {
            _adaptiveWheelDelta = Math.Min(-120, _adaptiveWheelDelta + 60);
        }
        else if (addedRows > 0 && addedRows < targetMin && _adaptiveWheelDelta > -480)
        {
            _adaptiveWheelDelta = Math.Max(-480, _adaptiveWheelDelta - 60);
        }
    }

    /// <summary>
    /// Single-flight finish with reliable final-frame verification (P1-3):
    /// - If already in `NeedRollback` / `Error` and `allowPartialExport == false`, stops BEFORE calling
    ///   `scroll_finish` and requests explicit partial-export confirmation.
    /// - If the final settled frame returns `TooFast`, `TimedOut`, or throws/fails and `allowPartialExport == false`,
    ///   aborts finishing (`FinishCalls == 0`), transitions to `NeedRollback` / `Error`, and asks user to confirm.
    /// - Only calls `scroll_finish(sessionId)` once the final frame is confirmed or partial export is explicitly confirmed.
    /// </summary>
    public async Task<ScrollExportOutcome> FinishAndExportAsync(
        ScrollFinishAction action,
        Func<Task<ScrollFinalFrameStatus>>? captureFinalFrameAsync = null,
        bool allowPartialExport = false)
    {
        ulong sid;
        ScrollUiPhase priorPhase;
        lock (_sync)
        {
            if (_closed || !CanExport || (allowPartialExport && !_pendingPartialConfirmation))
            {
                return new ScrollExportOutcome(false, false, null, null);
            }
            if (!allowPartialExport && Phase is ScrollUiPhase.NeedRollback or ScrollUiPhase.Error)
            {
                StopAutoScrollLocked();
                _pendingAction = action;
                _pendingPartialConfirmation = true;
                return new ScrollExportOutcome(false, true, null, _lastErrorMessage);
            }

            _resumeAfterSettleFailure = false;
            priorPhase = Phase;
            StopAutoScrollLocked();
            _pendingPartialConfirmation = false;
            Phase = ScrollUiPhase.Finishing;
            _pendingAction = action;
            sid = _sessionId;
            _finalFrameObservation = !allowPartialExport && priorPhase != ScrollUiPhase.LimitReached
                && captureFinalFrameAsync is not null
                ? new ScrollFinalFrameObservation(_now(), _awaitingPostWheelFrame)
                : null;
        }

        if (!allowPartialExport && priorPhase != ScrollUiPhase.LimitReached && captureFinalFrameAsync is not null)
        {
            ScrollFinalFrameStatus settleStatus;
            string? settleError = null;
            try
            {
                settleStatus = await captureFinalFrameAsync();
            }
            catch (Exception ex)
            {
                settleStatus = ScrollFinalFrameStatus.Failed;
                settleError = ex.Message;
            }

            if (settleStatus is ScrollFinalFrameStatus.TooFast or ScrollFinalFrameStatus.TimedOut or ScrollFinalFrameStatus.Failed)
            {
                lock (_sync)
                {
                    if (_closed) return new ScrollExportOutcome(false, false, null, null);
                    _finalFrameObservation = null;
                    _resumeAfterSettleFailure = !_captureInterrupted;
                    Phase = !_captureInterrupted && settleStatus == ScrollFinalFrameStatus.TooFast
                        ? ScrollUiPhase.NeedRollback
                        : ScrollUiPhase.Error;
                    if (!string.IsNullOrWhiteSpace(settleError))
                    {
                        _lastErrorMessage = settleError;
                    }
                    else if (settleStatus == ScrollFinalFrameStatus.TimedOut)
                    {
                        _lastErrorMessage = Generated.L10n.ScrollConfirmPartialHint;
                    }
                    _pendingPartialConfirmation = true;
                }
                return new ScrollExportOutcome(false, true, null, settleError ?? _lastErrorMessage);
            }
        }

        lock (_sync)
        {
            if (_closed || !_sessionActive || _sessionId != sid || Phase != ScrollUiPhase.Finishing)
            {
                return new ScrollExportOutcome(false, false, null, null);
            }
            _finalFrameObservation = null;
        }

        ScrollFinishResult finishResult;
        try
        {
            finishResult = await _backend.FinishAsync(sid);
        }
        catch (Exception ex)
        {
            lock (_sync)
            {
                if (_closed) return new ScrollExportOutcome(false, false, null, null);
                // Core kept the session intact on encode/write failure so user can still retry or cancel.
                Phase = ScrollUiPhase.Error;
                _lastErrorMessage = ex.Message;
            }
            return new ScrollExportOutcome(false, false, null, ex.Message);
        }

        lock (_sync)
        {
            if (_closed)
            {
                // Window closed while finishing: clean up our orphaned temp file without touching any new session.
                _exporter.DeleteTempFile(finishResult.PngPath);
                return new ScrollExportOutcome(false, false, null, null);
            }
            _sessionActive = false;
            _pendingFinish = finishResult;
        }

        var (completed, savedPath, error) = ExecuteExport(action, isSaveAs: false);
        return new ScrollExportOutcome(completed, false, savedPath, error);
    }

    /// <summary>
    /// Retries exporting the ALREADY-GENERATED PNG without calling `scroll_finish` again!
    /// </summary>
    public (bool Completed, string? SavedPath, string? Error) RetryPendingExport(
        ScrollFinishAction? overrideAction = null,
        bool saveAs = false)
    {
        ScrollFinishAction action;
        lock (_sync)
        {
            if (_closed || Phase != ScrollUiPhase.ExportRetry || _pendingFinish is null)
            {
                return (false, null, null);
            }
            action = overrideAction ?? _pendingAction;
            _pendingAction = action;
        }
        return ExecuteExport(action, isSaveAs: saveAs);
    }

    private (bool Completed, string? SavedPath, string? Error) ExecuteExport(ScrollFinishAction action, bool isSaveAs)
    {
        ScrollFinishResult? pending;
        lock (_sync)
        {
            pending = _pendingFinish;
        }
        if (pending is null || string.IsNullOrWhiteSpace(pending.PngPath) || !File.Exists(pending.PngPath))
        {
            lock (_sync)
            {
                _pendingFinish = null;
                Phase = ScrollUiPhase.Error;
                _lastErrorMessage = Generated.L10n.ScrollFileUnavailable;
            }
            return (false, null, _lastErrorMessage);
        }

        bool ok;
        string? savedPath = null;
        string? err;

        if (isSaveAs)
        {
            ok = _exporter.TrySaveAs(pending.PngPath, out savedPath, out err);
        }
        else
        {
            ok = action switch
            {
                ScrollFinishAction.Copy => _exporter.TryCopyPng(pending.PngPath, out err),
                ScrollFinishAction.Save => _exporter.TrySaveToDesktop(pending.PngPath, out savedPath, out err),
                ScrollFinishAction.Pin => _exporter.TryPinPng(pending.PngPath, pending.Width, pending.Height, out err),
                _ => false.LetError(out err)
            };
        }

        if (ok)
        {
            // For Copy / Save / SaveAs: temp PNG is consumed and deleted ONLY after confirmed success.
            // For Pin: PinWindow now owns the temp PNG and deletes it when closed.
            if (isSaveAs || action is ScrollFinishAction.Copy or ScrollFinishAction.Save)
            {
                _exporter.DeleteTempFile(pending.PngPath);
            }
            lock (_sync)
            {
                _pendingFinish = null;
                _closed = true;
            }
            return (true, savedPath, null);
        }

        lock (_sync)
        {
            if (!_closed)
            {
                Phase = ScrollUiPhase.ExportRetry;
                _lastErrorMessage = err ?? Generated.L10n.ScrollFailed;
            }
        }
        return (false, null, err);
    }

    /// <summary>
    /// Cancels or discards the current session, deleting ONLY temp files owned by this session.
    /// Blocked while `Finishing` is actively running (UI-05 mutual exclusion).
    /// </summary>
    public bool TryCancelOrDiscard(bool force = false)
    {
        ulong sidToCancel = 0;
        bool shouldCancelCore = false;
        string? pngToDelete = null;

        lock (_sync)
        {
            if (_closed) return true;
            if (!force && Phase == ScrollUiPhase.Finishing)
            {
                return false;
            }
            _closed = true;
            _finalFrameObservation = null;
            StopAutoScrollLocked();
            if (_sessionActive)
            {
                shouldCancelCore = true;
                sidToCancel = _sessionId;
                _sessionActive = false;
            }
            if (_pendingFinish is not null)
            {
                pngToDelete = _pendingFinish.PngPath;
                _pendingFinish = null;
            }
        }

        if (shouldCancelCore)
        {
            try { _backend.Cancel(sidToCancel); } catch { /* ignore */ }
        }
        if (!string.IsNullOrWhiteSpace(pngToDelete))
        {
            _exporter.DeleteTempFile(pngToDelete);
        }
        return true;
    }
}

internal static class ScrollBoolExt
{
    internal static bool LetError(this bool value, out string? error)
    {
        error = Generated.L10n.ScrollFailed;
        return value;
    }
}
