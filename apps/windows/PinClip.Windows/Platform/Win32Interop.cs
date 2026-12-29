using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Microsoft.Win32;

namespace PinClip.Windows.Platform;

public sealed record WindowSnapCandidate(
    Rect PhysicalLocalRect,
    string Title);

public sealed record FrozenMonitorCapture(
    IntPtr Monitor,
    int X,
    int Y,
    int Width,
    int Height,
    System.Windows.Media.Imaging.BitmapSource Bitmap);

public static class Win32Interop
{
    private const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;
    private const int DWMWA_CLOAKED = 14;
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
    private const int GWL_EXSTYLE = -20;
    private const int WS_SYSMENU = 0x00080000;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int WS_EX_TRANSPARENT = 0x00000020;
    private const int WS_EX_LAYERED = 0x00080000;
    private static readonly IntPtr HWND_TOPMOST = new(-1);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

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
    private static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out int attrValue, int attrSize);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out RECT attrValue, int attrSize);

    [DllImport("dwmapi.dll")]
    private static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref MARGINS pMarInset);

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetLayeredWindowAttributes(IntPtr hwnd, out uint crKey, out byte bAlpha, out uint dwFlags);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetCursorPos(out POINT lpPoint);

    private const uint MONITOR_DEFAULTTONEAREST = 2;
    private const int MDT_EFFECTIVE_DPI = 0;

    private const uint SRCCOPY = 0x00CC0020;
    private const uint CAPTUREBLT = 0x40000000;
    private const uint DIB_RGB_COLORS = 0;

    [StructLayout(LayoutKind.Sequential)]
    private struct MONITORINFO
    {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFOHEADER
    {
        public uint biSize;
        public int biWidth;
        public int biHeight;
        public ushort biPlanes;
        public ushort biBitCount;
        public uint biCompression;
        public uint biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public uint biClrUsed;
        public uint biClrImportant;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFO
    {
        public BITMAPINFOHEADER bmiHeader;
        public uint bmiColors;
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetProcessWorkingSetSize(IntPtr hProcess, IntPtr dwMinimumWorkingSetSize, IntPtr dwMaximumWorkingSetSize);

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromPoint(POINT pt, uint dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateCompatibleDC(IntPtr hdc);

    [DllImport("gdi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeleteDC(IntPtr hdc);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr CreateDIBSection(
        IntPtr hdc,
        ref BITMAPINFO pbmi,
        uint iUsage,
        out IntPtr ppvBits,
        IntPtr hSection,
        uint dwOffset);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern IntPtr SelectObject(IntPtr hdc, IntPtr hgdiobj);

    [DllImport("gdi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeleteObject(IntPtr hObject);

    [DllImport("gdi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool BitBlt(
        IntPtr hdcDest,
        int nXDest,
        int nYDest,
        int nWidth,
        int nHeight,
        IntPtr hdcSrc,
        int nXSrc,
        int nYSrc,
        uint dwRop);

    [DllImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GdiFlush();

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

    public static void SetWindowClickThrough(Window window, bool enabled)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        int exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        int nextStyle = enabled ? (exStyle | WS_EX_TRANSPARENT) : (exStyle & ~WS_EX_TRANSPARENT);
        if (nextStyle != exStyle)
        {
            _ = SetWindowLong(hwnd, GWL_EXSTYLE, nextStyle);
        }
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
    /// Writes a BitmapSource to the Windows clipboard via STA-native WPF Clipboard API
    /// (DIB/Bitmap + lossless PNG stream) with retry backoff for transient clipboard locks.
    /// Avoids Win32 arboard OpenClipboard(NULL) / ERROR_CLIPBOARD_NOT_OPEN (1418) races on STA threads.
    /// </summary>
    public static bool TrySetClipboardImage(System.Windows.Media.Imaging.BitmapSource bitmap)
    {
        byte[]? pngBytes = null;
        try
        {
            var enc = new System.Windows.Media.Imaging.PngBitmapEncoder();
            enc.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(bitmap));
            using var ms = new System.IO.MemoryStream();
            enc.Save(ms);
            pngBytes = ms.ToArray();
        }
        catch
        {
            // Fallback to DIB-only if PNG encoding fails.
        }

        for (int attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                var data = new System.Windows.DataObject();
                data.SetImage(bitmap);
                if (pngBytes is not null)
                {
                    data.SetData("PNG", new System.IO.MemoryStream(pngBytes), autoConvert: false);
                }
                System.Windows.Clipboard.SetDataObject(data, copy: true);
                return true;
            }
            catch
            {
                if (attempt < 4)
                {
                    Thread.Sleep(25 * (attempt + 1));
                }
            }
        }

        return false;
    }

    /// <summary>
    /// Writes an already-encoded PNG file directly to the Windows clipboard via STA-native WPF
    /// Clipboard API (both Bitmap/DIB and original lossless PNG bytes) with retry backoff.
    /// </summary>
    public static bool TrySetClipboardPngFile(string pngPath)
    {
        if (string.IsNullOrWhiteSpace(pngPath) || !System.IO.File.Exists(pngPath)) return false;

        byte[] pngBytes;
        System.Windows.Media.Imaging.BitmapImage bmp;
        try
        {
            pngBytes = System.IO.File.ReadAllBytes(pngPath);
            bmp = new System.Windows.Media.Imaging.BitmapImage();
            using (var ms = new System.IO.MemoryStream(pngBytes))
            {
                bmp.BeginInit();
                bmp.CacheOption = System.Windows.Media.Imaging.BitmapCacheOption.OnLoad;
                bmp.StreamSource = ms;
                bmp.EndInit();
            }
            bmp.Freeze();
        }
        catch
        {
            return false;
        }

        for (int attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                var data = new System.Windows.DataObject();
                data.SetImage(bmp);
                data.SetData("PNG", new System.IO.MemoryStream(pngBytes), autoConvert: false);
                System.Windows.Clipboard.SetDataObject(data, copy: true);
                return true;
            }
            catch
            {
                if (attempt < 4)
                {
                    Thread.Sleep(25 * (attempt + 1));
                }
            }
        }

        return false;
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

            var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
            if (hMon != IntPtr.Zero && GetMonitorInfo(hMon, ref mi))
            {
                var wa = mi.rcWork;
                return (
                    new Rect(
                        wa.Left / scaleX,
                        wa.Top / scaleY,
                        Math.Max(1, wa.Right - wa.Left) / scaleX,
                        Math.Max(1, wa.Bottom - wa.Top) / scaleY),
                    scaleX,
                    scaleY);
            }

            return (SystemParameters.WorkArea, scaleX, scaleY);
        }
        catch
        {
            return (SystemParameters.WorkArea, scaleX, scaleY);
        }
    }

    private static readonly HashSet<string> IgnoredSnapClasses = new(StringComparer.OrdinalIgnoreCase)
    {
        "Progman",
        "WorkerW",
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "EdgeUiInputTopWndClass",
        "EdgeUiInputWndClass",
        "Windows.UI.Core.CoreWindow"
    };

    /// <summary>
    /// Enumerates visible top-level windows in front-to-back Z-order on the specified monitor
    /// using DWMWA_EXTENDED_FRAME_BOUNDS so snapping hugs the true visual window edges.
    /// Coordinates are returned in physical pixels relative to (monitorX, monitorY).
    /// </summary>
    /// <summary>
    /// Zero-disk Win32 GDI BitBlt capture of the requested monitor, falling back to the cursor monitor, into
    /// a frozen WPF Bgr32 BitmapSource + raw top-down BGRA pixel buffer (~10-20ms on 4K displays).
    /// Eliminates PNG encode -> disk write -> disk read -> PNG decode -> FormatConvertedBitmap overhead.
    /// </summary>
    public static FrozenMonitorCapture CaptureMonitorToMemory(int cursorX, int cursorY, IntPtr preferredMonitor = default)
    {
        var hMon = preferredMonitor;
        var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
        if (hMon == IntPtr.Zero || !GetMonitorInfo(hMon, ref mi))
        {
            hMon = MonitorFromPoint(new POINT { X = cursorX, Y = cursorY }, MONITOR_DEFAULTTONEAREST);
            if (hMon == IntPtr.Zero || !GetMonitorInfo(hMon, ref mi))
            {
                throw new InvalidOperationException("Failed to resolve target monitor bounds.");
            }
        }

        int left = mi.rcMonitor.Left;
        int top = mi.rcMonitor.Top;
        int width = Math.Max(1, mi.rcMonitor.Right - mi.rcMonitor.Left);
        int height = Math.Max(1, mi.rcMonitor.Bottom - mi.rcMonitor.Top);
        int stride = width * 4;

        IntPtr screenDc = IntPtr.Zero;
        IntPtr memDc = IntPtr.Zero;
        IntPtr hBitmap = IntPtr.Zero;
        IntPtr oldObj = IntPtr.Zero;

        try
        {
            screenDc = GetDC(IntPtr.Zero);
            if (screenDc == IntPtr.Zero) throw new InvalidOperationException("GetDC(NULL) failed.");

            memDc = CreateCompatibleDC(screenDc);
            if (memDc == IntPtr.Zero) throw new InvalidOperationException("CreateCompatibleDC failed.");

            var bmi = new BITMAPINFO
            {
                bmiHeader = new BITMAPINFOHEADER
                {
                    biSize = (uint)Marshal.SizeOf<BITMAPINFOHEADER>(),
                    biWidth = width,
                    biHeight = -height, // Top-down DIB matching WPF BitmapSource layout
                    biPlanes = 1,
                    biBitCount = 32,
                    biCompression = 0, // BI_RGB
                    biSizeImage = (uint)(stride * height)
                }
            };

            hBitmap = CreateDIBSection(memDc, ref bmi, DIB_RGB_COLORS, out IntPtr bitsPtr, IntPtr.Zero, 0);
            if (hBitmap == IntPtr.Zero || bitsPtr == IntPtr.Zero)
            {
                throw new InvalidOperationException("CreateDIBSection failed.");
            }

            oldObj = SelectObject(memDc, hBitmap);
            if (!BitBlt(memDc, 0, 0, width, height, screenDc, left, top, SRCCOPY | CAPTUREBLT))
            {
                throw new InvalidOperationException("BitBlt screen capture failed.");
            }

            // Write directly from native GDI DIB pointer into a single WriteableBitmap (0 bytes on .NET LOH!)
            var wb = new System.Windows.Media.Imaging.WriteableBitmap(
                width,
                height,
                96,
                96,
                PixelFormats.Bgr32,
                null);
            wb.WritePixels(new Int32Rect(0, 0, width, height), bitsPtr, stride * height, stride);
            wb.Freeze();

            return new FrozenMonitorCapture(hMon, left, top, width, height, wb);
        }
        finally
        {
            if (oldObj != IntPtr.Zero && memDc != IntPtr.Zero) _ = SelectObject(memDc, oldObj);
            if (hBitmap != IntPtr.Zero) _ = DeleteObject(hBitmap);
            if (memDc != IntPtr.Zero) _ = DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) _ = ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    public static List<WindowSnapCandidate> DiscoverVisibleWindows(
        int monitorX,
        int monitorY,
        uint monitorWidth,
        uint monitorHeight)
    {
        var result = new List<WindowSnapCandidate>(32);
        var monitorRect = new Rect(monitorX, monitorY, monitorWidth, monitorHeight);
        uint selfPid = (uint)Environment.ProcessId;
        var titleSb = new StringBuilder(128);
        var classSb = new StringBuilder(128);

        EnumWindows((hwnd, lParam) =>
        {
            if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return true;

            _ = GetWindowThreadProcessId(hwnd, out uint pid);
            if (pid == selfPid) return true;

            // Skip DWM-cloaked UWP / other-virtual-desktop windows
            if (DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, out int cloaked, sizeof(int)) == 0 && cloaked != 0)
            {
                return true;
            }

            int exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
            if ((exStyle & WS_EX_TOOLWINDOW) != 0) return true;
            if ((exStyle & WS_EX_LAYERED) != 0 && (exStyle & WS_EX_TRANSPARENT) != 0)
            {
                return true;
            }
            if ((exStyle & WS_EX_LAYERED) != 0
                && GetLayeredWindowAttributes(hwnd, out uint _, out byte alpha, out uint flags)
                && (flags & 0x2) != 0
                && alpha < 10)
            {
                return true;
            }

            classSb.Clear();
            _ = GetClassName(hwnd, classSb, classSb.Capacity);
            string cls = classSb.ToString();
            if (IgnoredSnapClasses.Contains(cls)) return true;

            RECT rc;
            if (DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, out rc, Marshal.SizeOf<RECT>()) != 0)
            {
                if (!GetWindowRect(hwnd, out rc)) return true;
            }

            int w = rc.Right - rc.Left;
            int h = rc.Bottom - rc.Top;
            if (w < 24 || h < 24) return true;

            var winRect = new Rect(rc.Left, rc.Top, w, h);
            winRect.Intersect(monitorRect);
            if (winRect.IsEmpty || winRect.Width < 24 || winRect.Height < 24) return true;

            titleSb.Clear();
            _ = GetWindowText(hwnd, titleSb, titleSb.Capacity);
            string title = titleSb.ToString().Trim();

            var localRect = new Rect(
                winRect.X - monitorX,
                winRect.Y - monitorY,
                winRect.Width,
                winRect.Height);

            result.Add(new WindowSnapCandidate(localRect, title));
            return true;
        }, IntPtr.Zero);

        return result;
    }

    [DllImport("user32.dll")]
    private static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    private static extern void mouse_event(uint dwFlags, int dx, int dy, int dwData, UIntPtr dwExtraInfo);

    private const uint MOUSEEVENTF_WHEEL = 0x0800;

    public static void SetPhysicalCursorPos(int x, int y)
    {
        _ = SetCursorPos(x, y);
    }

    public static void SendVerticalMouseWheel(int wheelDelta)
    {
        mouse_event(MOUSEEVENTF_WHEEL, 0, 0, wheelDelta, UIntPtr.Zero);
    }

    /// <summary>
    /// Reusable GDI region capturer for scrolling screenshots:
    /// captures top-down 32-bit BGRA directly into a single native DIBSection using SRCCOPY
    /// (excluding our transparent layered HUD window and the OS mouse cursor).
    /// </summary>
    public sealed class RegionBgraCapturer : IDisposable
    {
        private IntPtr _screenDc;
        private IntPtr _memDc;
        private IntPtr _dib;
        private IntPtr _oldObj;
        private IntPtr _bitsPtr;
        private readonly int _x;
        private readonly int _y;
        private readonly int _width;
        private readonly int _height;
        private readonly int _stride;

        public uint Width => (uint)_width;
        public uint Height => (uint)_height;
        public uint Stride => (uint)_stride;
        public IntPtr BitsPtr => _bitsPtr;

        public RegionBgraCapturer(int x, int y, int width, int height)
        {
            _x = x;
            _y = y;
            _width = Math.Max(48, width);
            _height = Math.Max(48, height);
            _stride = _width * 4;

            _screenDc = GetDC(IntPtr.Zero);
            if (_screenDc == IntPtr.Zero) throw new InvalidOperationException("GetDC failed.");
            _memDc = CreateCompatibleDC(_screenDc);
            if (_memDc == IntPtr.Zero)
            {
                Dispose();
                throw new InvalidOperationException("CreateCompatibleDC failed.");
            }

            var bmi = new BITMAPINFO
            {
                bmiHeader = new BITMAPINFOHEADER
                {
                    biSize = (uint)Marshal.SizeOf<BITMAPINFOHEADER>(),
                    biWidth = _width,
                    biHeight = -_height,
                    biPlanes = 1,
                    biBitCount = 32,
                    biCompression = 0,
                    biSizeImage = (uint)(_stride * _height)
                }
            };
            _dib = CreateDIBSection(_memDc, ref bmi, DIB_RGB_COLORS, out _bitsPtr, IntPtr.Zero, 0);
            if (_dib == IntPtr.Zero || _bitsPtr == IntPtr.Zero)
            {
                Dispose();
                throw new InvalidOperationException("CreateDIBSection failed.");
            }
            _oldObj = SelectObject(_memDc, _dib);
        }

        public bool CaptureFrame()
        {
            if (_memDc == IntPtr.Zero || _screenDc == IntPtr.Zero) return false;
            return BitBlt(_memDc, 0, 0, _width, _height, _screenDc, _x, _y, SRCCOPY) && GdiFlush();
        }

        public void Dispose()
        {
            if (_oldObj != IntPtr.Zero && _memDc != IntPtr.Zero) { _ = SelectObject(_memDc, _oldObj); _oldObj = IntPtr.Zero; }
            if (_dib != IntPtr.Zero) { _ = DeleteObject(_dib); _dib = IntPtr.Zero; }
            if (_memDc != IntPtr.Zero) { _ = DeleteDC(_memDc); _memDc = IntPtr.Zero; }
            if (_screenDc != IntPtr.Zero) { _ = ReleaseDC(IntPtr.Zero, _screenDc); _screenDc = IntPtr.Zero; }
            _bitsPtr = IntPtr.Zero;
        }
    }

    /// <summary>
    /// Atomically copies `sourcePath` over `destinationPath` via a sibling temp file in the destination
    /// directory. Rejects identical source/destination paths and preserves existing destination files on error.
    /// </summary>
    public static void AtomicCopyFileOverwrite(string sourcePath, string destinationPath)
    {
        if (string.IsNullOrWhiteSpace(sourcePath) || string.IsNullOrWhiteSpace(destinationPath))
        {
            throw new ArgumentException(Generated.L10n.ScrollFileUnavailable);
        }
        string fullSrc = Path.GetFullPath(sourcePath);
        string fullDst = Path.GetFullPath(destinationPath);
        if (string.Equals(fullSrc, fullDst, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException(Generated.L10n.ScrollSameDestination);
        }
        if (!File.Exists(fullSrc))
        {
            throw new FileNotFoundException(Generated.L10n.ScrollFileUnavailable, fullSrc);
        }

        string dir = Path.GetDirectoryName(fullDst)
            ?? throw new InvalidOperationException(Generated.L10n.ScrollFailed);
        Directory.CreateDirectory(dir);
        string tempSibling = Path.Combine(dir, $".pinclip_save_{Guid.NewGuid():N}.tmp");
        try
        {
            using (var srcStream = new FileStream(fullSrc, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (var dstStream = new FileStream(tempSibling, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                srcStream.CopyTo(dstStream);
                dstStream.Flush(flushToDisk: true);
            }
            File.Move(tempSibling, fullDst, overwrite: true);
        }
        catch
        {
            TryDeleteFile(tempSibling);
            throw;
        }
    }

    /// <summary>
    /// Compacts Gen2/LOH managed heaps and asks Windows Memory Manager to trim unused
    /// working-set pages after closing heavy image windows (screenshot, editor, pin, translate).
    /// </summary>
    public static void TrimProcessMemory(bool compactLoh = true)
    {
        try
        {
            if (compactLoh)
            {
                System.Runtime.GCSettings.LargeObjectHeapCompactionMode =
                    System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;
            }
            GC.Collect(GC.MaxGeneration, GCCollectionMode.Aggressive, blocking: true, compacting: true);
            GC.WaitForPendingFinalizers();
            GC.Collect(GC.MaxGeneration, GCCollectionMode.Aggressive, blocking: true, compacting: true);
            _ = SetProcessWorkingSetSize(GetCurrentProcess(), new IntPtr(-1), new IntPtr(-1));
        }
        catch
        {
            // Ignore best-effort memory trim errors.
        }
    }
}
