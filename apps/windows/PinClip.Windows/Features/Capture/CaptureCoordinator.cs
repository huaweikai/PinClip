using System.Windows;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Capture;

internal delegate void OpenCapturePin(
    string pngPath,
    double width,
    double height,
    bool ownsTempFile,
    Rect? sourceScreenRect = null,
    bool initialOcr = false);

internal sealed class CaptureCoordinator(
    PinClipClient core,
    GlobalHotkeyService hotkeys,
    Dispatcher dispatcher,
    Action hideClipboard,
    OpenCapturePin pinImage,
    Action<string, uint, uint, bool> translateImage,
    Action onFirstRegion,
    Action<int, bool> trimMemory,
    Action<string> showNotice)
{
    private ScreenshotOverlayWindow? _screenshotOverlay;
    private Guid? _pendingScreenshot;
    private DelayCaptureCountdownWindow? _delayCountdownWindow;
    private (IntPtr Monitor, Rect NormalizedRect)? _lastCaptureRegion;
    private RecordRegionWindow? _recordRegionWindow;
    private ScrollCaptureWindow? _scrollCaptureWindow;
    private bool _stopping;

    public bool HasLastRegion => _lastCaptureRegion.HasValue;

    public void StartDelay(int seconds, string mode)
    {
        if (_stopping) return;
        CancelDelay();
        _pendingScreenshot = null;
        if (_screenshotOverlay is not null)
        {
            _screenshotOverlay.Close();
            _screenshotOverlay = null;
        }
        hideClipboard();

        var countdown = new DelayCaptureCountdownWindow(
            seconds,
            canCancelWithEscape: hotkeys.RegisterDelayCancel(),
            onFire: () =>
            {
                ClearDelay();
                Start(mode);
            },
            onCancel: ClearDelay);
        _delayCountdownWindow = countdown;
        countdown.Start();
    }

    public void CancelDelay()
    {
        _delayCountdownWindow?.Cancel();
        ClearDelay();
    }

    private void ClearDelay()
    {
        _delayCountdownWindow = null;
        hotkeys.UnregisterDelayCancel();
    }

    public void Start(string mode, bool useLastRegion = false)
    {
        if (_stopping) return;
        if (_delayCountdownWindow is not null)
        {
            CancelDelay();
            return;
        }
        if (_screenshotOverlay is not null)
        {
            _screenshotOverlay.Close();
            _screenshotOverlay = null;
        }
        if (_recordRegionWindow is not null)
        {
            if (_recordRegionWindow.IsTransitioning) return;
            _recordRegionWindow.Close();
            _recordRegionWindow = null;
        }
        if (_scrollCaptureWindow is not null)
        {
            if (_scrollCaptureWindow.IsExportLocked)
            {
                // Do not interrupt an in-flight finish or pending retry export (UI-05).
                return;
            }
            _scrollCaptureWindow.Close();
            _scrollCaptureWindow = null;
            return; // Match macOS: the hotkey dismisses an active scrolling capture.
        }

        // Hide our clipboard panel if visible so it doesn't pollute the screenshot.
        hideClipboard();

        var (cx, cy) = Win32Interop.GetPhysicalCursorPos();
        var previousRegion = _lastCaptureRegion;
        var preferredMonitor = useLastRegion ? previousRegion?.Monitor ?? IntPtr.Zero : IntPtr.Zero;
        var request = Guid.NewGuid();
        _pendingScreenshot = request;
        _ = Task.Run(() =>
        {
            try
            {
                var capture = Win32Interop.CaptureMonitorToMemory(cx, cy, preferredMonitor);
                var snapWindows = Win32Interop.DiscoverVisibleWindows(
                    capture.X,
                    capture.Y,
                    (uint)capture.Width,
                    (uint)capture.Height);
                DispatchIfActive(() =>
                {
                    if (_pendingScreenshot != request) return;
                    Rect? matchedLast = previousRegion is { } saved && saved.Monitor == capture.Monitor
                        ? saved.NormalizedRect
                        : null;

                    var overlay = new ScreenshotOverlayWindow(
                        core,
                        capture,
                        snapWindows,
                        mode,
                        lastRegion: matchedLast,
                        selectLastRegion: useLastRegion);
                    _screenshotOverlay = overlay;
                    overlay.Closed += (_, _) =>
                    {
                        if (ReferenceEquals(_screenshotOverlay, overlay)) _screenshotOverlay = null;
                        trimMemory(250, true);
                    };
                    overlay.SelectionCommitted += rect =>
                    {
                        bool wasEmpty = !_lastCaptureRegion.HasValue;
                        _lastCaptureRegion = (capture.Monitor, rect);
                        if (wasEmpty) onFirstRegion();
                    };
                    overlay.DelayCaptureRequested += secs => StartDelay(secs, mode);
                    overlay.PinRequested += (path, width, height, owns, rect) =>
                        DeliverImage(path, owns, () => pinImage(path, width, height, owns, rect));
                    overlay.OcrRequested += (path, width, height, owns, rect) =>
                        DeliverImage(path, owns, () => pinImage(path, width, height, owns, rect, initialOcr: true));
                    overlay.OcrCopyRequested += RunQuickOcrCopy;
                    overlay.TableOcrRequested += RunQuickTableOcr;
                    overlay.QrScanRequested += RunQuickQrScan;
                    overlay.TranslateRequested += (path, width, height, owns) =>
                        DeliverImage(path, owns, () => translateImage(path, width, height, owns));
                    overlay.RecordRequested += OpenRecordRegionWindow;
                    overlay.ScrollRequested += OpenScrollCaptureWindow;
                    overlay.SaveCompleted += savedPath =>
                        showNotice($"{L10n.EditorSavedPrefix}{savedPath}");
                    overlay.ColorCopied += hex =>
                    {
                        try
                        {
                            System.Windows.Clipboard.SetText(hex);
                            showNotice($"{L10n.PinToastCopied}: {hex}");
                        }
                        catch
                        {
                            // Ignore transient clipboard lock.
                        }
                    };
                    overlay.MeasurementCopied += text =>
                    {
                        try
                        {
                            System.Windows.Clipboard.SetText(text);
                            showNotice($"{L10n.CaptureRulerCopied}: {text}");
                        }
                        catch
                        {
                            // Ignore transient clipboard lock.
                        }
                    };
                    overlay.ShowOnMonitor();
                    if (_pendingScreenshot == request) _pendingScreenshot = null;
                });
            }
            catch (Exception ex)
            {
                DispatchIfActive(() =>
                {
                    if (_pendingScreenshot != request) return;
                    _pendingScreenshot = null;
                    showNotice(ex.Message);
                });
            }
        });
    }

    private void RunQuickOcrCopy(string pngPath)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                var blocks = await core.OcrImageFileAsync(pngPath, detailed: false);
                var joined = string.Join(Environment.NewLine, blocks.Select(b => b.Text));
                DispatchIfActive(() =>
                {
                    if (blocks.Count == 0 || string.IsNullOrWhiteSpace(joined))
                    {
                        showNotice(L10n.PinOcrEmpty);
                        return;
                    }
                    try
                    {
                        System.Windows.Clipboard.SetText(joined);
                        showNotice($"{L10n.CaptureOcrCopiedPrefix}{blocks.Count}{L10n.CaptureOcrCopiedSuffix}");
                    }
                    catch
                    {
                        showNotice(L10n.PinToastCopyFailed);
                    }
                });
            }
            catch
            {
                DispatchIfActive(() => showNotice(L10n.PinToastOcrFailed));
            }
            finally
            {
                Win32Interop.TryDeleteFile(pngPath);
                trimMemory(350, false);
            }
        });
    }

    private void RunQuickTableOcr(string pngPath, bool markdown)
    {
        string formatLabel = markdown ? "Markdown" : "TSV";
        _ = Task.Run(async () =>
        {
            try
            {
                var table = await core.OcrTableFromImageFileAsync(pngPath);
                string output = markdown ? table.Markdown : table.Tsv;
                DispatchIfActive(() =>
                {
                    if (table.Rows == 0 || string.IsNullOrEmpty(output))
                    {
                        showNotice(L10n.PinTableEmpty);
                        return;
                    }
                    try
                    {
                        System.Windows.Clipboard.SetText(output);
                        showNotice($"{L10n.PinTableCopiedPrefix}{table.Rows}×{table.Cols} ({formatLabel})");
                    }
                    catch
                    {
                        showNotice(L10n.PinToastCopyFailed);
                    }
                });
            }
            catch
            {
                DispatchIfActive(() => showNotice(L10n.PinToastOcrFailed));
            }
            finally
            {
                Win32Interop.TryDeleteFile(pngPath);
            }
        });
    }

    private void RunQuickQrScan(string pngPath)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                var payloads = await core.DetectQrInImageFileAsync(pngPath);
                var joined = string.Join(Environment.NewLine, payloads);

                DispatchIfActive(() =>
                {
                    if (string.IsNullOrEmpty(joined))
                    {
                        showNotice(L10n.CaptureQrEmpty);
                    }
                    else
                    {
                        try
                        {
                            System.Windows.Clipboard.SetText(joined);
                            string preview = joined.Length > 36 ? joined[..35] + "…" : joined;
                            showNotice($"{L10n.CaptureQrCopied}: {preview}");
                        }
                        catch
                        {
                            showNotice(L10n.CaptureQrFailed);
                        }
                    }
                });
            }
            catch
            {
                DispatchIfActive(() => showNotice(L10n.CaptureQrFailed));
            }
            finally
            {
                Win32Interop.TryDeleteFile(pngPath);
                trimMemory(350, false);
            }
        });
    }

    private void OpenRecordRegionWindow(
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
        if (_stopping) return;
        _recordRegionWindow?.Close();
        _recordRegionWindow = new RecordRegionWindow(
            core, physX, physY, physW, physH, dipRect, monX, monY, monW, monH);
        _recordRegionWindow.RecordingSaved += result =>
        {
            showNotice($"{L10n.RecordSavedPrefix}{result.Path}");
        };
        _recordRegionWindow.RecordingFailed += msg =>
        {
            showNotice($"{L10n.RecordFailed}: {msg}");
        };
        _recordRegionWindow.Closed += (_, _) =>
        {
            _recordRegionWindow = null;
            trimMemory(300, false);
        };
        _recordRegionWindow.Show();
    }

    private void OpenScrollCaptureWindow(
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
        if (_stopping || _scrollCaptureWindow is { IsExportLocked: true }) return;
        _scrollCaptureWindow?.Close();

        var win = new ScrollCaptureWindow(
            core, new ScrollResultExporter(core, pinImage), physX, physY, physW, physH, dipRect, monX, monY, monW, monH);
        _scrollCaptureWindow = win;
        win.ExportSucceededToast += msg =>
        {
            showNotice(msg);
            trimMemory(350, true);
        };
        win.CaptureNotice += msg => showNotice(msg);
        win.Closed += (_, _) =>
        {
            if (ReferenceEquals(_scrollCaptureWindow, win))
            {
                _scrollCaptureWindow = null;
            }
            trimMemory(300, true);
        };
        win.Show();
    }

    private void DispatchIfActive(Action showResult)
    {
        dispatcher.Invoke(() =>
        {
            if (!_stopping) showResult();
        });
    }

    private void DeliverImage(string path, bool ownsTempFile, Action openWindow)
    {
        if (!_stopping)
        {
            try
            {
                openWindow();
                return;
            }
            catch (Exception ex)
            {
                showNotice(ex.Message);
            }
        }
        if (ownsTempFile) Win32Interop.TryDeleteFile(path);
    }

    public void Shutdown()
    {
        _stopping = true;
        _pendingScreenshot = null;
        try { CancelDelay(); } catch { /* ignore */ }
        // Finish or cancel native scroll work before the application disposes the core.
        try { _scrollCaptureWindow?.ShutdownAndDrain(); } catch { /* ignore */ }
        _scrollCaptureWindow = null;
        try { _recordRegionWindow?.Close(); } catch { /* ignore */ }
        _recordRegionWindow = null;
        try { _screenshotOverlay?.Close(); } catch { /* ignore */ }
        _screenshotOverlay = null;
    }
}
