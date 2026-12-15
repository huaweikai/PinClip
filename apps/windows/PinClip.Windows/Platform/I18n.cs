namespace PinClip.Windows.Platform;

public static class I18n
{
    public static string CurrentLocale { get; private set; } = "zh-CN";

    public static bool IsZh => CurrentLocale.StartsWith("zh", StringComparison.OrdinalIgnoreCase);

    public static void SetLocale(string resolvedLocale)
    {
        CurrentLocale = string.IsNullOrWhiteSpace(resolvedLocale) ? "zh-CN" : resolvedLocale;
    }

    public static string T(string zh, string en) => IsZh ? zh : en;
}
