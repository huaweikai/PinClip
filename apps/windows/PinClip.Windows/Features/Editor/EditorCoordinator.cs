using System.IO;
using System.Windows;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Editor;

internal sealed class EditorCoordinator(
    PinClipClient core,
    Action<string, double, double, bool> pinImage,
    Action<string, uint, uint, bool> translateImage,
    Action onClosed)
{
    private readonly Dictionary<Guid, EditorWindow> _editorsByPin = [];

    public void ShowIndependent(string pngPath, uint width, uint height)
        => Show(Guid.NewGuid(), pngPath, width, height);

    public void Show(Guid pinId, string pngPath, uint width, uint height)
    {
        if (_editorsByPin.TryGetValue(pinId, out var existing))
        {
            if (existing.WindowState == WindowState.Minimized) existing.WindowState = WindowState.Normal;
            existing.Activate();
            return;
        }

        var copyPath = Path.Combine(Path.GetTempPath(), $"pinclip_pin_edit_{Guid.NewGuid():N}.png");
        EditorWindow? editor = null;
        try
        {
            File.Copy(pngPath, copyPath);
            editor = new EditorWindow(core, copyPath, width, height, ownsTempFile: true);
            editor.Closed += (_, _) =>
            {
                _editorsByPin.Remove(pinId);
                onClosed();
            };
            editor.PinRequested += pinImage;
            editor.TranslateRequested += translateImage;
            _editorsByPin.Add(pinId, editor);
            editor.Show();
            editor.Activate();
        }
        catch
        {
            _editorsByPin.Remove(pinId);
            try { editor?.Close(); } catch { /* ignore */ }
            Win32Interop.TryDeleteFile(copyPath);
            throw;
        }
    }

    public void RefreshLocalizedText()
    {
        foreach (var editor in _editorsByPin.Values) editor.RefreshLocalizedText();
    }

    public void CloseAll()
    {
        foreach (var editor in _editorsByPin.Values.ToArray())
        {
            try { editor.Close(); } catch { /* ignore */ }
        }
        _editorsByPin.Clear();
    }
}
