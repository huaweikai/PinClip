using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;

namespace PinClip.Windows.Core;

/// <summary>
/// Resolves and caches the display name + small shell icon for the app that copied
/// a clipboard item. Resolution is lazy (only visible rows touch it) and best-effort.
/// </summary>
public static class SourceAppCache
{
    public sealed record Info(string Name, BitmapSource? Icon);

    private static readonly ConcurrentDictionary<string, Info?> Cache = new(StringComparer.OrdinalIgnoreCase);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SHFILEINFOW
    {
        public IntPtr hIcon;
        public int iIcon;
        public uint dwAttributes;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szDisplayName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)]
        public string szTypeName;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SHGetFileInfoW(string pszPath, uint dwFileAttributes, ref SHFILEINFOW psfi, uint cbFileInfo, uint uFlags);

    [DllImport("user32.dll")]
    private static extern bool DestroyIcon(IntPtr hIcon);

    private const uint SHGFI_ICON = 0x100;
    private const uint SHGFI_SMALLICON = 0x1;

    public static Info? Resolve(ClipItem item)
    {
        string? key = item.SourceApp;
        string fallbackName = item.SourceAppName ?? string.Empty;
        if (string.IsNullOrWhiteSpace(key))
        {
            return string.IsNullOrWhiteSpace(fallbackName) ? null : new Info(fallbackName, null);
        }
        return Cache.GetOrAdd(key, path => Load(path, fallbackName));
    }

    private static Info? Load(string path, string fallbackName)
    {
        string name = fallbackName;
        BitmapSource? icon = null;
        try
        {
            if (File.Exists(path))
            {
                string? desc = FileVersionInfo.GetVersionInfo(path).FileDescription;
                if (!string.IsNullOrWhiteSpace(desc)) name = desc.Trim();

                var info = new SHFILEINFOW { szDisplayName = string.Empty, szTypeName = string.Empty };
                IntPtr res = SHGetFileInfoW(path, 0, ref info, (uint)Marshal.SizeOf<SHFILEINFOW>(), SHGFI_ICON | SHGFI_SMALLICON);
                if (res != IntPtr.Zero && info.hIcon != IntPtr.Zero)
                {
                    try
                    {
                        var bmp = Imaging.CreateBitmapSourceFromHIcon(
                            info.hIcon, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
                        bmp.Freeze();
                        icon = bmp;
                    }
                    finally
                    {
                        DestroyIcon(info.hIcon);
                    }
                }
            }
            else if (string.IsNullOrWhiteSpace(name))
            {
                name = Path.GetFileNameWithoutExtension(path);
            }
        }
        catch
        {
            // Metadata is purely cosmetic; never let it break list rendering.
        }

        if (string.IsNullOrWhiteSpace(name) && icon is null) return null;
        return new Info(name, icon);
    }
}
