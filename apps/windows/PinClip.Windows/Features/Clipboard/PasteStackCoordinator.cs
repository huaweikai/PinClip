using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Clipboard;

internal sealed class PasteStackCoordinator(PinClipClient core, GlobalHotkeyService hotkeys, Action onChanged)
{
    private PasteStackWindow? _window;
    private bool _hasHotkey;

    public bool IsActive { get; private set; }
    public int Count { get; private set; }

    public void Toggle()
    {
        try
        {
            var snap = core.PasteStackState();
            if (snap.Active) core.PasteStackStop();
            else core.PasteStackStart();
        }
        catch { /* ignore */ }
    }

    public void Refresh()
    {
        PasteStackSnapshot snap;
        try
        {
            snap = core.PasteStackState();
        }
        catch
        {
            Close();
            onChanged();
            return;
        }

        IsActive = snap.Active;
        Count = snap.Count;
        if (!snap.Active)
        {
            CloseWindow();
            onChanged();
            return;
        }

        if (!_hasHotkey)
        {
            _hasHotkey = hotkeys.RegisterPasteStackNext();
        }

        if (_window is not null)
        {
            _window.UpdateState(snap, _hasHotkey);
        }
        else
        {
            _window = new PasteStackWindow(
                snap,
                _hasHotkey,
                onPasteNext: PasteNext,
                onSkip: () => { try { core.PasteStackSkip(); } catch { } },
                onToggleRecording: () =>
                {
                    try
                    {
                        var cur = core.PasteStackState();
                        core.PasteStackSetRecording(!cur.Recording);
                    }
                    catch { }
                },
                onToggleOrder: () =>
                {
                    try
                    {
                        var cur = core.PasteStackState();
                        string nextOrder = string.Equals(cur.Order, "fifo", StringComparison.OrdinalIgnoreCase) ? "lifo" : "fifo";
                        core.PasteStackSetOrder(nextOrder);
                    }
                    catch { }
                },
                onClear: () => { try { core.PasteStackClear(); } catch { } },
                onClose: () => { try { core.PasteStackStop(); } catch { } });
            _window.Show();
        }
        onChanged();
    }

    public void Close()
    {
        IsActive = false;
        Count = 0;
        CloseWindow();
    }

    public void RefreshLocalizedText() => _window?.RefreshLocalizedText();

    private void CloseWindow()
    {
        if (_window is not null)
        {
            try { _window.Close(); } catch { }
            _window = null;
        }
        if (_hasHotkey)
        {
            hotkeys.UnregisterPasteStackNext();
            _hasHotkey = false;
        }
    }

    public void PasteNext()
    {
        _ = Task.Run(() =>
        {
            try { _ = core.PasteStackPasteNext(autoPaste: true); }
            catch { /* ignore */ }
        });
    }
}
