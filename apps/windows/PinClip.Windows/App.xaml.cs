using System.IO;
using System.Threading;
using System.Windows;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

namespace PinClip.Windows;

public partial class App : System.Windows.Application
{
    private const string SingleInstanceMutexName = "Local\\PinClip_Native_SingleInstance_Mutex";
    private const string SingleInstanceWakeEventName = "Local\\PinClip_Native_WakeEvent";

    private Mutex? _instanceMutex;
    private EventWaitHandle? _wakeEvent;
    private CancellationTokenSource? _wakeCts;
    private System.Threading.Timer? _autoBackupTimer;

    public static App CurrentApp => (App)Current;
    public PinClipClient Core { get; private set; } = null!;
    public GlobalHotkeyService Hotkeys { get; private set; } = null!;
    public TrayIconService Tray { get; private set; } = null!;

    private ClipboardWindow? _clipboardWindow;
    private TranslateWindow? _translateWindow;
    private ScreenshotOverlayWindow? _screenshotOverlay;
    private Guid? _pendingScreenshot;
    private DelayCaptureCountdownWindow? _delayCountdownWindow;
    private (IntPtr Monitor, Rect NormalizedRect)? _lastCaptureRegion;
    private RecordRegionWindow? _recordRegionWindow;
    private ScrollCaptureWindow? _scrollCaptureWindow;
    private PasteStackWindow? _pasteStackWindow;
    private bool _pasteStackHasHotkey;
    private readonly Dictionary<Guid, EditorWindow> _editorsByPin = [];
    private SettingsWindow? _settingsWindow;
    private readonly List<PinWindow> _pinWindows = [];
    private readonly List<TextPinWindow> _textPinWindows = [];
    private readonly HashSet<Window> _clickThroughPins = [];
    private bool _pinsHidden;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        // Enforce single instance; signal existing instance to focus Settings.
        _instanceMutex = new Mutex(true, SingleInstanceMutexName, out bool isFirstInstance);
        if (!isFirstInstance)
        {
            try
            {
                using var existingWake = EventWaitHandle.OpenExisting(SingleInstanceWakeEventName);
                existingWake.Set();
            }
            catch
            {
                // Ignore if wakeup event is not ready.
            }
            Shutdown(0);
            return;
        }

        StartSingleInstanceListener();

        try
        {
            Core = new PinClipClient();
        }
        catch (Exception ex)
        {
            System.Windows.MessageBox.Show(
                $"无法加载 PinClip 核心引擎 (pinclip_ffi.dll):\n{ex.Message}",
                "PinClip 启动失败",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            Shutdown(1);
            return;
        }

        var settings = Core.GetAppSettings();
        I18n.SetLocale(settings.ResolvedLocale);
        ThemeService.Apply(settings.Theme);
        PinMotion.ApplyLevel(settings.MotionLevel);
        PinWindow.FocusGlowEnabled = settings.PinFocusGlow;

        Hotkeys = new GlobalHotkeyService();
        Hotkeys.HotkeyPressed += OnHotkeyPressed;

        Tray = new TrayIconService(
            openClipboard: ToggleClipboardWindow,
            openTranslate: () => TriggerSelectionTranslate(captureSelection: false),
            startScreenshotTranslate: () => StartScreenshotFlow("translate"),
            startScreenshotAnnotate: () => StartScreenshotFlow("annotate"),
            openSettings: OpenSettingsWindow,
            exitApp: ExitApplication,
            unlockClickThrough: UnlockAllClickThroughPins,
            toggleAllPins: ToggleAllPinsVisibility,
            pinClipboard: PinCurrentClipboard,
            repeatLastCapture: () => StartScreenshotFlow("annotate", useLastRegion: true),
            startDelayCapture3s: () => StartDelayCapture(3, "annotate"),
            startDelayCapture5s: () => StartDelayCapture(5, "annotate"),
            togglePasteStack: TogglePasteStack,
            startScreenshotOcr: () => StartScreenshotFlow("ocr_copy"));

        var shortcuts = Core.GetShortcuts();
        var hotkeyErrors = Hotkeys.ApplyConfig(shortcuts);
        RefreshTrayMenu(shortcuts);

        Core.LanguageChanged += () =>
        {
            var latest = Core.GetAppSettings();
            I18n.SetLocale(latest.ResolvedLocale);
            RefreshTrayMenu();
            _clipboardWindow?.RefreshLocalizedText();
            _pasteStackWindow?.RefreshLocalizedText();
            _translateWindow?.RefreshLocalizedText();
            foreach (var editor in _editorsByPin.Values) editor.RefreshLocalizedText();
            _settingsWindow?.RefreshLocalizedText();
            foreach (var pin in _pinWindows)
            {
                pin.RefreshLocalizedText();
            }
            foreach (var textPin in _textPinWindows)
            {
                textPin.RefreshLocalizedText();
            }
        };

        Core.ThemeChanged += () =>
        {
            var latest = Core.GetAppSettings();
            ThemeService.Apply(latest.Theme);
        };

        Core.MotionChanged += () =>
        {
            var latest = Core.GetAppSettings();
            PinMotion.ApplyLevel(latest.MotionLevel);
        };

        Core.PinGlowChanged += () =>
        {
            var latest = Core.GetAppSettings();
            PinWindow.FocusGlowEnabled = latest.PinFocusGlow;
            foreach (var pin in _pinWindows)
            {
                pin.RefreshFocusGlow();
            }
        };

        Core.ShortcutsChanged += () =>
        {
            var latest = Core.GetShortcuts();
            Hotkeys.ApplyConfig(latest);
            RefreshTrayMenu(latest);
        };

        Core.PasteStackChanged += SyncPasteStackWindow;

        Core.StartClipboardWatcher();
        StartAutoBackupTimer();

        if (hotkeyErrors.Count > 0)
        {
            Tray.ShowBalloon("PinClip", string.Join("\n", hotkeyErrors));
        }

#if DEBUG
        OpenSettingsWindow();
#else
        // Trim initial startup working set once WPF/tray initialization settles
        ScheduleMemoryTrim(delayMs: 2000, compactLoh: true);
#endif
    }

    /// First check 60s after launch, then every 30 minutes; core decides whether a backup is due.
    private void StartAutoBackupTimer()
    {
        _autoBackupTimer?.Dispose();
        _autoBackupTimer = new System.Threading.Timer(
            _ =>
            {
                try { Core?.AutoBackupTick(); }
                catch { /* auto backup is best-effort */ }
            },
            null,
            System.TimeSpan.FromSeconds(60),
            System.TimeSpan.FromMinutes(30));
    }

    private void ScheduleMemoryTrim(int delayMs = 350, bool compactLoh = true)
    {
        _ = Task.Delay(delayMs).ContinueWith(_ =>
        {
            Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.ApplicationIdle, () =>
            {
                try { Core?.TrimMemory(); } catch { }
                Win32Interop.TrimProcessMemory(compactLoh);
            });
        }, TaskScheduler.Default);
    }

    private void StartSingleInstanceListener()
    {
        _wakeEvent = new EventWaitHandle(false, EventResetMode.AutoReset, SingleInstanceWakeEventName);
        _wakeCts = new CancellationTokenSource();
        var token = _wakeCts.Token;

        Task.Run(() =>
        {
            var handles = new WaitHandle[] { _wakeEvent, token.WaitHandle };
            while (!token.IsCancellationRequested)
            {
                int idx = WaitHandle.WaitAny(handles);
                if (idx == 0)
                {
                    Dispatcher.BeginInvoke(OpenSettingsWindow);
                }
                else
                {
                    break;
                }
            }
        }, token);
    }

    private void OnHotkeyPressed(HotkeyAction action)
    {
        switch (action)
        {
            case HotkeyAction.Clipboard:
                ToggleClipboardWindow();
                break;
            case HotkeyAction.Translate:
                TriggerSelectionTranslate(captureSelection: true);
                break;
            case HotkeyAction.ScreenshotAnnotate:
                StartScreenshotFlow("annotate");
                break;
            case HotkeyAction.PinClipboard:
                PinCurrentClipboard();
                break;
            case HotkeyAction.CancelDelayCapture:
                CancelDelayCapture();
                break;
            case HotkeyAction.PasteStackNext:
                PerformPasteStackNext();
                break;
        }
    }

    private void TogglePasteStack()
    {
        try
        {
            var snap = Core.PasteStackState();
            if (snap.Active) Core.PasteStackStop();
            else Core.PasteStackStart();
        }
        catch { /* ignore */ }
        SyncPasteStackWindow();
    }

    private void SyncPasteStackWindow()
    {
        PasteStackSnapshot snap;
        try
        {
            snap = Core.PasteStackState();
        }
        catch
        {
            ClosePasteStackWindow();
            return;
        }

        if (!snap.Active)
        {
            ClosePasteStackWindow();
            RefreshTrayMenu();
            return;
        }

        if (!_pasteStackHasHotkey)
        {
            _pasteStackHasHotkey = Hotkeys.RegisterPasteStackNext();
        }

        if (_pasteStackWindow is not null)
        {
            _pasteStackWindow.UpdateState(snap, _pasteStackHasHotkey);
        }
        else
        {
            _pasteStackWindow = new PasteStackWindow(
                snap,
                _pasteStackHasHotkey,
                onPasteNext: PerformPasteStackNext,
                onSkip: () => { try { Core.PasteStackSkip(); } catch { } },
                onToggleRecording: () =>
                {
                    try
                    {
                        var cur = Core.PasteStackState();
                        Core.PasteStackSetRecording(!cur.Recording);
                    }
                    catch { }
                },
                onToggleOrder: () =>
                {
                    try
                    {
                        var cur = Core.PasteStackState();
                        string nextOrder = string.Equals(cur.Order, "fifo", StringComparison.OrdinalIgnoreCase) ? "lifo" : "fifo";
                        Core.PasteStackSetOrder(nextOrder);
                    }
                    catch { }
                },
                onClear: () => { try { Core.PasteStackClear(); } catch { } },
                onClose: () => { try { Core.PasteStackStop(); } catch { } });
            _pasteStackWindow.Show();
        }
        RefreshTrayMenu();
    }

    private void ClosePasteStackWindow()
    {
        if (_pasteStackWindow is not null)
        {
            try { _pasteStackWindow.Close(); } catch { }
            _pasteStackWindow = null;
        }
        if (_pasteStackHasHotkey)
        {
            Hotkeys.UnregisterPasteStackNext();
            _pasteStackHasHotkey = false;
        }
    }

    private void PerformPasteStackNext()
    {
        _ = Task.Run(() =>
        {
            try { _ = Core.PasteStackPasteNext(autoPaste: true); }
            catch { /* ignore */ }
        });
    }

    public void ToggleAllPinsVisibility()
    {
        int total = _pinWindows.Count + _textPinWindows.Count;
        if (total == 0)
        {
            _pinsHidden = false;
            RefreshTrayMenu();
            return;
        }
        _pinsHidden = !_pinsHidden;
        foreach (var pin in _pinWindows)
        {
            if (_pinsHidden) pin.Hide();
            else pin.Show();
        }
        foreach (var pin in _textPinWindows)
        {
            if (_pinsHidden) pin.Hide();
            else pin.Show();
        }
        RefreshTrayMenu();
    }

    public void PinCurrentClipboard()
    {
        try
        {
            if (System.Windows.Clipboard.ContainsImage())
            {
                var img = System.Windows.Clipboard.GetImage();
                if (img is not null)
                {
                    var tmpPath = Path.Combine(Path.GetTempPath(), $"pinclip_cb_pin_{Guid.NewGuid():N}.png");
                    var encoder = new System.Windows.Media.Imaging.PngBitmapEncoder();
                    encoder.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(img));
                    using (var fs = File.Create(tmpPath))
                    {
                        encoder.Save(fs);
                    }
                    OpenPinWindow(tmpPath, img.PixelWidth, img.PixelHeight, ownsTempFile: true);
                    return;
                }
            }

            if (System.Windows.Clipboard.ContainsFileDropList())
            {
                var files = System.Windows.Clipboard.GetFileDropList();
                if (files is not null && files.Count > 0 && files[0] is string path && File.Exists(path))
                {
                    var ext = Path.GetExtension(path).ToLowerInvariant();
                    if (ext is ".png" or ".jpg" or ".jpeg" or ".bmp" or ".gif" or ".webp" or ".tiff" or ".tif")
                    {
                        var bmp = new System.Windows.Media.Imaging.BitmapImage();
                        bmp.BeginInit();
                        bmp.CacheOption = System.Windows.Media.Imaging.BitmapCacheOption.OnLoad;
                        bmp.UriSource = new Uri(path);
                        bmp.EndInit();
                        bmp.Freeze();
                        var tmpPath = Path.Combine(Path.GetTempPath(), $"pinclip_cb_pin_{Guid.NewGuid():N}.png");
                        var encoder = new System.Windows.Media.Imaging.PngBitmapEncoder();
                        encoder.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(bmp));
                        using (var fs = File.Create(tmpPath))
                        {
                            encoder.Save(fs);
                        }
                        OpenPinWindow(tmpPath, bmp.PixelWidth, bmp.PixelHeight, ownsTempFile: true);
                        return;
                    }
                }
            }

            if (System.Windows.Clipboard.ContainsText())
            {
                var text = System.Windows.Clipboard.GetText();
                if (!string.IsNullOrWhiteSpace(text))
                {
                    bool isCode = text.Contains('\n') && (text.Contains('{') || text.Contains("func ") || text.Contains("const ") || text.Contains("def ") || text.Contains("SELECT "));
                    OpenTextPinWindow(text, isCode);
                    return;
                }
            }
        }
        catch
        {
            // Ignore transient clipboard lock.
        }

        Tray?.ShowBalloon("PinClip", L10n.PinClipboardEmpty);
    }

    public void ToggleClipboardWindow()
    {
        if (_clipboardWindow is { IsVisible: true })
        {
            _clipboardWindow.HideAndRestoreFocus();
            return;
        }

        Core.CaptureFrontmostApp();

        if (_clipboardWindow is null)
        {
            _clipboardWindow = new ClipboardWindow(Core);
            _clipboardWindow.TranslateTextRequested += OpenTranslateWithText;
            _clipboardWindow.TranslateImageRequested += OpenTranslateWithImageFile;
            _clipboardWindow.AnnotateImageRequested += (p, w, h) =>
            {
                try { OpenEditorFromPin(Guid.NewGuid(), p, w, h); }
                catch { Tray.ShowBalloon("PinClip", L10n.PinToastEditFailed); }
            };
            _clipboardWindow.PinImageRequested += (p, w, h, owns) => OpenPinWindow(p, w, h, owns);
            _clipboardWindow.PinTextRequested += OpenTextPinWindow;
        }

        _clipboardWindow.ShowAndFocus();
    }

    public void OpenTranslateEmpty()
    {
        Core.CaptureFrontmostApp();
        EnsureTranslateWindow();
        _translateWindow!.ShowEmpty();
    }

    public void OpenTranslateWithText(string text)
    {
        Core.CaptureFrontmostApp();
        EnsureTranslateWindow();
        _translateWindow!.ShowWithText(text);
    }

    public void OpenTranslateWithImageFile(string pngPath, uint width, uint height, bool ownsTempFile = true)
    {
        EnsureTranslateWindow();
        _translateWindow!.ShowWithImageFile(pngPath, width, height, ownsTempFile);
    }

    private void TriggerSelectionTranslate(bool captureSelection)
    {
        Core.CaptureFrontmostApp();
        if (!captureSelection)
        {
            EnsureTranslateWindow();
            _translateWindow!.ShowEmpty();
            return;
        }

        _ = Task.Run(async () =>
        {
            string? selected = null;
            try
            {
                selected = await Core.CaptureSelectedTextAsync();
            }
            catch
            {
                // Fallback to empty translate window.
            }

            await Dispatcher.InvokeAsync(() =>
            {
                EnsureTranslateWindow();
                if (!string.IsNullOrWhiteSpace(selected))
                {
                    _translateWindow!.ShowWithText(selected);
                }
                else
                {
                    _translateWindow!.ShowEmpty();
                }
            });
        });
    }

    private void EnsureTranslateWindow()
    {
        if (_translateWindow is null)
        {
            _translateWindow = new TranslateWindow(Core);
            _translateWindow.PinTextRequested += OpenTextPinWindow;
            _translateWindow.Closed += (_, _) =>
            {
                _translateWindow = null;
                ScheduleMemoryTrim();
            };
        }
    }

    private void RefreshTrayMenu(ShortcutConfig? shortcuts = null)
    {
        int totalPins = _pinWindows.Count + _textPinWindows.Count;
        bool stackActive = false;
        int stackCount = 0;
        try
        {
            var stack = Core.PasteStackState();
            stackActive = stack.Active;
            stackCount = stack.Count;
        }
        catch { /* ignore */ }
        Tray?.RefreshMenu(
            shortcuts ?? Core.GetShortcuts(),
            _clickThroughPins.Count,
            _lastCaptureRegion.HasValue,
            totalPins,
            _pinsHidden,
            stackActive,
            stackCount);
    }

    public void StartDelayCapture(int seconds, string mode)
    {
        CancelDelayCapture();
        _pendingScreenshot = null;
        if (_screenshotOverlay is not null)
        {
            _screenshotOverlay.Close();
            _screenshotOverlay = null;
        }
        _clipboardWindow?.Hide();

        var countdown = new DelayCaptureCountdownWindow(
            seconds,
            canCancelWithEscape: Hotkeys.RegisterDelayCancel(),
            onFire: () =>
            {
                ClearDelayCapture();
                StartScreenshotFlow(mode);
            },
            onCancel: ClearDelayCapture);
        _delayCountdownWindow = countdown;
        countdown.Start();
    }

    private void CancelDelayCapture()
    {
        _delayCountdownWindow?.Cancel();
        ClearDelayCapture();
    }

    private void ClearDelayCapture()
    {
        _delayCountdownWindow = null;
        Hotkeys?.UnregisterDelayCancel();
    }

    public void StartScreenshotFlow(string mode, bool useLastRegion = false)
    {
        if (_delayCountdownWindow is not null)
        {
            CancelDelayCapture();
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
        _clipboardWindow?.Hide();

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
                Dispatcher.Invoke(() =>
                {
                    if (_pendingScreenshot != request) return;
                    Rect? matchedLast = previousRegion is { } saved && saved.Monitor == capture.Monitor
                        ? saved.NormalizedRect
                        : null;

                    var overlay = new ScreenshotOverlayWindow(
                        Core,
                        capture,
                        snapWindows,
                        mode,
                        lastRegion: matchedLast,
                        selectLastRegion: useLastRegion);
                    _screenshotOverlay = overlay;
                    overlay.Closed += (_, _) =>
                    {
                        if (ReferenceEquals(_screenshotOverlay, overlay)) _screenshotOverlay = null;
                        ScheduleMemoryTrim(delayMs: 250, compactLoh: true);
                    };
                    overlay.SelectionCommitted += rect =>
                    {
                        bool wasEmpty = !_lastCaptureRegion.HasValue;
                        _lastCaptureRegion = (capture.Monitor, rect);
                        if (wasEmpty) RefreshTrayMenu();
                    };
                    overlay.DelayCaptureRequested += secs => StartDelayCapture(secs, mode);
                    overlay.PinRequested += (p, w, h, owns, rect) => OpenPinWindow(p, w, h, owns, rect);
                    overlay.OcrRequested += (p, w, h, owns, rect) => OpenPinWindow(p, w, h, owns, rect, initialOcr: true);
                    overlay.OcrCopyRequested += RunQuickOcrCopy;
                    overlay.TableOcrRequested += RunQuickTableOcr;
                    overlay.QrScanRequested += RunQuickQrScan;
                    overlay.TranslateRequested += OpenTranslateWithImageFile;
                    overlay.RecordRequested += OpenRecordRegionWindow;
                    overlay.ScrollRequested += OpenScrollCaptureWindow;
                    overlay.SaveCompleted += savedPath =>
                        Tray.ShowBalloon("PinClip", $"{L10n.EditorSavedPrefix}{savedPath}");
                    overlay.ColorCopied += hex =>
                    {
                        try
                        {
                            System.Windows.Clipboard.SetText(hex);
                            Tray.ShowBalloon("PinClip", $"{L10n.PinToastCopied}: {hex}");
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
                            Tray.ShowBalloon("PinClip", $"{L10n.CaptureRulerCopied}: {text}");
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
                Dispatcher.Invoke(() =>
                {
                    if (_pendingScreenshot != request) return;
                    _pendingScreenshot = null;
                    Tray.ShowBalloon("PinClip", ex.Message);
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
                var blocks = await Core.OcrImageFileAsync(pngPath, detailed: false);
                var joined = string.Join(Environment.NewLine, blocks.Select(b => b.Text));
                Dispatcher.Invoke(() =>
                {
                    if (blocks.Count == 0 || string.IsNullOrWhiteSpace(joined))
                    {
                        Tray.ShowBalloon("PinClip", L10n.PinOcrEmpty);
                        return;
                    }
                    try
                    {
                        System.Windows.Clipboard.SetText(joined);
                        Tray.ShowBalloon("PinClip", $"{L10n.CaptureOcrCopiedPrefix}{blocks.Count}{L10n.CaptureOcrCopiedSuffix}");
                    }
                    catch
                    {
                        Tray.ShowBalloon("PinClip", L10n.PinToastCopyFailed);
                    }
                });
            }
            catch
            {
                Dispatcher.Invoke(() => Tray.ShowBalloon("PinClip", L10n.PinToastOcrFailed));
            }
            finally
            {
                Win32Interop.TryDeleteFile(pngPath);
                ScheduleMemoryTrim(delayMs: 350, compactLoh: false);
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
                var table = await Core.OcrTableFromImageFileAsync(pngPath);
                string output = markdown ? table.Markdown : table.Tsv;
                Dispatcher.Invoke(() =>
                {
                    if (table.Rows == 0 || string.IsNullOrEmpty(output))
                    {
                        Tray.ShowBalloon("PinClip", L10n.PinTableEmpty);
                        return;
                    }
                    try
                    {
                        System.Windows.Clipboard.SetText(output);
                        Tray.ShowBalloon("PinClip", $"{L10n.PinTableCopiedPrefix}{table.Rows}×{table.Cols} ({formatLabel})");
                    }
                    catch
                    {
                        Tray.ShowBalloon("PinClip", L10n.PinToastCopyFailed);
                    }
                });
            }
            catch
            {
                Dispatcher.Invoke(() => Tray.ShowBalloon("PinClip", L10n.PinToastOcrFailed));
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
                var payloads = await Core.DetectQrInImageFileAsync(pngPath);
                var joined = string.Join(Environment.NewLine, payloads);

                Dispatcher.Invoke(() =>
                {
                    if (string.IsNullOrEmpty(joined))
                    {
                        Tray.ShowBalloon("PinClip", L10n.CaptureQrEmpty);
                    }
                    else
                    {
                        try
                        {
                            System.Windows.Clipboard.SetText(joined);
                            string preview = joined.Length > 36 ? joined[..35] + "…" : joined;
                            Tray.ShowBalloon("PinClip", $"{L10n.CaptureQrCopied}: {preview}");
                        }
                        catch
                        {
                            Tray.ShowBalloon("PinClip", L10n.CaptureQrFailed);
                        }
                    }
                });
            }
            catch
            {
                Dispatcher.Invoke(() => Tray.ShowBalloon("PinClip", L10n.CaptureQrFailed));
            }
            finally
            {
                Win32Interop.TryDeleteFile(pngPath);
                ScheduleMemoryTrim(delayMs: 350, compactLoh: false);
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
        _recordRegionWindow?.Close();
        _recordRegionWindow = new RecordRegionWindow(
            Core, physX, physY, physW, physH, dipRect, monX, monY, monW, monH);
        _recordRegionWindow.RecordingSaved += result =>
        {
            Tray.ShowBalloon("PinClip", $"{L10n.RecordSavedPrefix}{result.Path}");
        };
        _recordRegionWindow.RecordingFailed += msg =>
        {
            Tray.ShowBalloon("PinClip", $"{L10n.RecordFailed}: {msg}");
        };
        _recordRegionWindow.Closed += (_, _) =>
        {
            _recordRegionWindow = null;
            ScheduleMemoryTrim(delayMs: 300, compactLoh: false);
        };
        _recordRegionWindow.Show();
    }

    private sealed class AppScrollExporter(App app) : IScrollResultExporter
    {
        public bool TryCopyPng(string pngPath, out string? error)
        {
            try
            {
                if (Win32Interop.TrySetClipboardPngFile(pngPath))
                {
                    error = null;
                    return true;
                }
                app.Core.CopyImageFileToClipboard(pngPath);
                error = null;
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        public bool TrySaveToDesktop(string pngPath, out string? savedPath, out string? error)
        {
            try
            {
                savedPath = app.Core.SaveImageFileToDesktop(pngPath);
                error = null;
                return true;
            }
            catch (Exception ex)
            {
                savedPath = null;
                error = ex.Message;
                return false;
            }
        }

        public bool TryPinPng(string pngPath, uint width, uint height, out string? error)
        {
            try
            {
                app.OpenPinWindow(pngPath, Math.Min(width, 680), Math.Min(height, 760), ownsTempFile: true);
                error = null;
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }

        public bool TrySaveAs(string pngPath, out string? savedPath, out string? error)
        {
            try
            {
                var dlg = new Microsoft.Win32.SaveFileDialog
                {
                    Filter = "PNG (*.png)|*.png",
                    DefaultExt = ".png",
                    FileName = $"PinClip_Scroll_{DateTime.Now:yyyyMMdd_HHmmss}.png"
                };
                if (dlg.ShowDialog() == true && !string.IsNullOrWhiteSpace(dlg.FileName))
                {
                    Win32Interop.AtomicCopyFileOverwrite(pngPath, dlg.FileName);
                    savedPath = dlg.FileName;
                    error = null;
                    return true;
                }
                savedPath = null;
                error = null;
                return false;
            }
            catch (Exception ex)
            {
                savedPath = null;
                error = ex.Message;
                return false;
            }
        }

        public void DeleteTempFile(string pngPath) => Win32Interop.TryDeleteFile(pngPath);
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
        if (_scrollCaptureWindow is { IsExportLocked: true }) return;
        _scrollCaptureWindow?.Close();

        var win = new ScrollCaptureWindow(
            Core, new AppScrollExporter(this), physX, physY, physW, physH, dipRect, monX, monY, monW, monH);
        _scrollCaptureWindow = win;
        win.ExportSucceededToast += msg =>
        {
            Tray.ShowBalloon("PinClip", msg);
            ScheduleMemoryTrim(delayMs: 350, compactLoh: true);
        };
        win.CaptureNotice += msg => Tray.ShowBalloon("PinClip", msg);
        win.Closed += (_, _) =>
        {
            if (ReferenceEquals(_scrollCaptureWindow, win))
            {
                _scrollCaptureWindow = null;
            }
            ScheduleMemoryTrim(delayMs: 300, compactLoh: true);
        };
        win.Show();
    }

    private void OpenEditorFromPin(Guid pinId, string pngPath, uint width, uint height)
    {
        if (_editorsByPin.TryGetValue(pinId, out var existing))
        {
            if (existing.WindowState == WindowState.Minimized) existing.WindowState = WindowState.Normal;
            existing.Activate();
            return;
        }

        var copyPath = Path.Combine(Path.GetTempPath(), $"pinclip_pin_edit_{Guid.NewGuid():N}.png");
        EditorWindow? editor = null;
        try
        {
            File.Copy(pngPath, copyPath);
            editor = new EditorWindow(Core, copyPath, width, height, ownsTempFile: true);
            editor.Closed += (_, _) =>
            {
                _editorsByPin.Remove(pinId);
                ScheduleMemoryTrim();
            };
            editor.PinRequested += (p, w, h, owns) => OpenPinWindow(p, w, h, owns);
            editor.TranslateRequested += OpenTranslateWithImageFile;
            _editorsByPin.Add(pinId, editor);
            editor.Show();
            editor.Activate();
        }
        catch
        {
            _editorsByPin.Remove(pinId);
            try { editor?.Close(); } catch { /* ignore */ }
            Win32Interop.TryDeleteFile(copyPath);
            throw;
        }
    }

    public void OpenPinWindow(
        string pngPath,
        double displayWidth,
        double displayHeight,
        bool ownsTempFile = true,
        Rect? sourceScreenRect = null,
        bool initialOcr = false)
    {
        var pin = new PinWindow(Core, pngPath, displayWidth, displayHeight, ownsTempFile, sourceScreenRect, initialOcr);
        var pinId = Guid.NewGuid();
        pin.TranslateRequested += OpenTranslateWithImageFile;
        pin.EditRequested += (p, w, h) => OpenEditorFromPin(pinId, p, w, h);
        pin.ClickThroughChanged += (w, enabled) => HandlePinClickThroughChanged(w, enabled);
        pin.Closed += (_, _) =>
        {
            _pinWindows.Remove(pin);
            HandlePinClickThroughChanged(pin, false);
            if (_pinWindows.Count == 0 && _textPinWindows.Count == 0) _pinsHidden = false;
            RefreshTrayMenu();
            ScheduleMemoryTrim();
        };
        _pinWindows.Add(pin);
        if (!_pinsHidden)
        {
            pin.Show();
            pin.Activate();
        }
        RefreshTrayMenu();
    }

    public void OpenTextPinWindow(string text, bool isCode)
    {
        var pin = new TextPinWindow(text, isCode);
        pin.ClickThroughChanged += (w, enabled) => HandlePinClickThroughChanged(w, enabled);
        pin.Closed += (_, _) =>
        {
            _textPinWindows.Remove(pin);
            HandlePinClickThroughChanged(pin, false);
            if (_pinWindows.Count == 0 && _textPinWindows.Count == 0) _pinsHidden = false;
            RefreshTrayMenu();
            ScheduleMemoryTrim();
        };
        _textPinWindows.Add(pin);
        if (!_pinsHidden)
        {
            pin.Show();
            pin.Activate();
        }
        RefreshTrayMenu();
    }

    private void HandlePinClickThroughChanged(Window win, bool enabled)
    {
        bool changed = enabled ? _clickThroughPins.Add(win) : _clickThroughPins.Remove(win);
        if (changed)
        {
            RefreshTrayMenu();
        }
    }

    private void UnlockAllClickThroughPins()
    {
        foreach (var win in _clickThroughPins.ToList())
        {
            if (win is PinWindow imgPin) imgPin.SetClickThrough(false);
            else if (win is TextPinWindow txtPin) txtPin.SetClickThrough(false);
        }
        _clickThroughPins.Clear();
        RefreshTrayMenu();
    }

    public void OpenSettingsWindow()
    {
        if (_settingsWindow is null)
        {
            _settingsWindow = new SettingsWindow(Core, Hotkeys);
            _settingsWindow.Closed += (_, _) =>
            {
                _settingsWindow = null;
                ScheduleMemoryTrim(compactLoh: false);
            };
        }

        _settingsWindow.Show();
        if (_settingsWindow.WindowState == WindowState.Minimized)
        {
            _settingsWindow.WindowState = WindowState.Normal;
        }
        _settingsWindow.Activate();
    }

    public void ExitApplication()
    {
        _pendingScreenshot = null;
        _autoBackupTimer?.Dispose();
        _autoBackupTimer = null;
        _wakeCts?.Cancel();
        _wakeEvent?.Dispose();
        try { CancelDelayCapture(); } catch { /* ignore */ }
        try { ClosePasteStackWindow(); } catch { /* ignore */ }
        Hotkeys?.Dispose();
        Tray?.Dispose();

        // Drain and close all active windows/workers BEFORE destroying the native Rust Core handle (P1-6).
        try { _scrollCaptureWindow?.ShutdownAndDrain(); } catch { /* ignore */ }
        _scrollCaptureWindow = null;
        try { _recordRegionWindow?.Close(); } catch { /* ignore */ }
        _recordRegionWindow = null;
        try { _screenshotOverlay?.Close(); } catch { /* ignore */ }
        _screenshotOverlay = null;
        try { _clipboardWindow?.Close(); } catch { /* ignore */ }
        _clipboardWindow = null;
        try { _translateWindow?.Close(); } catch { /* ignore */ }
        _translateWindow = null;
        foreach (var editor in _editorsByPin.Values.ToArray())
        {
            try { editor.Close(); } catch { /* ignore */ }
        }
        _editorsByPin.Clear();
        try { _settingsWindow?.Close(); } catch { /* ignore */ }
        _settingsWindow = null;
        foreach (var pin in _pinWindows.ToArray())
        {
            try { pin.Close(); } catch { /* ignore */ }
        }
        _pinWindows.Clear();
        foreach (var textPin in _textPinWindows.ToArray())
        {
            try { textPin.Close(); } catch { /* ignore */ }
        }
        _textPinWindows.Clear();

        Core?.Dispose();
        _instanceMutex?.Dispose();
        Shutdown(0);
    }
}
