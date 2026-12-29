using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Interop;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;

namespace PinClip.Windows.Platform;

/// <summary>
/// Pure Win32 Shell_NotifyIconW + WPF Fluent ContextMenu system tray service.
/// Avoids pulling in System.Windows.Forms (~25 MB) while supporting HiDPI icons,
/// Explorer restart recovery (TaskbarCreated), native balloon tips, and Win11 dark/light menus.
/// </summary>
public sealed class TrayIconService : IDisposable
{
    private const int WmApp = 0x8000;
    private const int WmTrayIcon = WmApp + 0x101;
    private const int WmActivateApp = 0x001C;
    private const int WmLButtonDblClk = 0x0203;
    private const int WmRButtonUp = 0x0205;
    private const int WmContextMenu = 0x007B;

    private const uint NimAdd = 0x00000000;
    private const uint NimModify = 0x00000001;
    private const uint NimDelete = 0x00000002;
    private const uint NimSetVersion = 0x00000004;

    private const uint NifMessage = 0x00000001;
    private const uint NifIcon = 0x00000002;
    private const uint NifTip = 0x00000004;
    private const uint NifInfo = 0x00000010;
    private const uint NiifInfo = 0x00000001;
    private const uint NotifyIconVersion4 = 4;

    private const int SmCxSmIcon = 49;
    private const int SmCySmIcon = 50;
    private const int WsPopup = unchecked((int)0x80000000);
    private const int WsExToolWindow = 0x00000080;

    private readonly HwndSource _hwndSource;
    private readonly uint _taskbarCreatedMsg;
    private readonly IntPtr _hIcon;
    private readonly bool _ownsIcon;
    private readonly Action _openClipboard;
    private readonly Action _openTranslate;
    private readonly Action _startScreenshotTranslate;
    private readonly Action _startScreenshotAnnotate;
    private readonly Action? _startScreenshotOcr;
    private readonly Action _openSettings;
    private readonly Action _exitApp;
    private readonly Action? _unlockClickThrough;
    private readonly Action? _toggleAllPins;
    private readonly Action? _pinClipboard;
    private readonly Action? _repeatLastCapture;
    private readonly Action? _startDelayCapture3s;
    private readonly Action? _startDelayCapture5s;
    private readonly Action? _togglePasteStack;

    private ContextMenu _contextMenu = new();
    private bool _iconAdded;
    private bool _useVersion4;
    private bool _disposed;

    public TrayIconService(
        Action openClipboard,
        Action openTranslate,
        Action startScreenshotTranslate,
        Action startScreenshotAnnotate,
        Action openSettings,
        Action exitApp,
        Action? unlockClickThrough = null,
        Action? toggleAllPins = null,
        Action? pinClipboard = null,
        Action? repeatLastCapture = null,
        Action? startDelayCapture3s = null,
        Action? startDelayCapture5s = null,
        Action? togglePasteStack = null,
        Action? startScreenshotOcr = null)
    {
        _openClipboard = openClipboard;
        _openTranslate = openTranslate;
        _startScreenshotTranslate = startScreenshotTranslate;
        _startScreenshotAnnotate = startScreenshotAnnotate;
        _startScreenshotOcr = startScreenshotOcr;
        _openSettings = openSettings;
        _exitApp = exitApp;
        _unlockClickThrough = unlockClickThrough;
        _toggleAllPins = toggleAllPins;
        _pinClipboard = pinClipboard;
        _repeatLastCapture = repeatLastCapture;
        _startDelayCapture3s = startDelayCapture3s;
        _startDelayCapture5s = startDelayCapture5s;
        _togglePasteStack = togglePasteStack;

        var parameters = new HwndSourceParameters("PinClipTrayHost")
        {
            Width = 0,
            Height = 0,
            PositionX = 0,
            PositionY = 0,
            WindowStyle = WsPopup,
            ExtendedWindowStyle = WsExToolWindow,
            ParentWindow = IntPtr.Zero
        };
        _hwndSource = new HwndSource(parameters);
        _hwndSource.AddHook(WndProc);
        _taskbarCreatedMsg = RegisterWindowMessageW("TaskbarCreated");

        (_hIcon, _ownsIcon) = LoadTrayIconHandle();
        AddTrayIcon();
    }

    public void RefreshMenu(
        ShortcutConfig shortcuts,
        int clickThroughCount = 0,
        bool hasLastCapture = false,
        int totalPinCount = 0,
        bool pinsHidden = false,
        bool pasteStackActive = false,
        int pasteStackCount = 0)
    {
        var menu = new ContextMenu();

        bool addedPinBanner = false;
        if (clickThroughCount > 0 && _unlockClickThrough is not null)
        {
            menu.Items.Add(CreateItem($"{L10n.MenuUnlockPinPassthrough} ({clickThroughCount})", _unlockClickThrough));
            addedPinBanner = true;
        }
        if (totalPinCount > 0 && _toggleAllPins is not null)
        {
            string pinToggleLabel = pinsHidden
                ? $"{L10n.MenuShowAllPins} ({totalPinCount})"
                : $"{L10n.MenuHideAllPins} ({totalPinCount})";
            menu.Items.Add(CreateItem(pinToggleLabel, _toggleAllPins));
            addedPinBanner = true;
        }
        if (addedPinBanner)
        {
            menu.Items.Add(new Separator());
        }

        menu.Items.Add(CreateItem($"{L10n.MenuClipboard}   ({shortcuts.Clipboard})", _openClipboard));
        if (_togglePasteStack is not null)
        {
            string stackLabel = pasteStackActive
                ? $"{L10n.MenuPasteStackStop} ({pasteStackCount})"
                : L10n.MenuPasteStack;
            menu.Items.Add(CreateItem(stackLabel, _togglePasteStack));
        }
        menu.Items.Add(CreateItem($"{L10n.MenuTranslate}   ({shortcuts.Translate})", _openTranslate));
        menu.Items.Add(CreateItem($"{L10n.MenuScreenshotPin}   ({shortcuts.Screenshot})", _startScreenshotAnnotate));
        if (_pinClipboard is not null)
        {
            menu.Items.Add(CreateItem($"{L10n.MenuPinClipboard}   ({shortcuts.PinClipboard})", _pinClipboard));
        }
        if (hasLastCapture && _repeatLastCapture is not null)
        {
            menu.Items.Add(CreateItem(L10n.MenuRepeatLastCapture, _repeatLastCapture));
        }
        if (_startDelayCapture3s is not null)
        {
            menu.Items.Add(CreateItem(L10n.MenuDelayCapture3s, _startDelayCapture3s));
        }
        if (_startDelayCapture5s is not null)
        {
            menu.Items.Add(CreateItem(L10n.MenuDelayCapture5s, _startDelayCapture5s));
        }
        menu.Items.Add(CreateItem(L10n.MenuScreenshotTranslate, _startScreenshotTranslate));
        if (_startScreenshotOcr is not null)
        {
            menu.Items.Add(CreateItem(L10n.MenuScreenshotOcr, _startScreenshotOcr));
        }
        menu.Items.Add(new Separator());
        menu.Items.Add(CreateItem(L10n.MenuSettings, _openSettings));
        menu.Items.Add(CreateItem(L10n.MenuQuit, _exitApp));

        _contextMenu.IsOpen = false;
        _contextMenu = menu;
    }

    public void ShowBalloon(string title, string message)
    {
        if (_disposed || !_iconAdded) return;

        var nid = CreateBaseNotifyData();
        nid.uFlags = NifInfo;
        nid.dwInfoFlags = NiifInfo;
        nid.szInfoTitle = Truncate(title, 63);
        nid.szInfo = Truncate(message, 255);
        _ = Shell_NotifyIconW(NimModify, ref nid);
    }

    private void AddTrayIcon()
    {
        if (_disposed) return;

        var nid = CreateBaseNotifyData();
        nid.uFlags = NifMessage | NifIcon | NifTip;
        nid.uCallbackMessage = WmTrayIcon;
        nid.hIcon = _hIcon;
        nid.szTip = "PinClip";

        _iconAdded = Shell_NotifyIconW(NimAdd, ref nid);
        if (_iconAdded)
        {
            nid.uTimeoutOrVersion = NotifyIconVersion4;
            _useVersion4 = Shell_NotifyIconW(NimSetVersion, ref nid);
        }
    }

    private NotifyIconDataW CreateBaseNotifyData()
    {
        return new NotifyIconDataW
        {
            cbSize = (uint)Marshal.SizeOf<NotifyIconDataW>(),
            hWnd = _hwndSource.Handle,
            uID = 1,
            szTip = string.Empty,
            szInfo = string.Empty,
            szInfoTitle = string.Empty
        };
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (_taskbarCreatedMsg != 0 && (uint)msg == _taskbarCreatedMsg)
        {
            AddTrayIcon();
            return IntPtr.Zero;
        }

        if (msg == WmActivateApp && wParam == IntPtr.Zero)
        {
            if (_contextMenu.IsOpen)
            {
                _contextMenu.IsOpen = false;
            }
            return IntPtr.Zero;
        }

        if (msg == WmTrayIcon)
        {
            // Under NOTIFYICON_VERSION_4, the mouse event is in the low word of lParam.
            int evt = unchecked((int)(lParam.ToInt64() & 0xFFFF));
            switch (evt)
            {
                case WmLButtonDblClk:
                    _contextMenu.IsOpen = false;
                    _openSettings();
                    handled = true;
                    break;

                case WmContextMenu when _useVersion4:
                case WmRButtonUp when !_useVersion4:
                    ShowContextMenu();
                    handled = true;
                    break;
            }
        }

        return IntPtr.Zero;
    }

    private void ShowContextMenu()
    {
        if (_disposed) return;

        // Bringing the hidden host window to the foreground ensures clicking anywhere outside dismisses the menu.
        _ = SetForegroundWindow(_hwndSource.Handle);
        _contextMenu.Placement = PlacementMode.MousePoint;
        _contextMenu.IsOpen = true;
    }

    private static MenuItem CreateItem(string text, Action onClick)
    {
        var item = new MenuItem { Header = text };
        item.Click += (_, _) => onClick();
        return item;
    }

    private static (IntPtr Handle, bool Owned) LoadTrayIconHandle()
    {
        int cx = Math.Max(16, GetSystemMetrics(SmCxSmIcon));
        int cy = Math.Max(16, GetSystemMetrics(SmCySmIcon));

        string? exePath = Environment.ProcessPath;
        if (!string.IsNullOrWhiteSpace(exePath))
        {
            var icons = new IntPtr[1];
            uint extracted = PrivateExtractIconsW(exePath, 0, cx, cy, icons, IntPtr.Zero, 1, 0);
            if (extracted > 0 && icons[0] != IntPtr.Zero)
            {
                return (icons[0], true);
            }
        }

        // Fallback to standard Windows application icon (shared handle, do not destroy)
        IntPtr fallback = LoadIconW(IntPtr.Zero, new IntPtr(32512));
        return (fallback, false);
    }

    private static string Truncate(string? value, int maxLen)
    {
        if (string.IsNullOrEmpty(value)) return string.Empty;
        return value.Length <= maxLen ? value : value[..maxLen];
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        _contextMenu.IsOpen = false;

        if (_iconAdded)
        {
            var nid = CreateBaseNotifyData();
            _ = Shell_NotifyIconW(NimDelete, ref nid);
            _iconAdded = false;
        }

        _hwndSource.RemoveHook(WndProc);
        _hwndSource.Dispose();

        if (_ownsIcon && _hIcon != IntPtr.Zero)
        {
            _ = DestroyIcon(_hIcon);
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconDataW
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string szInfo;
        public uint uTimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public IntPtr hBalloonIcon;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Shell_NotifyIconW(uint dwMessage, ref NotifyIconDataW lpData);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessageW(string lpString);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint PrivateExtractIconsW(
        string szFileName,
        int nIconIndex,
        int cxIcon,
        int cyIcon,
        [Out] IntPtr[] phicon,
        IntPtr piconid,
        uint nIcons,
        uint flags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadIconW(IntPtr hInstance, IntPtr lpIconName);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(IntPtr hIcon);
}
