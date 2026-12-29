using PinClip.Windows.Core;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Clipboard;

internal sealed class ClipboardCoordinator(
    PinClipClient core,
    Action<string> translateText,
    Action<string, uint, uint, bool> translateImage,
    Action<string, uint, uint> editImage,
    Action<string, double, double, bool> pinImage,
    Action<string, bool> pinText)
{
    private ClipboardWindow? _window;

    public void Toggle()
    {
        if (_window is { IsVisible: true })
        {
            _window.HideAndRestoreFocus();
            return;
        }

        core.CaptureFrontmostApp();

        if (_window is null)
        {
            _window = new ClipboardWindow(core);
            _window.TranslateTextRequested += translateText;
            _window.TranslateImageRequested += translateImage;
            _window.AnnotateImageRequested += editImage;
            _window.PinImageRequested += pinImage;
            _window.PinTextRequested += pinText;
            _window.Closed += (_, _) => _window = null;
        }

        _window.ShowAndFocus();
    }

    public void HideForCapture() => _window?.HideForCapture();

    public void RefreshLocalizedText() => _window?.RefreshLocalizedText();

    public void Close() => _window?.Close();
}
