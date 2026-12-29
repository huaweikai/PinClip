using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Translate;

internal sealed class TranslateCoordinator(
    PinClipClient core,
    Dispatcher dispatcher,
    Action<string, bool> pinText,
    Action onClosed)
{
    private TranslateWindow? _window;
    private long _selectionRequest;

    public void ShowEmpty()
    {
        _selectionRequest++;
        core.CaptureFrontmostApp();
        GetWindow().ShowEmpty();
    }

    public void ShowText(string text)
    {
        _selectionRequest++;
        core.CaptureFrontmostApp();
        GetWindow().ShowWithText(text);
    }

    public void ShowImage(string pngPath, uint width, uint height, bool ownsTempFile)
    {
        _selectionRequest++;
        GetWindow().ShowWithImageFile(pngPath, width, height, ownsTempFile);
    }

    public void ShowSelection()
    {
        core.CaptureFrontmostApp();
        _ = ShowSelectionAsync(++_selectionRequest);
    }

    private async Task ShowSelectionAsync(long request)
    {
        string? selected = null;
        try
        {
            selected = await core.CaptureSelectedTextAsync().ConfigureAwait(false);
        }
        catch
        {
            // Fall back to an empty translate window.
        }

        _ = dispatcher.BeginInvoke(() =>
        {
            if (request != _selectionRequest) return;
            var window = GetWindow();
            if (string.IsNullOrWhiteSpace(selected)) window.ShowEmpty();
            else window.ShowWithText(selected);
        });
    }

    private TranslateWindow GetWindow()
    {
        if (_window is null)
        {
            _window = new TranslateWindow(core);
            _window.PinTextRequested += pinText;
            _window.Closed += (_, _) =>
            {
                _selectionRequest++;
                _window = null;
                onClosed();
            };
        }

        return _window;
    }

    public void RefreshLocalizedText() => _window?.RefreshLocalizedText();

    public void Close()
    {
        _selectionRequest++;
        _window?.Close();
    }
}
