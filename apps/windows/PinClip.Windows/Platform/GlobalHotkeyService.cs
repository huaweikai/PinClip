using System.Runtime.InteropServices;
using System.Windows.Interop;
using PinClip.Windows.Core;

namespace PinClip.Windows.Platform;

public enum HotkeyAction
{
    Clipboard = 1,
    Translate = 2,
    ScreenshotAnnotate = 4,
    PinClipboard = 8,
    CancelDelayCapture = 16,
    PasteStackNext = 32
}

public sealed class GlobalHotkeyService : IDisposable
{
    private const int WM_HOTKEY = 0x0312;
    private const uint MOD_ALT = 0x0001;
    private const uint MOD_CONTROL = 0x0002;
    private const uint MOD_SHIFT = 0x0004;
    private const uint MOD_WIN = 0x0008;
    private const uint MOD_NOREPEAT = 0x4000;
    private const uint VK_ESCAPE = 0x1B;

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    private readonly HwndSource _messageWindow;
    private readonly HashSet<int> _registeredIds = [];
    private ShortcutConfig _currentConfig = new();
    private bool _paused;
    private bool _delayCancelRegistered;
    private bool _pasteStackNextRegistered;
    private bool _disposed;

    public event Action<HotkeyAction>? HotkeyPressed;

    public GlobalHotkeyService()
    {
        var parameters = new HwndSourceParameters("PinClipHotkeySink")
        {
            Width = 0,
            Height = 0,
            WindowStyle = 0,
            ParentWindow = new IntPtr(-3) // HWND_MESSAGE
        };
        _messageWindow = new HwndSource(parameters);
        _messageWindow.AddHook(WndProc);
    }

    public List<string> ApplyConfig(ShortcutConfig config)
    {
        if (_disposed) return [];
        _currentConfig = config;
        UnregisterAll();
        var errors = new List<string>();
        if (_paused) return errors;

        TryRegister(HotkeyAction.Clipboard, config.Clipboard, errors);
        TryRegister(HotkeyAction.Translate, config.Translate, errors);
        TryRegister(HotkeyAction.ScreenshotAnnotate, config.Screenshot, errors);
        TryRegister(HotkeyAction.PinClipboard, config.PinClipboard, errors);
        return errors;
    }

    public void SetPaused(bool paused)
    {
        if (_disposed || _paused == paused) return;
        _paused = paused;
        if (_paused)
        {
            UnregisterAll();
        }
        else
        {
            ApplyConfig(_currentConfig);
        }
    }

    public bool RegisterDelayCancel()
    {
        if (_disposed) return false;
        if (!_delayCancelRegistered)
        {
            _delayCancelRegistered = RegisterHotKey(
                _messageWindow.Handle, (int)HotkeyAction.CancelDelayCapture, MOD_NOREPEAT, VK_ESCAPE);
        }
        return _delayCancelRegistered;
    }

    public void UnregisterDelayCancel()
    {
        if (!_delayCancelRegistered) return;
        _ = UnregisterHotKey(_messageWindow.Handle, (int)HotkeyAction.CancelDelayCapture);
        _delayCancelRegistered = false;
    }

    public bool RegisterPasteStackNext()
    {
        if (_disposed) return false;
        if (!_pasteStackNextRegistered)
        {
            _pasteStackNextRegistered = RegisterHotKey(
                _messageWindow.Handle,
                (int)HotkeyAction.PasteStackNext,
                MOD_ALT | MOD_SHIFT | MOD_NOREPEAT,
                (uint)'V');
        }
        return _pasteStackNextRegistered;
    }

    public void UnregisterPasteStackNext()
    {
        if (!_pasteStackNextRegistered) return;
        _ = UnregisterHotKey(_messageWindow.Handle, (int)HotkeyAction.PasteStackNext);
        _pasteStackNextRegistered = false;
    }

    private void TryRegister(HotkeyAction action, string shortcut, List<string> errors)
    {
        if (!TryParseShortcut(shortcut, out var mods, out var vk))
        {
            errors.Add($"无法解析快捷键 {action}: {shortcut}");
            return;
        }

        var id = (int)action;
        if (RegisterHotKey(_messageWindow.Handle, id, mods | MOD_NOREPEAT, vk))
        {
            _registeredIds.Add(id);
        }
        else
        {
            errors.Add($"快捷键已被其他应用占用: {shortcut}");
        }
    }

    private void UnregisterAll()
    {
        foreach (var id in _registeredIds)
        {
            _ = UnregisterHotKey(_messageWindow.Handle, id);
        }
        _registeredIds.Clear();
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_HOTKEY)
        {
            var id = wParam.ToInt32();
            bool isRegistered = id == (int)HotkeyAction.CancelDelayCapture
                ? _delayCancelRegistered
                : id == (int)HotkeyAction.PasteStackNext
                    ? _pasteStackNextRegistered
                    : !_paused && _registeredIds.Contains(id);
            if (isRegistered)
            {
                HotkeyPressed?.Invoke((HotkeyAction)id);
                handled = true;
            }
        }
        return IntPtr.Zero;
    }

    public static bool TryParseShortcut(string shortcut, out uint modifiers, out uint vk)
    {
        modifiers = 0;
        vk = 0;
        if (string.IsNullOrWhiteSpace(shortcut)) return false;

        var parts = shortcut.Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        foreach (var part in parts)
        {
            switch (part.ToLowerInvariant())
            {
                case "ctrl":
                case "control":
                case "cmdorctrl":
                case "commandorcontrol":
                    modifiers |= MOD_CONTROL;
                    break;
                case "alt":
                case "option":
                case "opt":
                    modifiers |= MOD_ALT;
                    break;
                case "shift":
                    modifiers |= MOD_SHIFT;
                    break;
                case "win":
                case "super":
                case "meta":
                case "cmd":
                case "command":
                    modifiers |= MOD_WIN;
                    break;
                default:
                    if (!TryMapKeyToVk(part, out vk))
                    {
                        return false;
                    }
                    break;
            }
        }

        return modifiers != 0 && vk != 0;
    }

    private static bool TryMapKeyToVk(string token, out uint vk)
    {
        vk = 0;
        if (token.Length == 1)
        {
            char c = char.ToUpperInvariant(token[0]);
            if (c is >= 'A' and <= 'Z' or >= '0' and <= '9')
            {
                vk = c;
                return true;
            }
        }

        if (token.StartsWith('F') || token.StartsWith('f'))
        {
            if (int.TryParse(token.AsSpan(1), out var fNum) && fNum is >= 1 and <= 24)
            {
                vk = (uint)(0x70 + (fNum - 1));
                return true;
            }
        }

        vk = token.ToLowerInvariant() switch
        {
            "space" => 0x20,
            "tab" => 0x09,
            "enter" or "return" => 0x0D,
            "backspace" => 0x08,
            "delete" or "del" => 0x2E,
            "insert" or "ins" => 0x2D,
            "home" => 0x24,
            "end" => 0x23,
            "pageup" => 0x21,
            "pagedown" => 0x22,
            "up" or "arrowup" => 0x26,
            "down" or "arrowdown" => 0x28,
            "left" or "arrowleft" => 0x25,
            "right" or "arrowright" => 0x27,
            "-" or "minus" => 0xBD,
            "=" or "equal" => 0xBB,
            "[" or "bracketleft" => 0xDB,
            "]" or "bracketright" => 0xDD,
            ";" or "semicolon" => 0xBA,
            "'" or "quote" => 0xDE,
            "," or "comma" => 0xBC,
            "." or "period" => 0xBE,
            "/" or "slash" => 0xBF,
            "\\" or "backslash" => 0xDC,
            "`" or "backquote" => 0xC0,
            _ => 0
        };
        return vk != 0;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        UnregisterDelayCancel();
        UnregisterPasteStackNext();
        UnregisterAll();
        _messageWindow.RemoveHook(WndProc);
        _messageWindow.Dispose();
    }
}
