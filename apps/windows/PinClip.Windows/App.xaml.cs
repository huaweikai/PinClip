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
    private EditorWindow? _editorWindow;
    private SettingsWindow? _settingsWindow;
    private readonly List<PinWindow> _pinWindows = [];
    private readonly List<TextPinWindow> _textPinWindows = [];
    private readonly HashSet<Window> _clickThroughPins = [];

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
            unlockClickThrough: UnlockAllClickThroughPins);

        var shortcuts = Core.GetShortcuts();
        var hotkeyErrors = Hotkeys.ApplyConfig(shortcuts);
        Tray.RefreshMenu(shortcuts, _clickThroughPins.Count);

        Core.LanguageChanged += () =>
        {
            var latest = Core.GetAppSettings();
            I18n.SetLocale(latest.ResolvedLocale);
            Tray.RefreshMenu(Core.GetShortcuts(), _clickThroughPins.Count);
            _clipboardWindow?.RefreshLocalizedText();
            _translateWindow?.RefreshLocalizedText();
            _editorWindow?.RefreshLocalizedText();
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
            Tray.RefreshMenu(latest, _clickThroughPins.Count);
        };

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
        }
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
            _clipboardWindow.PinImageRequested += (p, w, h, owns) => OpenPinWindow(p, w, h, owns);
            _clipboardWindow.PinTextRequested += OpenTextPinWindow;
        }

        _clipboardWindow.ShowAndFocus();
    }

    public void OpenTranslateEmpty()
    {
        EnsureTranslateWindow();
        _translateWindow!.ShowEmpty();
    }

    public void OpenTranslateWithText(string text)
    {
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
            _translateWindow.Closed += (_, _) =>
            {
                _translateWindow = null;
                ScheduleMemoryTrim();
            };
        }
    }

    public void StartScreenshotFlow(string mode)
    {
        if (_screenshotOverlay is not null)
        {
            _screenshotOverlay.Close();
            _screenshotOverlay = null;
        }

        // Hide our clipboard panel if visible so it doesn't pollute the screenshot.
        _clipboardWindow?.Hide();

        var (cx, cy) = Win32Interop.GetPhysicalCursorPos();
        _ = Task.Run(() =>
        {
            try
            {
                var capture = Win32Interop.CaptureMonitorToMemory(cx, cy);
                var snapWindows = Win32Interop.DiscoverVisibleWindows(
                    capture.X,
                    capture.Y,
                    (uint)capture.Width,
                    (uint)capture.Height);
                Dispatcher.Invoke(() =>
                {
                    _screenshotOverlay = new ScreenshotOverlayWindow(Core, capture, snapWindows, mode);
                    _screenshotOverlay.Closed += (_, _) =>
                    {
                        _screenshotOverlay = null;
                        ScheduleMemoryTrim(delayMs: 250, compactLoh: true);
                    };
                    _screenshotOverlay.PinRequested += OpenPinWindow;
                    _screenshotOverlay.OcrCopyRequested += RunQuickOcrCopy;
                    _screenshotOverlay.QrScanRequested += RunQuickQrScan;
                    _screenshotOverlay.TranslateRequested += OpenTranslateWithImageFile;
                    _screenshotOverlay.SaveCompleted += savedPath =>
                        Tray.ShowBalloon("PinClip", $"{L10n.EditorSavedPrefix}{savedPath}");
                    _screenshotOverlay.ColorCopied += hex =>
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
                    _screenshotOverlay.ShowOnMonitor();
                });
            }
            catch (Exception ex)
            {
                Dispatcher.Invoke(() => Tray.ShowBalloon("PinClip", ex.Message));
            }
        });
    }

    private void RunQuickOcrCopy(string pngPath)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                var blocks = await Core.OcrImageFileAsync(pngPath);
                var joined = string.Join(
                    Environment.NewLine,
                    blocks
                        .Select(b => b.Text.Trim())
                        .Where(t => !string.IsNullOrEmpty(t)));

                Dispatcher.Invoke(() =>
                {
                    if (string.IsNullOrEmpty(joined))
                    {
                        Tray.ShowBalloon("PinClip", L10n.CaptureOcrEmpty);
                    }
                    else
                    {
                        try
                        {
                            System.Windows.Clipboard.SetText(joined);
                            Tray.ShowBalloon("PinClip", $"{L10n.CaptureOcrCopied} ({joined.Length})");
                        }
                        catch
                        {
                            Tray.ShowBalloon("PinClip", L10n.CaptureOcrFailed);
                        }
                    }
                });
            }
            catch
            {
                Dispatcher.Invoke(() => Tray.ShowBalloon("PinClip", L10n.CaptureOcrFailed));
            }
            finally
            {
                Win32Interop.TryDeleteFile(pngPath);
                ScheduleMemoryTrim(delayMs: 350, compactLoh: false);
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

    public void OpenEditorWithImageFile(string pngPath, uint width, uint height, bool ownsTempFile = true)
    {
        _editorWindow?.Close();
        _editorWindow = new EditorWindow(Core, pngPath, width, height, ownsTempFile);
        _editorWindow.Closed += (_, _) =>
        {
            _editorWindow = null;
            ScheduleMemoryTrim();
        };
        _editorWindow.PinRequested += (p, w, h, owns) => OpenPinWindow(p, w, h, owns);
        _editorWindow.TranslateRequested += OpenTranslateWithImageFile;
        _editorWindow.Show();
        _editorWindow.Activate();
    }

    public void OpenPinWindow(
        string pngPath,
        double displayWidth,
        double displayHeight,
        bool ownsTempFile = true,
        Rect? sourceScreenRect = null)
    {
        var pin = new PinWindow(Core, pngPath, displayWidth, displayHeight, ownsTempFile, sourceScreenRect);
        pin.TranslateRequested += OpenTranslateWithImageFile;
        pin.ClickThroughChanged += (w, enabled) => HandlePinClickThroughChanged(w, enabled);
        pin.Closed += (_, _) =>
        {
            _pinWindows.Remove(pin);
            HandlePinClickThroughChanged(pin, false);
            ScheduleMemoryTrim();
        };
        _pinWindows.Add(pin);
        pin.Show();
        pin.Activate();
    }

    public void OpenTextPinWindow(string text, bool isCode)
    {
        var pin = new TextPinWindow(text, isCode);
        pin.ClickThroughChanged += (w, enabled) => HandlePinClickThroughChanged(w, enabled);
        pin.Closed += (_, _) =>
        {
            _textPinWindows.Remove(pin);
            HandlePinClickThroughChanged(pin, false);
            ScheduleMemoryTrim();
        };
        _textPinWindows.Add(pin);
        pin.Show();
        pin.Activate();
    }

    private void HandlePinClickThroughChanged(Window win, bool enabled)
    {
        bool changed = enabled ? _clickThroughPins.Add(win) : _clickThroughPins.Remove(win);
        if (changed)
        {
            Tray?.RefreshMenu(Core.GetShortcuts(), _clickThroughPins.Count);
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
        Tray?.RefreshMenu(Core.GetShortcuts(), 0);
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
        _autoBackupTimer?.Dispose();
        _autoBackupTimer = null;
        _wakeCts?.Cancel();
        _wakeEvent?.Dispose();
        Hotkeys?.Dispose();
        Tray?.Dispose();
        Core?.Dispose();
        _instanceMutex?.Dispose();
        Shutdown(0);
    }
}
