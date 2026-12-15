using System.Windows;
using System.Windows.Media;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Platform;

public static class ThemeService
{
    public static bool IsDark { get; private set; }

    public static void Apply(string setting)
    {
        IsDark = setting switch
        {
            "dark" => true,
            "light" => false,
            _ => Win32Interop.IsSystemDarkTheme()
        };

        var app = System.Windows.Application.Current;
        if (app is null) return;

        app.ThemeMode = setting switch
        {
            "dark" => ThemeMode.Dark,
            "light" => ThemeMode.Light,
            _ => ThemeMode.System
        };

        var res = app.Resources;
        if (IsDark)
        {
            SetBrush(res, "PinSurfaceBrush", MediaColor.FromArgb(0xEC, 0x1A, 0x1B, 0x1F));
            SetBrush(res, "PinSurfaceSolidBrush", MediaColor.FromRgb(0x1D, 0x1E, 0x22));
            SetBrush(res, "PinCardBrush", MediaColor.FromArgb(0xB8, 0x26, 0x28, 0x2E));
            SetBrush(res, "PinCardHoverBrush", MediaColor.FromArgb(0xE0, 0x31, 0x34, 0x3C));
            SetBrush(res, "PinCardSelectedBrush", MediaColor.FromArgb(0x45, 0x3B, 0x82, 0xF6));
            SetBrush(res, "PinInputBrush", MediaColor.FromArgb(0xCC, 0x24, 0x26, 0x2C));
            SetBrush(res, "PinBorderBrush", MediaColor.FromArgb(0x28, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinTextPrimaryBrush", MediaColor.FromRgb(0xF3, 0xF4, 0xF6));
            SetBrush(res, "PinTextSecondaryBrush", MediaColor.FromRgb(0x9C, 0xA3, 0xAF));
            SetBrush(res, "PinAccentBrush", MediaColor.FromRgb(0x60, 0xA5, 0xFA));
            SetBrush(res, "PinAccentFillBrush", MediaColor.FromRgb(0x25, 0x63, 0xEB));
            SetBrush(res, "PinDangerBrush", MediaColor.FromRgb(0xF8, 0x71, 0x71));
            SetBrush(res, "PinSuccessBrush", MediaColor.FromRgb(0x34, 0xD3, 0x99));
        }
        else
        {
            SetBrush(res, "PinSurfaceBrush", MediaColor.FromArgb(0xF2, 0xF8, 0xFA, 0xFC));
            SetBrush(res, "PinSurfaceSolidBrush", MediaColor.FromRgb(0xF5, 0xF7, 0xFA));
            SetBrush(res, "PinCardBrush", MediaColor.FromArgb(0xE8, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinCardHoverBrush", MediaColor.FromRgb(0xF1, 0xF5, 0xF9));
            SetBrush(res, "PinCardSelectedBrush", MediaColor.FromArgb(0x26, 0x25, 0x63, 0xEB));
            SetBrush(res, "PinInputBrush", MediaColor.FromRgb(0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinBorderBrush", MediaColor.FromArgb(0x1E, 0x0F, 0x17, 0x2A));
            SetBrush(res, "PinTextPrimaryBrush", MediaColor.FromRgb(0x11, 0x18, 0x27));
            SetBrush(res, "PinTextSecondaryBrush", MediaColor.FromRgb(0x64, 0x74, 0x8B));
            SetBrush(res, "PinAccentBrush", MediaColor.FromRgb(0x25, 0x63, 0xEB));
            SetBrush(res, "PinAccentFillBrush", MediaColor.FromRgb(0x25, 0x63, 0xEB));
            SetBrush(res, "PinDangerBrush", MediaColor.FromRgb(0xDC, 0x26, 0x26));
            SetBrush(res, "PinSuccessBrush", MediaColor.FromRgb(0x05, 0x96, 0x69));
        }

        foreach (Window win in app.Windows)
        {
            if (win.IsLoaded)
            {
                Win32Interop.ApplyWin11Chrome(win, IsDark);
            }
        }
    }

    private static void SetBrush(ResourceDictionary res, string key, MediaColor color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        res[key] = brush;
    }
}
