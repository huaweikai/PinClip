using System.Windows;
using System.Windows.Media;
using PinClip.Windows.Generated;
using MediaColor = System.Windows.Media.Color;

namespace PinClip.Windows.Platform;

public static class ThemeService
{
    public static bool IsDark { get; private set; }

    /// <summary>Raised after light/dark theme resources have been swapped.</summary>
    public static event Action? ThemeChanged;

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
        var palette = IsDark ? DesignTokens.DarkBrushes : DesignTokens.LightBrushes;
        foreach (var (key, color) in palette)
        {
            SetBrush(res, key, color);
        }

        foreach (Window win in app.Windows)
        {
            if (win.IsLoaded && win.Tag is int backdrop)
            {
                Win32Interop.ApplyWin11Chrome(win, IsDark, backdrop);
            }
        }

        ThemeChanged?.Invoke();
    }

    private static void SetBrush(ResourceDictionary res, string key, MediaColor color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        res[key] = brush;
    }
}
