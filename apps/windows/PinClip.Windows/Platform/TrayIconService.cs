using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;

namespace PinClip.Windows.Platform;

public sealed class TrayIconService : IDisposable
{
    private readonly NotifyIcon _notifyIcon;
    private readonly Icon _icon;
    private readonly Action _openClipboard;
    private readonly Action _openTranslate;
    private readonly Action _startScreenshotTranslate;
    private readonly Action _startScreenshotAnnotate;
    private readonly Action _openSettings;
    private readonly Action _exitApp;
    private bool _disposed;

    public TrayIconService(
        Action openClipboard,
        Action openTranslate,
        Action startScreenshotTranslate,
        Action startScreenshotAnnotate,
        Action openSettings,
        Action exitApp)
    {
        _openClipboard = openClipboard;
        _openTranslate = openTranslate;
        _startScreenshotTranslate = startScreenshotTranslate;
        _startScreenshotAnnotate = startScreenshotAnnotate;
        _openSettings = openSettings;
        _exitApp = exitApp;

        _icon = LoadAppIcon();
        _notifyIcon = new NotifyIcon
        {
            Icon = _icon,
            Text = "PinClip",
            Visible = true
        };
        _notifyIcon.DoubleClick += (_, _) => _openSettings();
    }

    public void RefreshMenu(ShortcutConfig shortcuts)
    {
        var menu = new ContextMenuStrip();

        menu.Items.Add(CreateItem($"{L10n.MenuClipboard}   ({shortcuts.Clipboard})", _openClipboard));
        menu.Items.Add(CreateItem($"{L10n.MenuTranslate}   ({shortcuts.Translate})", _openTranslate));
        menu.Items.Add(CreateItem($"{L10n.MenuScreenshotPin}   ({shortcuts.Screenshot})", _startScreenshotAnnotate));
        menu.Items.Add(CreateItem(L10n.MenuScreenshotTranslate, _startScreenshotTranslate));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(CreateItem(L10n.MenuSettings, _openSettings));
        menu.Items.Add(CreateItem(L10n.MenuQuit, _exitApp));

        var old = _notifyIcon.ContextMenuStrip;
        _notifyIcon.ContextMenuStrip = menu;
        old?.Dispose();
    }

    public void ShowBalloon(string title, string message)
    {
        _notifyIcon.ShowBalloonTip(2500, title, message, ToolTipIcon.Info);
    }

    private static ToolStripMenuItem CreateItem(string text, Action onClick)
    {
        var item = new ToolStripMenuItem(text);
        item.Click += (_, _) => onClick();
        return item;
    }

    private static Icon LoadAppIcon()
    {
        try
        {
            var streamInfo = System.Windows.Application.GetResourceStream(
                new Uri("pack://application:,,,/Assets/icon.ico", UriKind.Absolute));
            if (streamInfo?.Stream is { } stream)
            {
                using (stream)
                {
                    return new Icon(stream, new Size(32, 32));
                }
            }
        }
        catch
        {
            // Fallback to synthesized GDI+ emblem if resource stream is unavailable.
        }
        return CreatePinClipIcon();
    }

    private static Icon CreatePinClipIcon()
    {
        using var bmp = new Bitmap(32, 32);
        using var g = Graphics.FromImage(bmp);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(Color.Transparent);

        using var bgPath = CreateRoundedRect(2, 2, 28, 28, 7);
        using var bgBrush = new LinearGradientBrush(
            new Rectangle(2, 2, 28, 28),
            Color.FromArgb(255, 59, 130, 246),
            Color.FromArgb(255, 37, 99, 235),
            45f);
        g.FillPath(bgBrush, bgPath);

        using var pen = new Pen(Color.White, 2.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round };
        // Stylized pin / clip emblem
        g.DrawArc(pen, 10, 8, 12, 10, 180, 180);
        g.DrawLine(pen, 10, 13, 10, 22);
        g.DrawLine(pen, 22, 13, 22, 20);
        g.DrawArc(pen, 10, 17, 12, 8, 0, 180);

        var hIcon = bmp.GetHicon();
        return (Icon)Icon.FromHandle(hIcon).Clone();
    }

    private static GraphicsPath CreateRoundedRect(int x, int y, int width, int height, int radius)
    {
        int d = radius * 2;
        var path = new GraphicsPath();
        path.AddArc(x, y, d, d, 180, 90);
        path.AddArc(x + width - d, y, d, d, 270, 90);
        path.AddArc(x + width - d, y + height - d, d, d, 0, 90);
        path.AddArc(x, y + height - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _notifyIcon.Visible = false;
        _notifyIcon.ContextMenuStrip?.Dispose();
        _notifyIcon.Dispose();
        _icon.Dispose();
    }
}
