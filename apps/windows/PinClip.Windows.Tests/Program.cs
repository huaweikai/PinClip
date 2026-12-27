// Run after cargo build -p pinclip-ffi. No app startup, watcher or system clipboard writes.
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using PinClip.Windows.Windows;

static class Program
{
    static void Check(bool ok, string message)
    {
        if (!ok) throw new InvalidOperationException(message);
    }

    [STAThread]
    static int Main()
    {
        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        foreach (var name in new[] { "Styles/Theme", "Generated/ThemeBrushes", "Generated/Tokens", "Styles/Motion", "Styles/Controls" })
            app.Resources.MergedDictionaries.Add(new ResourceDictionary
                { Source = new Uri($"/PinClip;component/{name}.xaml", UriKind.Relative) });

        var temp = Directory.CreateTempSubdirectory("pinclip-wpf-");
        try
        {
            using var core = new PinClipClient(temp.FullName);
            var dispatcher = Dispatcher.CurrentDispatcher;
            SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(dispatcher));
            var task = TestAsync(core);
            var frame = new DispatcherFrame();
            var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(15) };
            timer.Tick += (_, _) => frame.Continue = false;
            timer.Start();
            task.GetAwaiter().OnCompleted(() => frame.Continue = false);
            Dispatcher.PushFrame(frame);
            timer.Stop();
            Check(task.IsCompleted, "WPF test timeout");
            task.GetAwaiter().GetResult();
            Console.WriteLine("Clipboard WPF checks passed");
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex);
            return 1;
        }
        finally { temp.Delete(recursive: true); }
    }

    static async Task TestAsync(PinClipClient core)
    {
        const BindingFlags flags = BindingFlags.NonPublic | BindingFlags.Instance;
        I18n.SetLocale("en");
        var window = new ClipboardWindow(core);
        var type = window.GetType();
        void Invoke(string name, params object[] args) => type.GetMethod(name, flags)!.Invoke(window, args);
        T Control<T>(string name) => (T)window.FindName(name);
        var cache = new ThumbnailCache();
        var rows = Enumerable.Range(1, 32).Select(i => ClipCardItem.Create(
            new ClipItem { Id = i, Content = $"row{i}", ContentTruncated = i == 1 },
            i - 1, DateTimeOffset.UtcNow, cache)).ToList();
        type.GetField("_rows", flags)!.SetValue(window, rows);
        var copy = Control<Button>("DiffCopyBtn");
        var pin = Control<Button>("DiffPinBtn");
        var left = Control<ComboBox>("DiffLeftCombo");
        var right = Control<ComboBox>("DiffRightCombo");
        var box = Control<RichTextBox>("DiffContentBox");
        string Text() => new TextRange(box.Document.ContentStart, box.Document.ContentEnd).Text;

        Invoke("OpenDiffForCard", rows[30]);
        Check(left.SelectedIndex == 31 && right.SelectedIndex == 30, "Lost selected row beyond 30");
        Check(copy.IsEnabled == pin.IsEnabled && (!copy.IsEnabled || Text().Contains("row31")), "Export enabled before result");
        while (!copy.IsEnabled) await Task.Delay(10);
        Check(Text().Contains("row31") && Text().Contains("row32"), "Wrong diff pair");
        right.SelectedIndex = 8;
        right.SelectedIndex = 0; // Missing full text in the isolated store.
        Check(!copy.IsEnabled && !pin.IsEnabled && !Text().Contains("row31"), "Stale export");
        while (Control<TextBlock>("DiffStatsText").Text.Length != 0) await Task.Delay(10);
        Check(!copy.IsEnabled && !pin.IsEnabled, "Failed request left previous export active");
        right.SelectedIndex = 9;
        Invoke("CloseDiff");
        Invoke("OpenPreview", rows[0]);
        Check(!Control<Button>("PreviewQrPinBtn").IsEnabled, "QR enabled for summary");
        Invoke("OpenPreview", ClipCardItem.Create(new ClipItem
            { Id = 99, Content = "https://example.org", VisualKind = "url", UrlHost = "example.org", CharCount = 123 },
            0, DateTimeOffset.UtcNow, cache));
        var root = Control<Grid>("RootGrid");
        root.Measure(new Size(window.Width, window.Height));
        root.Arrange(new Rect(0, 0, window.Width, window.Height));
        var open = Control<Button>("PreviewOpenUrlBtn");
        var meta = Control<TextBlock>("PreviewMetaText");
        Check(open.ActualWidth > 0 && open.TranslatePoint(new Point(), root).X >= 0 &&
            open.TranslatePoint(new Point(), root).Y >= meta.TranslatePoint(new Point(0, meta.ActualHeight), root).Y,
            "English URL actions overlap the metadata");
        const string qrText = "  demo\n";
        var qr = await core.DevGenerateQrPngAsync(qrText);
        try
        {
            var decoded = await core.DetectQrInImageFileAsync(qr.PngPath);
            Check(decoded.SequenceEqual([qrText]), "QR round trip lost whitespace");
        }
        finally { File.Delete(qr.PngPath); }

        var prefix = string.Concat(Enumerable.Repeat("same\n", 1200));
        var result = await core.DevDiffTextAsync(prefix + "a", prefix + "b");
        Check(result.Lines.Last().RightLine == 1201 && !result.Truncated, "Missing tail difference");
        var patch = await core.DevDiffPatchAsync(prefix + "a", prefix + "b", true);
        Check(patch.EndsWith("-a\n+b") && patch.Split('\n').Length == 1202, "Incomplete patch");
        Check(!copy.IsEnabled, "Closed diff was repopulated");
        window.Close();
    }
}
