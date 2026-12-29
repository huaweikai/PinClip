using System.IO;
using System.Windows;
using System.Windows.Media.Imaging;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

namespace PinClip.Windows.Features.Pins;

internal sealed class PinCoordinator(
    PinClipClient core,
    Action<string, uint, uint, bool> translateImage,
    Action<Guid, string, uint, uint> editImage,
    Action onChanged,
    Action onClosed,
    Action<string> showNotice)
{
    private readonly List<PinWindow> _pinWindows = [];
    private readonly List<TextPinWindow> _textPinWindows = [];
    private readonly HashSet<Window> _clickThroughPins = [];
    private bool _pinsHidden;

    public int Count => _pinWindows.Count + _textPinWindows.Count;
    public int ClickThroughCount => _clickThroughPins.Count;
    public bool AreHidden => _pinsHidden;

    public void ToggleAllVisibility()
    {
        int total = _pinWindows.Count + _textPinWindows.Count;
        if (total == 0)
        {
            _pinsHidden = false;
            onChanged();
            return;
        }
        _pinsHidden = !_pinsHidden;
        foreach (var pin in _pinWindows)
        {
            if (_pinsHidden) pin.Hide();
            else pin.Show();
        }
        foreach (var pin in _textPinWindows)
        {
            if (_pinsHidden) pin.Hide();
            else pin.Show();
        }
        onChanged();
    }

    public void PinCurrentClipboard()
    {
        try
        {
            if (System.Windows.Clipboard.ContainsImage())
            {
                var img = System.Windows.Clipboard.GetImage();
                if (img is not null)
                {
                    ShowClipboardBitmap(img);
                    return;
                }
            }

            if (System.Windows.Clipboard.ContainsFileDropList())
            {
                var files = System.Windows.Clipboard.GetFileDropList();
                if (files is not null && files.Count > 0 && files[0] is string path && File.Exists(path))
                {
                    var ext = Path.GetExtension(path).ToLowerInvariant();
                    if (ext is ".png" or ".jpg" or ".jpeg" or ".bmp" or ".gif" or ".webp" or ".tiff" or ".tif")
                    {
                        var bmp = new BitmapImage();
                        bmp.BeginInit();
                        bmp.CacheOption = BitmapCacheOption.OnLoad;
                        bmp.UriSource = new Uri(path);
                        bmp.EndInit();
                        bmp.Freeze();
                        ShowClipboardBitmap(bmp);
                        return;
                    }
                }
            }

            if (System.Windows.Clipboard.ContainsText())
            {
                var text = System.Windows.Clipboard.GetText();
                if (!string.IsNullOrWhiteSpace(text))
                {
                    bool isCode = text.Contains('\n') && (text.Contains('{') || text.Contains("func ") || text.Contains("const ") || text.Contains("def ") || text.Contains("SELECT "));
                    ShowText(text, isCode);
                    return;
                }
            }
        }
        catch
        {
            // Ignore transient clipboard lock.
        }

        showNotice(L10n.PinClipboardEmpty);
    }

    private void ShowClipboardBitmap(BitmapSource bitmap)
    {
        var path = Path.Combine(Path.GetTempPath(), $"pinclip_cb_pin_{Guid.NewGuid():N}.png");
        try
        {
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(bitmap));
            using var file = File.Create(path);
            encoder.Save(file);
        }
        catch
        {
            Win32Interop.TryDeleteFile(path);
            throw;
        }

        ShowImage(path, bitmap.PixelWidth, bitmap.PixelHeight, ownsTempFile: true);
    }

    public void ShowImage(
        string pngPath,
        double displayWidth,
        double displayHeight,
        bool ownsTempFile = true,
        Rect? sourceScreenRect = null,
        bool initialOcr = false)
    {
        try
        {
            AcceptImage(pngPath, displayWidth, displayHeight, ownsTempFile, sourceScreenRect, initialOcr);
        }
        catch
        {
            if (ownsTempFile) Win32Interop.TryDeleteFile(pngPath);
            throw;
        }
    }

    // Capture exporters decide whether to delete or retry a file that cannot be accepted.
    public void AcceptImage(
        string pngPath,
        double displayWidth,
        double displayHeight,
        bool ownsTempFile,
        Rect? sourceScreenRect,
        bool initialOcr)
    {
        // The caller retains the PNG until the window has accepted it.
        var pin = new PinWindow(core, pngPath, displayWidth, displayHeight, ownsTempFile: false, sourceScreenRect, initialOcr);
        var pinId = Guid.NewGuid();
        pin.TranslateRequested += translateImage;
        pin.EditRequested += (p, w, h) => editImage(pinId, p, w, h);
        pin.ClickThroughChanged += (w, enabled) => HandlePinClickThroughChanged(w, enabled);
        pin.Closed += (_, _) =>
        {
            _pinWindows.Remove(pin);
            HandlePinClickThroughChanged(pin, false);
            if (_pinWindows.Count == 0 && _textPinWindows.Count == 0) _pinsHidden = false;
            onChanged();
            onClosed();
        };
        _pinWindows.Add(pin);
        try
        {
            if (!_pinsHidden)
            {
                pin.Show();
                pin.Activate();
            }
            onChanged();
        }
        catch
        {
            _pinWindows.Remove(pin);
            try { pin.Close(); } catch { /* ignore */ }
            throw;
        }
        if (ownsTempFile) pin.TakeOwnershipOfImage();
    }

    public void ShowText(string text, bool isCode)
    {
        var pin = new TextPinWindow(text, isCode);
        pin.ClickThroughChanged += (w, enabled) => HandlePinClickThroughChanged(w, enabled);
        pin.Closed += (_, _) =>
        {
            _textPinWindows.Remove(pin);
            HandlePinClickThroughChanged(pin, false);
            if (_pinWindows.Count == 0 && _textPinWindows.Count == 0) _pinsHidden = false;
            onChanged();
            onClosed();
        };
        _textPinWindows.Add(pin);
        if (!_pinsHidden)
        {
            pin.Show();
            pin.Activate();
        }
        onChanged();
    }

    private void HandlePinClickThroughChanged(Window win, bool enabled)
    {
        bool changed = enabled ? _clickThroughPins.Add(win) : _clickThroughPins.Remove(win);
        if (changed)
        {
            onChanged();
        }
    }

    public void UnlockAllClickThrough()
    {
        foreach (var win in _clickThroughPins.ToList())
        {
            if (win is PinWindow imgPin) imgPin.SetClickThrough(false);
            else if (win is TextPinWindow txtPin) txtPin.SetClickThrough(false);
        }
        _clickThroughPins.Clear();
        onChanged();
    }

    public void RefreshLocalizedText()
    {
        foreach (var pin in _pinWindows) pin.RefreshLocalizedText();
        foreach (var pin in _textPinWindows) pin.RefreshLocalizedText();
    }

    public void ApplyFocusGlow(bool enabled)
    {
        PinWindow.FocusGlowEnabled = enabled;
        foreach (var pin in _pinWindows) pin.RefreshFocusGlow();
    }

    public void CloseAll()
    {
        foreach (var pin in _pinWindows.ToArray())
        {
            try { pin.Close(); } catch { /* ignore */ }
        }
        _pinWindows.Clear();
        foreach (var pin in _textPinWindows.ToArray())
        {
            try { pin.Close(); } catch { /* ignore */ }
        }
        _textPinWindows.Clear();
        _clickThroughPins.Clear();
        _pinsHidden = false;
    }
}
