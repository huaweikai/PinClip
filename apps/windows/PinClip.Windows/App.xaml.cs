using System.Threading;
using System.Windows;
using PinClip.Windows.Core;
using PinClip.Windows.Features.Capture;
using PinClip.Windows.Features.Clipboard;
using PinClip.Windows.Features.Editor;
using PinClip.Windows.Features.Pins;
using PinClip.Windows.Features.Settings;
using PinClip.Windows.Features.Translate;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;

namespace PinClip.Windows;

public partial class App : System.Windows.Application
{
    private const string SingleInstanceMutexName = "Local\\PinClip_Native_SingleInstance_Mutex";
    private const string SingleInstanceWakeEventName = "Local\\PinClip_Native_WakeEvent";

    private Mutex? _instanceMutex;
    private EventWaitHandle? _wakeEvent;
    private CancellationTokenSource? _wakeCts;
    private System.Threading.Timer? _autoBackupTimer;
    private volatile bool _isExiting;
    private ShortcutConfig _shortcuts = new();

    public static App CurrentApp => (App)Current;
    public PinClipClient Core { get; private set; } = null!;
    public GlobalHotkeyService Hotkeys { get; private set; } = null!;
    public TrayIconService Tray { get; private set; } = null!;

    private ClipboardCoordinator _clipboard = null!;
    private TranslateCoordinator _translate = null!;
    private CaptureCoordinator _capture = null!;
    private PasteStackCoordinator _pasteStack = null!;
    private EditorCoordinator _editor = null!;
    private SettingsCoordinator _settings = null!;
    private PinCoordinator _pins = null!;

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

        Hotkeys = new GlobalHotkeyService();
        Hotkeys.HotkeyPressed += OnHotkeyPressed;
        _translate = new TranslateCoordinator(Core, Dispatcher, OpenTextPinWindow, () => ScheduleMemoryTrim());
        _settings = new SettingsCoordinator(Core, Hotkeys, () => ScheduleMemoryTrim(compactLoh: false));
        _editor = new EditorCoordinator(
            Core,
            (path, width, height, ownsTempFile) => OpenPinWindow(path, width, height, ownsTempFile),
            OpenTranslateWithImageFile,
            () => ScheduleMemoryTrim());
        _pins = new PinCoordinator(
            Core,
            OpenTranslateWithImageFile,
            _editor.Show,
            RefreshTrayMenu,
            () => ScheduleMemoryTrim(),
            ShowNotice);
        _pins.ApplyFocusGlow(settings.PinFocusGlow);
        _clipboard = new ClipboardCoordinator(
            Core,
            OpenTranslateWithText,
            OpenTranslateWithImageFile,
            (path, width, height) =>
            {
                try { _editor.ShowIndependent(path, width, height); }
                catch { ShowNotice(L10n.PinToastEditFailed); }
            },
            (path, width, height, ownsTempFile) => OpenPinWindow(path, width, height, ownsTempFile),
            OpenTextPinWindow);
        _pasteStack = new PasteStackCoordinator(Core, Hotkeys, RefreshTrayMenu);
        _capture = new CaptureCoordinator(
            Core,
            Hotkeys,
            Dispatcher,
            _clipboard.HideForCapture,
            _pins.AcceptImage,
            OpenTranslateWithImageFile,
            RefreshTrayMenu,
            ScheduleMemoryTrim,
            ShowNotice);

        Tray = new TrayIconService(
            openClipboard: ToggleClipboardWindow,
            openTranslate: OpenTranslateEmpty,
            startScreenshotTranslate: () => StartScreenshotFlow("translate"),
            startScreenshotAnnotate: () => StartScreenshotFlow("annotate"),
            openSettings: OpenSettingsWindow,
            exitApp: ExitApplication,
            unlockClickThrough: _pins.UnlockAllClickThrough,
            toggleAllPins: ToggleAllPinsVisibility,
            pinClipboard: PinCurrentClipboard,
            repeatLastCapture: () => StartScreenshotFlow("annotate", useLastRegion: true),
            startDelayCapture3s: () => StartDelayCapture(3, "annotate"),
            startDelayCapture5s: () => StartDelayCapture(5, "annotate"),
            togglePasteStack: _pasteStack.Toggle,
            startScreenshotOcr: () => StartScreenshotFlow("ocr_copy"));

        _shortcuts = Core.GetShortcuts();
        var hotkeyErrors = Hotkeys.ApplyConfig(_shortcuts);
        RefreshTrayMenu();

        Core.LanguageChanged += () =>
        {
            if (_isExiting) return;
            var latest = Core.GetAppSettings();
            I18n.SetLocale(latest.ResolvedLocale);
            RefreshTrayMenu();
            _clipboard.RefreshLocalizedText();
            _pasteStack.RefreshLocalizedText();
            _translate.RefreshLocalizedText();
            _editor.RefreshLocalizedText();
            _settings.RefreshLocalizedText();
            _pins.RefreshLocalizedText();
        };

        Core.ThemeChanged += () =>
        {
            if (_isExiting) return;
            var latest = Core.GetAppSettings();
            ThemeService.Apply(latest.Theme);
        };

        Core.MotionChanged += () =>
        {
            if (_isExiting) return;
            var latest = Core.GetAppSettings();
            PinMotion.ApplyLevel(latest.MotionLevel);
        };

        Core.PinGlowChanged += () =>
        {
            if (_isExiting) return;
            var latest = Core.GetAppSettings();
            _pins.ApplyFocusGlow(latest.PinFocusGlow);
        };

        Core.ShortcutsChanged += () =>
        {
            if (_isExiting) return;
            _shortcuts = Core.GetShortcuts();
            Hotkeys.ApplyConfig(_shortcuts);
            RefreshTrayMenu();
        };

        Core.PasteStackChanged += OnPasteStackChanged;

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
        if (_isExiting) return;
        _ = Task.Delay(delayMs).ContinueWith(_ =>
        {
            Dispatcher.BeginInvoke(System.Windows.Threading.DispatcherPriority.ApplicationIdle, () =>
            {
                if (_isExiting) return;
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

    private void OnPasteStackChanged()
    {
        if (!_isExiting) _pasteStack.Refresh();
    }

    private void OnHotkeyPressed(HotkeyAction action)
    {
        if (_isExiting) return;
        switch (action)
        {
            case HotkeyAction.Clipboard:
                ToggleClipboardWindow();
                break;
            case HotkeyAction.Translate:
                _translate.ShowSelection();
                break;
            case HotkeyAction.ScreenshotAnnotate:
                StartScreenshotFlow("annotate");
                break;
            case HotkeyAction.PinClipboard:
                PinCurrentClipboard();
                break;
            case HotkeyAction.CancelDelayCapture:
                _capture.CancelDelay();
                break;
            case HotkeyAction.PasteStackNext:
                _pasteStack.PasteNext();
                break;
        }
    }

    public void ToggleClipboardWindow() => _clipboard.Toggle();

    public void OpenTranslateEmpty() => _translate.ShowEmpty();

    public void OpenTranslateWithText(string text) => _translate.ShowText(text);

    public void OpenTranslateWithImageFile(string pngPath, uint width, uint height, bool ownsTempFile = true)
        => _translate.ShowImage(pngPath, width, height, ownsTempFile);

    private void ShowNotice(string message)
    {
        if (!_isExiting) Tray.ShowBalloon("PinClip", message);
    }

    private void RefreshTrayMenu()
    {
        if (_isExiting) return;
        Tray?.RefreshMenu(
            _shortcuts,
            _pins.ClickThroughCount,
            _capture.HasLastRegion,
            _pins.Count,
            _pins.AreHidden,
            _pasteStack.IsActive,
            _pasteStack.Count);
    }

    public void StartDelayCapture(int seconds, string mode) => _capture.StartDelay(seconds, mode);

    public void StartScreenshotFlow(string mode, bool useLastRegion = false) => _capture.Start(mode, useLastRegion);

    public void ToggleAllPinsVisibility() => _pins.ToggleAllVisibility();

    public void PinCurrentClipboard() => _pins.PinCurrentClipboard();

    public void OpenPinWindow(
        string pngPath,
        double displayWidth,
        double displayHeight,
        bool ownsTempFile = true,
        Rect? sourceScreenRect = null,
        bool initialOcr = false)
        => _pins.ShowImage(pngPath, displayWidth, displayHeight, ownsTempFile, sourceScreenRect, initialOcr);

    public void OpenTextPinWindow(string text, bool isCode) => _pins.ShowText(text, isCode);

    public void OpenSettingsWindow()
    {
        if (!_isExiting) _settings?.Show();
    }

    public void ExitApplication()
    {
        if (_isExiting || _settings?.ConfirmClose() == false) return;
        _isExiting = true;
        Core.PasteStackChanged -= OnPasteStackChanged;
        _autoBackupTimer?.Dispose();
        _autoBackupTimer = null;
        _wakeCts?.Cancel();
        _wakeEvent?.Dispose();
        Hotkeys.HotkeyPressed -= OnHotkeyPressed;
        _capture.Shutdown();
        try { _pasteStack.Close(); } catch { /* ignore */ }
        Hotkeys.Dispose();
        Tray.Dispose();
        try { _clipboard.Close(); } catch { /* ignore */ }
        try { _translate?.Close(); } catch { /* ignore */ }
        _editor?.CloseAll();
        try { _settings?.Close(); } catch { /* ignore */ }
        _pins?.CloseAll();

        Core?.Dispose();
        _instanceMutex?.Dispose();
        Shutdown(0);
    }
}
