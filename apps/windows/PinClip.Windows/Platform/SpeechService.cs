using System.Reflection;
using System.Runtime.InteropServices;

namespace PinClip.Windows.Platform;

/// <summary>
/// Zero-dependency Windows native TTS backed by built-in SAPI5 COM (<c>SAPI.SpVoice</c>).
/// Runs asynchronously without adding external NuGet dependencies or blocking the WPF UI thread.
/// </summary>
public sealed class SpeechService : IDisposable
{
    public enum Target
    {
        Source,
        Result,
    }

    private const int SvsFlagsAsync = 1;
    private const int SvsfPurgeBeforeSpeak = 2;
    private const int SrseIsSpeaking = 2;

    private object? _voice;
    private Target? _activeTarget;
    private bool _disposed;

    public Target? ActiveTarget => IsSpeaking ? _activeTarget : null;

    public bool IsSpeaking
    {
        get
        {
            if (_disposed || _voice is null) return false;
            try
            {
                var status = _voice.GetType().InvokeMember(
                    "Status", BindingFlags.GetProperty, null, _voice, null);
                if (status is null) return false;
                var stateObj = status.GetType().InvokeMember(
                    "RunningState", BindingFlags.GetProperty, null, status, null);
                return stateObj is int state && state == SrseIsSpeaking;
            }
            catch
            {
                return false;
            }
        }
    }

    public bool ToggleSpeak(string text, string? languageCode, Target target)
    {
        if (_disposed) return false;
        var trimmed = (text ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed)) return false;

        if (_activeTarget == target && IsSpeaking)
        {
            Stop();
            return false;
        }

        EnsureVoice();
        if (_voice is null) return false;

        try
        {
            TrySelectVoiceForLanguage(languageCode, trimmed);
            _voice.GetType().InvokeMember(
                "Speak",
                BindingFlags.InvokeMethod,
                null,
                _voice,
                [trimmed, SvsFlagsAsync | SvsfPurgeBeforeSpeak]);
            _activeTarget = target;
            return true;
        }
        catch
        {
            _activeTarget = null;
            return false;
        }
    }

    public void Stop()
    {
        _activeTarget = null;
        if (_disposed || _voice is null) return;
        try
        {
            _voice.GetType().InvokeMember(
                "Speak",
                BindingFlags.InvokeMethod,
                null,
                _voice,
                [string.Empty, SvsFlagsAsync | SvsfPurgeBeforeSpeak]);
        }
        catch
        {
            // Ignore transient COM error during teardown.
        }
    }

    private void EnsureVoice()
    {
        if (_voice is not null || _disposed) return;
        try
        {
            var comType = Type.GetTypeFromProgID("SAPI.SpVoice");
            if (comType is not null)
            {
                _voice = Activator.CreateInstance(comType);
            }
        }
        catch
        {
            _voice = null;
        }
    }

    private void TrySelectVoiceForLanguage(string? languageCode, string sampleText)
    {
        if (_voice is null) return;
        string lcid = ResolveLcidHex(languageCode, sampleText);
        if (string.IsNullOrEmpty(lcid)) return;
        object? tokens = null;
        object? first = null;
        try
        {
            tokens = _voice.GetType().InvokeMember(
                "GetVoices",
                BindingFlags.InvokeMethod,
                null,
                _voice,
                [$"Language={lcid}", string.Empty]);
            if (tokens is null) return;
            var countObj = tokens.GetType().InvokeMember(
                "Count", BindingFlags.GetProperty, null, tokens, null);
            if (countObj is int count && count > 0)
            {
                first = tokens.GetType().InvokeMember(
                    "Item", BindingFlags.InvokeMethod, null, tokens, [0]);
                if (first is not null)
                {
                    _voice.GetType().InvokeMember(
                        "Voice", BindingFlags.SetProperty, null, _voice, [first]);
                }
            }
        }
        catch
        {
            // Fall back to default system voice if no matching language pack is installed.
        }
        finally
        {
            if (first is not null && Marshal.IsComObject(first))
            {
                try { Marshal.ReleaseComObject(first); } catch { }
            }
            if (tokens is not null && Marshal.IsComObject(tokens))
            {
                try { Marshal.ReleaseComObject(tokens); } catch { }
            }
        }
    }

    private static string ResolveLcidHex(string? languageCode, string sampleText)
    {
        string raw = (languageCode ?? string.Empty).Trim().ToLowerInvariant();
        if (raw is "" or "auto")
        {
            raw = GuessLanguageFromScript(sampleText);
        }
        return raw switch
        {
            "zh" or "zh-cn" or "zh-hans" => "804",
            "zh-tw" or "zh-hk" or "zh-hant" => "404",
            _ when raw.StartsWith("en", StringComparison.Ordinal) => "409",
            _ when raw.StartsWith("ja", StringComparison.Ordinal) => "411",
            _ when raw.StartsWith("ko", StringComparison.Ordinal) => "412",
            _ when raw.StartsWith("fr", StringComparison.Ordinal) => "40C",
            _ when raw.StartsWith("de", StringComparison.Ordinal) => "407",
            _ when raw.StartsWith("es", StringComparison.Ordinal) => "40A",
            _ when raw.StartsWith("ru", StringComparison.Ordinal) => "419",
            _ => string.Empty,
        };
    }

    private static string GuessLanguageFromScript(string text)
    {
        int han = 0, kana = 0, hangul = 0, cyrillic = 0;
        foreach (char ch in text)
        {
            if ((ch >= '\u3040' && ch <= '\u309F') || (ch >= '\u30A0' && ch <= '\u30FF')) kana++;
            else if (ch >= '\uAC00' && ch <= '\uD7AF') hangul++;
            else if (ch >= '\u4E00' && ch <= '\u9FFF') han++;
            else if (ch >= '\u0400' && ch <= '\u04FF') cyrillic++;
        }
        if (kana > 0) return "ja";
        if (hangul > 0) return "ko";
        if (cyrillic > 2) return "ru";
        if (han > 0) return "zh-CN";
        return "en";
    }

    public void Dispose()
    {
        if (_disposed) return;
        Stop();
        _disposed = true;
        if (_voice is not null)
        {
            try
            {
                if (Marshal.IsComObject(_voice)) Marshal.ReleaseComObject(_voice);
            }
            catch { /* ignore */ }
            _voice = null;
        }
    }
}
