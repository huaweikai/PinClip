using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Microsoft.Win32;

namespace PinClip.Windows.Platform;

public static class Win32Interop
{
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWA_BORDER_COLOR = 34;
    private const int DWMWA_SYSTEMBACKDROP_TYPE = 38;

    public const int DWMWCP_DEFAULT = 0;
    public const int DWMWCP_DONOTROUND = 1;
    public const int DWMWCP_ROUND = 2;
    public const int DWMWCP_ROUNDSMALL = 3;

    public const int DWMSBT_AUTO = 0;
    public const int DWMSBT_NONE = 1;
    public const int DWMSBT_MAINWINDOW = 2;      // Mica
    public const int DWMSBT_TRANSIENTWINDOW = 3; // Acrylic
    public const int DWMSBT_TABBEDWINDOW = 4;    // Mica Alt

    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOZORDER = 0x0004;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_FRAMECHANGED = 0x0020;
    private const uint SWP_SHOWWINDOW = 0x0040;
    private const int GWL_STYLE = -16;
    private const int WS_SYSMENU = 0x00080000;
    private static readonly IntPtr HWND_TOPMOST = new(-1);

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MARGINS
    {
        public int Left;
        public int Right;
        public int Top;
        public int Bottom;
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [DllImport("dwmapi.dll")]
    private static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref MARGINS pMarInset);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetCursorPos(out POINT lpPoint);

    private const uint MONITOR_DEFAULTTONEAREST = 2;
    private const int MDT_EFFECTIVE_DPI = 0;

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromPoint(POINT pt, uint dwFlags);

    [DllImport("shcore.dll")]
    private static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int x,
        int y,
        int cx,
        int cy,
        uint uFlags);

    public static (int X, int Y) GetPhysicalCursorPos()
    {
        return GetCursorPos(out var pt) ? (pt.X, pt.Y) : (0, 0);
    }

    /// <summary>
    /// Attaches Win11 custom-chrome lifecycle before first paint (strips native Win32 caption
    /// buttons on extended-glass windows while preserving Mica/Acrylic, rounded corners,
    /// resizing, and Alt+F4).
    /// </summary>
    public static void ConfigureCustomChrome(Window window, int backdropType)
    {
        window.Tag = backdropType;
        window.SourceInitialized += (_, _) => ApplyWin11Chrome(window, ThemeService.IsDark, backdropType);
        window.StateChanged += (_, _) => StripNativeCaptionButtons(new WindowInteropHelper(window).Handle);
        window.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == System.Windows.Input.Key.System
                && e.SystemKey == System.Windows.Input.Key.F4
                && System.Windows.Input.Keyboard.Modifiers == System.Windows.Input.ModifierKeys.Alt)
            {
                e.Handled = true;
                window.Close();
            }
        };
    }

    private static void StripNativeCaptionButtons(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return;
        int style = GetWindowLong(hwnd, GWL_STYLE);
        if ((style & WS_SYSMENU) != 0)
        {
            _ = SetWindowLong(hwnd, GWL_STYLE, style & ~WS_SYSMENU);
            _ = SetWindowPos(
                hwnd,
                IntPtr.Zero,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        }
    }

    /// <summary>
    /// Enables genuine Windows 11 Mica / Acrylic hardware backdrop, rounded corners,
    /// dark/light chrome sync, and frameless glass extension while suppressing DWM's
    /// duplicate native caption buttons on custom-titlebar windows.
    /// </summary>
    public static void ApplyWin11Chrome(
        Window window,
        bool isDark,
        int backdropType = DWMSBT_MAINWINDOW,
        int cornerPref = DWMWCP_ROUND,
        bool hideNativeCaptionButtons = true)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;

        int darkVal = isDark ? 1 : 0;
        _ = DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkVal, sizeof(int));

        int corner = cornerPref;
        _ = DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref corner, sizeof(int));

        if (!window.AllowsTransparency && backdropType != DWMSBT_NONE)
        {
            if (hideNativeCaptionButtons)
            {
                StripNativeCaptionButtons(hwnd);
            }

            var src = HwndSource.FromHwnd(hwnd);
            if (src?.CompositionTarget is not null)
            {
                src.CompositionTarget.BackgroundColor = Colors.Transparent;
            }
            var margins = new MARGINS { Left = -1, Right = -1, Top = -1, Bottom = -1 };
            _ = DwmExtendFrameIntoClientArea(hwnd, ref margins);

            int backdrop = backdropType;
            _ = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, ref backdrop, sizeof(int));

            // Subtle crisp native border tint
            int borderColor = isDark ? 0x0038383E : 0x00D8DEE9; // BGR
            _ = DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, ref borderColor, sizeof(int));
        }
    }

    public static void SetPhysicalBoundsTopmost(Window window, int x, int y, int width, int height)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        _ = SetWindowPos(hwnd, HWND_TOPMOST, x, y, width, height, SWP_SHOWWINDOW);
    }

    public static bool IsSystemDarkTheme()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            if (key?.GetValue("AppsUseLightTheme") is int val)
            {
                return val == 0;
            }
        }
        catch
        {
            // Ignore registry read failure.
        }
        return false;
    }

    private const string AutostartRunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string AutostartValueName = "PinClip";

    public static bool GetAutostartEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(AutostartRunKey, false);
            return key?.GetValue(AutostartValueName) is string s && !string.IsNullOrWhiteSpace(s);
        }
        catch
        {
            return false;
        }
    }

    public static bool SetAutostartEnabled(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(AutostartRunKey, true);
            if (key is null) return false;
            if (enabled)
            {
                var exePath = Environment.ProcessPath;
                if (string.IsNullOrWhiteSpace(exePath)) return false;
                key.SetValue(AutostartValueName, $"\"{exePath}\"");
                return true;
            }
            key.DeleteValue(AutostartValueName, false);
            return false;
        }
        catch
        {
            return GetAutostartEnabled();
        }
    }

    public static void OpenFolderInExplorer(string path)
    {
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = "explorer.exe",
                Arguments = $"\"{path}\"",
                UseShellExecute = true
            });
        }
        catch
        {
            // Ignore launch failures.
        }
    }

    public static void OpenUrlInBrowser(Uri uri)
    {
        if (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps) return;
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = uri.AbsoluteUri,
                UseShellExecute = true
            });
        }
        catch
        {
            // Ignore browser launch failures.
        }
    }

    public static void TryDeleteFile(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return;
        try
        {
            if (System.IO.File.Exists(path))
            {
                System.IO.File.Delete(path);
            }
        }
        catch
        {
            // Ignore transient file lock on temp PNG cleanup.
        }
    }

    /// <summary>
    /// Returns the working area (in WPF DIPs) and exact Per-Monitor DPI scale of the monitor
    /// containing the cursor (safe to call before Window.Show()).
    /// </summary>
    public static (Rect WorkAreaDips, double DpiScaleX, double DpiScaleY) GetMonitorInfoAtCursor(Window window)
    {
        var (cx, cy) = GetPhysicalCursorPos();
        var fallbackDpi = VisualTreeHelper.GetDpi(window);
        double scaleX = Math.Max(fallbackDpi.DpiScaleX, 1.0);
        double scaleY = Math.Max(fallbackDpi.DpiScaleY, 1.0);

        try
        {
            var hMon = MonitorFromPoint(new POINT { X = cx, Y = cy }, MONITOR_DEFAULTTONEAREST);
            if (hMon != IntPtr.Zero && GetDpiForMonitor(hMon, MDT_EFFECTIVE_DPI, out uint dx, out uint dy) == 0 && dx > 0 && dy > 0)
            {
                scaleX = Math.Max(dx / 96.0, 1.0);
                scaleY = Math.Max(dy / 96.0, 1.0);
            }

            var screen = System.Windows.Forms.Screen.FromPoint(new System.Drawing.Point(cx, cy));
            var wa = screen.WorkingArea;
            return (
                new Rect(wa.Left / scaleX, wa.Top / scaleY, wa.Width / scaleX, wa.Height / scaleY),
                scaleX,
                scaleY);
        }
        catch
        {
            return (SystemParameters.WorkArea, scaleX, scaleY);
        }
    }
}
