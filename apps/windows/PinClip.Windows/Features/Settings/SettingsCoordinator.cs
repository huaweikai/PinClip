using System.Windows;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Settings;

internal sealed class SettingsCoordinator(PinClipClient core, GlobalHotkeyService hotkeys, Action onClosed)
{
    private SettingsWindow? _window;

    public void Show()
    {
        if (_window is null)
        {
            _window = new SettingsWindow(core, hotkeys);
            _window.Closed += (_, _) =>
            {
                _window = null;
                onClosed();
            };
        }

        _window.Show();
        if (_window.WindowState == WindowState.Minimized)
        {
            _window.WindowState = WindowState.Normal;
        }
        _window.Activate();
    }

    public void RefreshLocalizedText() => _window?.RefreshLocalizedText();

    public bool ConfirmClose() => _window?.ConfirmClose() ?? true;
    public void Close() => _window?.CloseAfterConfirmation();
}
