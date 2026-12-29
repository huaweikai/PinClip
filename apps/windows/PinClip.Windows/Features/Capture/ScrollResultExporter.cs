using PinClip.Windows.Core;
using PinClip.Windows.Platform;

namespace PinClip.Windows.Features.Capture;

internal sealed class ScrollResultExporter(PinClipClient core, OpenCapturePin pinImage) : IScrollResultExporter
{
    public bool TryCopyPng(string pngPath, out string? error)
    {
        try
        {
            if (Win32Interop.TrySetClipboardPngFile(pngPath))
            {
                error = null;
                return true;
            }
            core.CopyImageFileToClipboard(pngPath);
            error = null;
            return true;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return false;
        }
    }

    public bool TrySaveToDesktop(string pngPath, out string? savedPath, out string? error)
    {
        try
        {
            savedPath = core.SaveImageFileToDesktop(pngPath);
            error = null;
            return true;
        }
        catch (Exception ex)
        {
            savedPath = null;
            error = ex.Message;
            return false;
        }
    }

    public bool TryPinPng(string pngPath, uint width, uint height, out string? error)
    {
        try
        {
            pinImage(pngPath, Math.Min(width, 680), Math.Min(height, 760), ownsTempFile: true);
            error = null;
            return true;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return false;
        }
    }

    public bool TrySaveAs(string pngPath, out string? savedPath, out string? error)
    {
        try
        {
            var dlg = new Microsoft.Win32.SaveFileDialog
            {
                Filter = "PNG (*.png)|*.png",
                DefaultExt = ".png",
                FileName = $"PinClip_Scroll_{DateTime.Now:yyyyMMdd_HHmmss}.png"
            };
            if (dlg.ShowDialog() == true && !string.IsNullOrWhiteSpace(dlg.FileName))
            {
                Win32Interop.AtomicCopyFileOverwrite(pngPath, dlg.FileName);
                savedPath = dlg.FileName;
                error = null;
                return true;
            }
            savedPath = null;
            error = null;
            return false;
        }
        catch (Exception ex)
        {
            savedPath = null;
            error = ex.Message;
            return false;
        }
    }

    public void DeleteTempFile(string pngPath) => Win32Interop.TryDeleteFile(pngPath);
}
