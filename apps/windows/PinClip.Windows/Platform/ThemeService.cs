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
            // Translucent layered dark surfaces designed to harmonize with Win11 Mica / Acrylic
            SetBrush(res, "PinWindowBackdropTint", MediaColor.FromArgb(0x28, 0x10, 0x12, 0x16));
            SetBrush(res, "PinSidebarBrush", MediaColor.FromArgb(0x45, 0x14, 0x16, 0x1B));
            SetBrush(res, "PinSurfaceBrush", MediaColor.FromArgb(0x88, 0x1B, 0x1D, 0x22));
            SetBrush(res, "PinSurfaceSolidBrush", MediaColor.FromRgb(0x18, 0x19, 0x1D));
            SetBrush(res, "PinCardBrush", MediaColor.FromArgb(0x8A, 0x24, 0x27, 0x2E));
            SetBrush(res, "PinCardHoverBrush", MediaColor.FromArgb(0xB8, 0x2F, 0x33, 0x3D));
            SetBrush(res, "PinCardSelectedBrush", MediaColor.FromArgb(0x36, 0x60, 0xA5, 0xFA));
            SetBrush(res, "PinPillTrackBrush", MediaColor.FromArgb(0x66, 0x12, 0x14, 0x18));
            SetBrush(res, "PinPillActiveBrush", MediaColor.FromArgb(0xDF, 0x32, 0x36, 0x40));
            SetBrush(res, "PinInputBrush", MediaColor.FromArgb(0x9A, 0x1F, 0x22, 0x28));
            SetBrush(res, "PinInputHoverBrush", MediaColor.FromArgb(0xBA, 0x26, 0x2A, 0x32));
            SetBrush(res, "PinBorderBrush", MediaColor.FromArgb(0x1E, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinBorderStrongBrush", MediaColor.FromArgb(0x34, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinDividerBrush", MediaColor.FromArgb(0x18, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinTextPrimaryBrush", MediaColor.FromRgb(0xF4, 0xF5, 0xF7));
            SetBrush(res, "PinTextSecondaryBrush", MediaColor.FromRgb(0xA1, 0xA8, 0xB8));
            SetBrush(res, "PinTextTertiaryBrush", MediaColor.FromRgb(0x73, 0x7B, 0x8C));
            SetBrush(res, "PinAccentBrush", MediaColor.FromRgb(0x60, 0xA5, 0xFA));
            SetBrush(res, "PinAccentFillBrush", MediaColor.FromRgb(0x3B, 0x82, 0xF6));
            SetBrush(res, "PinAccentHoverBrush", MediaColor.FromRgb(0x25, 0x63, 0xEB));
            SetBrush(res, "PinAccentSoftBrush", MediaColor.FromArgb(0x2A, 0x60, 0xA5, 0xFA));
            SetBrush(res, "PinToggleOffBrush", MediaColor.FromArgb(0x40, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinDangerBrush", MediaColor.FromRgb(0xF8, 0x71, 0x71));
            SetBrush(res, "PinDangerSoftBrush", MediaColor.FromArgb(0x24, 0xEF, 0x44, 0x44));
            SetBrush(res, "PinSuccessBrush", MediaColor.FromRgb(0x34, 0xD3, 0x99));
            SetBrush(res, "PinSuccessSoftBrush", MediaColor.FromArgb(0x24, 0x10, 0xB9, 0x81));
            SetBrush(res, "PinKeycapBrush", MediaColor.FromArgb(0x78, 0x2B, 0x2F, 0x39));
            SetBrush(res, "PinScrollThumbBrush", MediaColor.FromArgb(0x48, 0xFF, 0xFF, 0xFF));
        }
        else
        {
            // Clean frosted-light layered surfaces for Win11 Mica / Acrylic
            SetBrush(res, "PinWindowBackdropTint", MediaColor.FromArgb(0x36, 0xF8, 0xFA, 0xFC));
            SetBrush(res, "PinSidebarBrush", MediaColor.FromArgb(0x48, 0xF1, 0xF5, 0xF9));
            SetBrush(res, "PinSurfaceBrush", MediaColor.FromArgb(0xA8, 0xFA, 0xFB, 0xFD));
            SetBrush(res, "PinSurfaceSolidBrush", MediaColor.FromRgb(0xF3, 0xF5, 0xF9));
            SetBrush(res, "PinCardBrush", MediaColor.FromArgb(0xCC, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinCardHoverBrush", MediaColor.FromArgb(0xF2, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinCardSelectedBrush", MediaColor.FromArgb(0x1E, 0x25, 0x63, 0xEB));
            SetBrush(res, "PinPillTrackBrush", MediaColor.FromArgb(0x14, 0x0F, 0x17, 0x2A));
            SetBrush(res, "PinPillActiveBrush", MediaColor.FromRgb(0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinInputBrush", MediaColor.FromArgb(0xDF, 0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinInputHoverBrush", MediaColor.FromRgb(0xFF, 0xFF, 0xFF));
            SetBrush(res, "PinBorderBrush", MediaColor.FromArgb(0x16, 0x0F, 0x17, 0x2A));
            SetBrush(res, "PinBorderStrongBrush", MediaColor.FromArgb(0x28, 0x0F, 0x17, 0x2A));
            SetBrush(res, "PinDividerBrush", MediaColor.FromArgb(0x12, 0x0F, 0x17, 0x2A));
            SetBrush(res, "PinTextPrimaryBrush", MediaColor.FromRgb(0x0F, 0x17, 0x2A));
            SetBrush(res, "PinTextSecondaryBrush", MediaColor.FromRgb(0x47, 0x55, 0x69));
            SetBrush(res, "PinTextTertiaryBrush", MediaColor.FromRgb(0x94, 0xA3, 0xB8));
            SetBrush(res, "PinAccentBrush", MediaColor.FromRgb(0x25, 0x63, 0xEB));
            SetBrush(res, "PinAccentFillBrush", MediaColor.FromRgb(0x25, 0x63, 0xEB));
            SetBrush(res, "PinAccentHoverBrush", MediaColor.FromRgb(0x1D, 0x4E, 0xD8));
            SetBrush(res, "PinAccentSoftBrush", MediaColor.FromArgb(0x1C, 0x25, 0x63, 0xEB));
            SetBrush(res, "PinToggleOffBrush", MediaColor.FromArgb(0x30, 0x0F, 0x17, 0x2A));
            SetBrush(res, "PinDangerBrush", MediaColor.FromRgb(0xDC, 0x26, 0x26));
            SetBrush(res, "PinDangerSoftBrush", MediaColor.FromArgb(0x18, 0xDC, 0x26, 0x26));
            SetBrush(res, "PinSuccessBrush", MediaColor.FromRgb(0x05, 0x96, 0x69));
            SetBrush(res, "PinSuccessSoftBrush", MediaColor.FromArgb(0x1A, 0x05, 0x96, 0x69));
            SetBrush(res, "PinKeycapBrush", MediaColor.FromArgb(0xE8, 0xF1, 0xF5, 0xF9));
            SetBrush(res, "PinScrollThumbBrush", MediaColor.FromArgb(0x3C, 0x0F, 0x17, 0x2A));
        }

        foreach (Window win in app.Windows)
        {
            if (win.IsLoaded)
            {
                int backdrop = win.Tag is int b ? b : Win32Interop.DWMSBT_MAINWINDOW;
                Win32Interop.ApplyWin11Chrome(win, IsDark, backdrop);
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
