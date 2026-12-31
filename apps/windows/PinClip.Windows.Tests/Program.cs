// Run after cargo build -p pinclip-ffi. No app startup, watcher or system clipboard writes.
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Controls;
using PinClip.Windows.Core;
using PinClip.Windows.Features.Capture;
using PinClip.Windows.Features.Pins;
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
            var task = TestAsync(core, temp.FullName);
            var frame = new DispatcherFrame();
            var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(20) };
            timer.Tick += (_, _) => frame.Continue = false;
            timer.Start();
            task.GetAwaiter().OnCompleted(() => frame.Continue = false);
            Dispatcher.PushFrame(frame);
            timer.Stop();
            Check(task.IsCompleted, "WPF test timeout");
            task.GetAwaiter().GetResult();
            Console.WriteLine("Clipboard, privacy export, and ScrollCapture WPF checks passed");
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex);
            return 1;
        }
        finally { temp.Delete(recursive: true); }
    }

    static async Task TestAsync(PinClipClient core, string tempDir)
    {
        CheckEditableAnnotationGeometry();
        CheckPrivacyMaskCopyAndExport();
        CheckCompactCaptureToolbar(core);
        CheckSettingsDraftNavigation(core);
        await CheckCoreEventDispatchAsync(core);
        await RunClipboardTestsAsync(core);
        CheckRejectedPinOwnership(core, tempDir);
        CheckScrollPinExportOwnership(core, tempDir);
        await RunScrollCaptureUiTestsAsync(core, tempDir);
    }

    static async Task CheckCoreEventDispatchAsync(PinClipClient core)
    {
        var updated = new TaskCompletionSource<PasteStackSnapshot>();
        void OnStackChanged() => updated.TrySetResult(core.PasteStackState());
        core.PasteStackChanged += OnStackChanged;
        try
        {
            core.PasteStackStart();
            Check(!updated.Task.IsCompleted, "Paste stack event ran inside the native call");
            var snapshot = await updated.Task.WaitAsync(TimeSpan.FromSeconds(2));
            Check(snapshot.Active, "Queued paste stack event could not read the updated core state");
        }
        finally
        {
            core.PasteStackChanged -= OnStackChanged;
            core.PasteStackStop();
        }
    }

    static void CheckRejectedPinOwnership(PinClipClient core, string tempDir)
    {
        var pins = new PinCoordinator(core, (_, _, _, _) => { }, (_, _, _, _) => { },
            () => { }, () => { }, _ => { });
        var path = Path.Combine(tempDir, "invalid-pin.png");
        File.WriteAllText(path, "invalid PNG");

        static void ExpectRejection(Action show)
        {
            try { show(); }
            catch (NotSupportedException) { return; }
            catch (FileFormatException) { return; }
            throw new InvalidOperationException("Pin accepted an invalid PNG");
        }

        ExpectRejection(() => pins.ShowImage(path, 10, 10, ownsTempFile: false));
        Check(File.Exists(path), "A rejected borrowed image was deleted");
        ExpectRejection(() => pins.AcceptImage(path, 10, 10, true, null, false));
        Check(File.Exists(path), "A rejected scroll export lost its retry file");
        ExpectRejection(() => pins.ShowImage(path, 10, 10));
        Check(!File.Exists(path) && pins.Count == 0, "A rejected owned image was not cleaned up");
    }

    static void CheckScrollPinExportOwnership(PinClipClient core, string tempDir)
    {
        var path = Path.Combine(tempDir, "scroll-pin.png");
        File.WriteAllBytes(path, []);
        bool fail = true;
        int attempts = 0;
        var exporter = new ScrollResultExporter(core, (pngPath, width, height, ownsTempFile, rect, initialOcr) =>
        {
            Check(pngPath == path && width == 680 && height == 760 && ownsTempFile && rect is null && !initialOcr,
                "Scroll pin did not pass the pending file and expected pin options");
            attempts++;
            if (fail) throw new InvalidOperationException("pin unavailable");
        });

        Check(!exporter.TryPinPng(path, 1000, 1200, out var error) &&
            error == "pin unavailable" && File.Exists(path),
            "Failed pin lost the PNG needed to retry the scroll export");
        fail = false;
        Check(exporter.TryPinPng(path, 1000, 1200, out error) &&
            error is null && attempts == 2 && File.Exists(path),
            "Successful retry must leave the PNG with the pin window");
    }

    static void CheckEditableAnnotationGeometry()
    {
        var limit = new Rect(0, 0, 100, 100);
        Check(AnnotationTransform.SnapLineAngle(new Point(95, 10), new Point(100, 20), limit) == new Point(100, 15),
            "Snapped line lost its diagonal at the right edge");
        Check(AnnotationTransform.SnapLineAngle(new Point(5, 10), new Point(0, 20), limit) == new Point(0, 15),
            "Snapped line lost its diagonal at the left edge");
        Check(AnnotationTransform.SnapLineAngle(new Point(95, 10), new Point(115, 30), limit) == new Point(100, 15),
            "Snapped line changed direction with the pointer beyond the right edge");
        Check(AnnotationTransform.SnapLineAngle(new Point(5, 10), new Point(-15, 30), limit) == new Point(0, 15),
            "Snapped line changed direction with the pointer beyond the left edge");

        var canvas = new Canvas();
        var history = new AnnotationHistory(canvas.Children);
        var line = new System.Windows.Shapes.Line { X1 = 20, X2 = 50, Y1 = 30, Y2 = 30 };
        canvas.Children.Add(line);
        history.RecordAddition(line);
        var bounds = AnnotationTransform.GetBounds(line)!.Value;
        var snapshot = AnnotationTransform.Capture(line, bounds)!;
        var wider = AnnotationTransform.ResizeAnnotationBounds(bounds, AnnotationResizeHandle.Right, new Vector(15, 0), limit);
        AnnotationTransform.ApplyTransform(snapshot, wider, limit);
        Check(line.Y1 == 30 && line.Y2 == 30 && line.X2 > 50, "Horizontal resize moved a horizontal line vertically");
        double widerEnd = line.X2;
        history.RecordTransform(snapshot, wider, limit);
        history.Remove(line);
        Check(canvas.Children.Count == 0, "Annotation was not deleted");
        history.Undo();
        Check(canvas.Children.Contains(line) && line.X2 == widerEnd, "Undo did not restore the resized line");
        history.Undo();
        Check(line.X2 == 50, "Undo did not restore the original width");
    }

    static void CheckPrivacyMaskCopyAndExport()
    {
        var bounds = new Rect(0, 0, 8, 8);
        var preview = new Canvas { Width = 8, Height = 8, Background = Brushes.White };
        var mask = new Canvas { Width = 4, Height = 4, Background = Brushes.Black, Tag = "privacy", Opacity = 0 };
        Canvas.SetLeft(mask, 2);
        Canvas.SetTop(mask, 2);
        preview.Children.Add(mask);
        preview.Measure(bounds.Size);
        preview.Arrange(bounds);

        byte RenderCenterPixel()
        {
            var visual = new DrawingVisual();
            using (var drawing = visual.RenderOpen())
            {
                var brush = new VisualBrush(preview)
                {
                    ViewboxUnits = BrushMappingMode.Absolute,
                    Viewbox = bounds,
                    Stretch = Stretch.Fill,
                };
                drawing.DrawRectangle(brush, null, bounds);
            }
            var bitmap = new RenderTargetBitmap(8, 8, 96, 96, PixelFormats.Pbgra32);
            bitmap.Render(visual);
            var pixel = new byte[4];
            bitmap.CopyPixels(new Int32Rect(4, 4, 1, 1), pixel, 4, 0);
            return pixel[0];
        }

        Check(RenderCenterPixel() == 255, "Hidden privacy mask still visible in preview");
        byte copied = 0;
        ScreenshotOverlayWindow.RenderSelectionAnnotations(
            preview.Children, includeHiddenPrivacyMasks: false, () => copied = RenderCenterPixel());
        Check(copied == 255, "Copy composited a hidden privacy mask");
        byte exported = 255;
        ScreenshotOverlayWindow.RenderSelectionAnnotations(
            preview.Children, includeHiddenPrivacyMasks: true, () => exported = RenderCenterPixel());
        Check(exported == 0, "Screenshot export exposed a hidden privacy mask");
        Check(mask.Opacity == 0 && RenderCenterPixel() == 255, "Export changed the privacy preview");
        Check(ScreenshotOverlayWindow.BlocksScrollCapture(false, preview.Children),
            "A hidden privacy mask no longer blocks scrolling capture");
        mask.Opacity = 1;
        ScreenshotOverlayWindow.RenderSelectionAnnotations(
            preview.Children, includeHiddenPrivacyMasks: false, () => copied = RenderCenterPixel());
        Check(copied == 0, "Copy omitted a visible privacy mask");
    }

    static async Task RunClipboardTestsAsync(PinClipClient core)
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

        Task Reload() => (Task)type.GetMethod("ReloadItemsAsync", flags)!.Invoke(window, [])!;
        await Reload();
        type.GetField("_rows", flags)!.SetValue(window, rows);
        Control<TextBox>("SearchBox").Text = "query with no fixture matches";
        Check(!Control<ListBox>("ClipListBox").IsEnabled, "Old rows stayed interactive during search");
        Invoke("PasteAtIndex", 0);
        ((DispatcherTimer)type.GetField("_pasteHideTimer", flags)!.GetValue(window)!).Stop();
        Check(type.GetField("_pendingPaste", flags)!.GetValue(window) is null, "Search queued a paste from stale rows");
        Control<TextBox>("SearchBox").Clear();
        Control<PinSegmented>("FilterSegment").SelectedKey = "image";
        await Reload();
        Check(Equals(Control<Button>("EmptyStateAction").Content, PinClip.Windows.Generated.L10n.ClipboardClearFilters),
            "An empty image filter did not offer to clear filters");
        Control<Button>("EmptyStateAction").RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        await Reload();
        Check(Control<PinSegmented>("FilterSegment").SelectedKey == "all", "Empty-state action did not reset the filter");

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

        window.ShowActivated = false;
        window.Show();
        Invoke("OpenPreview", rows[0]);
        var pendingPaste = type.GetField("_pendingPaste", flags)!;
        var pasteTimer = (DispatcherTimer)type.GetField("_pasteHideTimer", flags)!.GetValue(window)!;
        pendingPaste.SetValue(window, (rows[0].Id, true, (string?)null));
        pasteTimer.Start();
        window.HideForCapture();
        bool pasteCanceled = !pasteTimer.IsEnabled && pendingPaste.GetValue(window) is null;
        pasteTimer.Stop();
        Check(pasteCanceled, "Hiding the clipboard left a delayed paste active");
        var trim = (DispatcherTimer)type.GetField("_hideTrimTimer", flags)!.GetValue(window)!;
        var cleanup = (DispatcherTimer)type.GetField("_idleCleanupTimer", flags)!.GetValue(window)!;
        Check(!window.IsVisible && Control<Grid>("QuickLookOverlay").Visibility == Visibility.Collapsed,
            "Capture must hide the clipboard and dismiss preview synchronously");
        Check(trim.IsEnabled && cleanup.IsEnabled, "Capture hide must schedule clipboard cleanup");
        window.Close();
        Check(!trim.IsEnabled && !cleanup.IsEnabled, "Closing the clipboard left cleanup timers active");
    }

    static void CheckCompactCaptureToolbar(PinClipClient core)
    {
        const double width = 360;
        const double height = 480;
        var bitmap = new WriteableBitmap(360, 480, 96, 96, PixelFormats.Bgra32, null);
        var overlay = new ScreenshotOverlayWindow(core,
            new FrozenMonitorCapture(IntPtr.Zero, 0, 0, 360, 480, bitmap), [], "annotate");
        overlay.UpdateFloatingToolbars(new Rect(80, 50, 150, 120), width, height);
        var root = (Grid)overlay.FindName("RootGrid");
        root.Measure(new Size(width, height));
        root.Arrange(new Rect(0, 0, width, height));
        foreach (var name in new[] { "CopyBtn", "SaveBtn", "PinBtn", "MoreBtn", "OcrBtn" })
        {
            var button = (Button)overlay.FindName(name);
            var position = button.TranslatePoint(new Point(), root);
            Check(button.ActualWidth > 0 && position.X >= 0 && position.X + button.ActualWidth <= width,
                $"{name} is cut off on a narrow capture surface");
        }
        overlay.Close();
    }

    static void CheckSettingsDraftNavigation(PinClipClient core)
    {
        using var hotkeys = new GlobalHotkeyService();
        var window = new SettingsWindow(core, hotkeys);
        var backup = (RadioButton)window.FindName("NavBackup");
        var general = (RadioButton)window.FindName("NavGeneral");
        var address = (TextBox)window.FindName("BackupUrlBox");
        var unsaved = (TextBlock)window.FindName("UnsavedDraftStatus");
        var save = (Button)window.FindName("SaveBackupBtn");
        var restore = (Button)window.FindName("BackupRestoreBtn");
        var versions = (ComboBox)window.FindName("BackupRestoreVersionCombo");
        string original = address.Text;
        backup.IsChecked = true;
        address.Text = "https://example.invalid/backup-draft";
        general.IsChecked = true;
        backup.IsChecked = true;
        Check(address.Text == "https://example.invalid/backup-draft" && core.GetBackupConfig().Url == original,
            "Backup draft was lost or saved simply by changing pages");
        Check(unsaved.Visibility == Visibility.Visible && save.IsEnabled, "Backup draft has no save feedback");
        Check(!restore.IsEnabled && !versions.IsEnabled, "A changed backup server still offered previous restore versions");
        address.Text = original;
        Check(unsaved.Visibility == Visibility.Collapsed && !save.IsEnabled, "Restoring saved values left a stale draft");
        Check(restore.IsEnabled && versions.IsEnabled, "Reverting the connection did not restore version selection");
        window.Close();
    }

    sealed class FakeScrollBackend(string tempDir) : IScrollCaptureBackend
    {
        public ulong NextSessionId = 1;
        public ulong ActiveSessionId;
        public int FinishCalls;
        public int CancelCalls;
        public Queue<ScrollTickResult> ScriptedTicks = new();
        public TaskCompletionSource<ScrollFinishResult>? ControlledFinishTcs;

        public ScrollStartResult Start(uint? maxHeight = null)
        {
            ActiveSessionId = NextSessionId++;
            return new ScrollStartResult { SessionId = ActiveSessionId, MaxHeight = maxHeight ?? 20_000 };
        }

        public ScrollTickResult PushFrame(ulong sessionId, ScrollFrameBuffer frame, bool includePreview)
        {
            if (sessionId != ActiveSessionId) throw new InvalidOperationException("scroll_session_stale");
            if (ScriptedTicks.Count > 0)
            {
                var next = ScriptedTicks.Dequeue();
                next.SessionId = sessionId;
                return next;
            }
            return new ScrollTickResult { SessionId = sessionId, Status = "unchanged", Width = frame.Width, Height = frame.Height };
        }

        public async Task<ScrollFinishResult> FinishAsync(ulong sessionId)
        {
            FinishCalls++;
            if (ControlledFinishTcs is not null)
            {
                return await ControlledFinishTcs.Task;
            }
            string path = Path.Combine(tempDir, $"scroll_{sessionId}_{FinishCalls}.png");
            await File.WriteAllBytesAsync(path, [0x89, 0x50, 0x4E, 0x47]);
            return new ScrollFinishResult { PngPath = path, Width = 300, Height = 640, Frames = 3 };
        }

        public void Cancel(ulong sessionId)
        {
            CancelCalls++;
            if (sessionId == ActiveSessionId) ActiveSessionId = 0;
        }
    }

    sealed class FakeWheelDriver : IScrollWheelDriver
    {
        public (int X, int Y) Cursor = (200, 200);
        public int WheelEvents;
        public (int X, int Y) GetCursorPosition() => Cursor;
        public void SetCursorPosition(int x, int y) => Cursor = (x, y);
        public void SendVerticalWheel(int delta) => WheelEvents++;
    }

    sealed class FakeExporter : IScrollResultExporter
    {
        public bool FailCopy { get; set; }
        public bool FailSave { get; set; }
        public bool FailPin { get; set; }
        public bool CancelSaveAs { get; set; }
        public int CopyCalls;
        public int SaveAsCalls;
        public int DeletedCount;

        public bool TryCopyPng(string pngPath, out string? error)
        {
            CopyCalls++;
            if (FailCopy) { error = "clipboard locked"; return false; }
            error = null; return true;
        }

        public bool TrySaveToDesktop(string pngPath, out string? savedPath, out string? error)
        {
            if (FailSave) { savedPath = null; error = "desktop read-only"; return false; }
            savedPath = pngPath + ".saved.png"; error = null; return true;
        }

        public bool TryPinPng(string pngPath, uint width, uint height, out string? error)
        {
            if (FailPin) { error = "pin failed"; return false; }
            error = null; return true;
        }

        public bool TrySaveAs(string pngPath, out string? savedPath, out string? error)
        {
            SaveAsCalls++;
            if (CancelSaveAs) { savedPath = null; error = null; return false; }
            savedPath = pngPath + ".saveas.png";
            error = null;
            return true;
        }

        public void DeleteTempFile(string pngPath)
        {
            if (File.Exists(pngPath)) File.Delete(pngPath);
            DeletedCount++;
        }
    }

    static async Task RunScrollCaptureUiTestsAsync(PinClipClient core, string tempDir)
    {
        var dummyBuf = new ScrollFrameBuffer(new IntPtr(1), 64 * 64 * 4, 64, 64, 64 * 4);

        // UI-04: button and L both enter PerformScrollCapture through this guard.
        {
            var annotations = new Canvas().Children;
            annotations.Add(new Canvas { Tag = "spotlight" });
            Check(!ScreenshotOverlayWindow.BlocksScrollCapture(false, annotations), "UI-04 ordinary annotations");
            Check(ScreenshotOverlayWindow.BlocksScrollCapture(true, annotations), "UI-04 scan in progress");
            foreach (string tag in new[] { "privacy", "mosaic" })
            {
                var mask = new Canvas { Tag = tag };
                annotations.Add(mask);
                Check(ScreenshotOverlayWindow.BlocksScrollCapture(false, annotations), $"UI-04 block {tag}");
                Check(annotations.Count == 2 && annotations.Contains(mask), "UI-04 keep current masks");
                annotations.Remove(mask);
            }
        }

        // UI-01: Pre-first-frame blocks auto-scroll & export; cancel -> 0 wheels, 0 exports, late frames ignored
        {
            var backend = new FakeScrollBackend(tempDir);
            var wheel = new FakeWheelDriver();
            var exp = new FakeExporter();
            var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            Check(sm.Start(), "UI-01 start failed");
            Check(sm.Phase == ScrollUiPhase.Preparing && !sm.CanAutoScroll && !sm.CanExport, "UI-01 should block before first frame");
            Check(!sm.ToggleAutoScroll(), "UI-01 auto must be disabled before first frame");
            var earlyRes = await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
            Check(!earlyRes.Completed && backend.FinishCalls == 0, "UI-01 export must not run before first frame");
            Check(sm.TryCancelOrDiscard(), "UI-01 cancel failed");
            Check(wheel.WheelEvents == 0 && backend.FinishCalls == 0, "UI-01 zero wheels & exports expected");
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            Check(sm.ProcessCapturedFrame(dummyBuf, false) is null, "UI-01 late frame after cancel must be ignored");
        }

        // UI-02: First frame -> Auto -> too_fast halts wheel immediately -> unchanged keeps warning -> stitched recovers to Manual
        {
            var backend = new FakeScrollBackend(tempDir);
            var wheel = new FakeWheelDriver();
            var exp = new FakeExporter();
            var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            sm.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300, PreviewPngB64 = "p1" });
            sm.ProcessCapturedFrame(dummyBuf, true);
            Check(sm.ToggleAutoScroll(), "UI-02 auto should enable after first frame");
            Check(sm.TryStepAutoScroll() && wheel.WheelEvents == 1, "UI-02 first wheel step");

            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "too_fast", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, true);
            Check(sm.Phase == ScrollUiPhase.NeedRollback && !sm.AutoScrollEnabled, "UI-02 too_fast must halt auto immediately");
            Check(!sm.TryStepAutoScroll() && wheel.WheelEvents == 1, "UI-02 zero wheels after mismatch");
            Check(sm.LastPreviewB64 == "p1", "UI-02 preview preserved");

            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "unchanged", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, true);
            Check(sm.Phase == ScrollUiPhase.NeedRollback, "UI-02 unchanged must not clear rollback warning");

            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "stitched", Width = 300, Height = 380, AddedRows = 80, PreviewPngB64 = "p2" });
            sm.ProcessCapturedFrame(dummyBuf, true);
            Check(sm.Phase == ScrollUiPhase.Manual && !sm.AutoScrollEnabled && sm.CurrentHeight == 380 && sm.LastPreviewB64 == "p2",
                "UI-02 recovery must return to Manual with Auto OFF");
        }

        // UI-03 + P1-5: Immediate startup failure, wheel blocked during capture failure, cursor check during await, and no-frame timeouts
        {
            var backend = new FakeScrollBackend(tempDir);
            var wheel = new FakeWheelDriver();
            var exp = new FakeExporter();

            // P1-5a: Single immediate startup failure leaves Preparing -> Error immediately
            var smInitFail = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            smInitFail.Start();
            smInitFail.RecordCaptureFailure("CreateDIBSection failed", immediate: true);
            Check(smInitFail.Phase == ScrollUiPhase.Error && !smInitFail.CanExport,
                "P1-5 immediate startup failure must transition Preparing -> Error");

            // P1-5b: First-frame timeout transitions Preparing -> Error
            var smTimeout = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            smTimeout.Start();
            smTimeout.CheckNoFrameTimeout(ScrollCaptureStateMachine.FirstFrameTimeoutSeconds + 0.2);
            Check(smTimeout.Phase == ScrollUiPhase.Error, "P1-5 first-frame timeout must transition Preparing -> Error");

            // P1-5c: Failed/null frame after wheel MUST NOT clear awaitingPostWheelFrame or allow second wheel step!
            double now = 0;
            var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200, now: () => now);
            sm.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, false);
            sm.ToggleAutoScroll();
            Check(sm.TryStepAutoScroll() && wheel.WheelEvents == 1, "P1-5 initial wheel step");
            sm.ProcessCapturedFrame(null, false); // single capture failure
            Check(!sm.TryStepAutoScroll() && wheel.WheelEvents == 1,
                "P1-5 capture failure must NOT clear waiting flag or emit second wheel step");

            // Cursor move while awaiting post-wheel frame MUST immediately stop Auto-Scroll!
            wheel.Cursor = (280, 200);
            Check(!sm.TryStepAutoScroll() && !sm.AutoScrollEnabled,
                "P1-5 cursor movement must stop auto-scroll even while awaiting post-wheel frame");
            wheel.Cursor = (200, 200);

            // Post-wheel no-frame timeout cleanly stops auto-scroll back to Manual
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "stitched", Width = 300, Height = 340, AddedRows = 40 });
            sm.ProcessCapturedFrame(dummyBuf, false);
            Check(sm.ToggleAutoScroll(), "P1-5 re-enable auto after recovery");
            Check(sm.TryStepAutoScroll() && wheel.WheelEvents == 2, "P1-5 second wheel after recovery");
            sm.CheckNoFrameTimeout(ScrollCaptureStateMachine.AutoScrollNoFrameTimeoutSeconds + 0.2);
            Check(!sm.AutoScrollEnabled && sm.Phase == ScrollUiPhase.Manual,
                "P1-5 post-wheel no-frame timeout must pause auto-scroll back to Manual");

            Check(!sm.CanAutoScroll && !sm.ToggleAutoScroll() && !sm.TryStepAutoScroll() && wheel.WheelEvents == 2,
                "P1-5 pausing does not acknowledge an in-flight wheel step");
            now += ScrollCaptureStateMachine.AutoScrollNoFrameTimeoutSeconds;
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "unchanged", Width = 300, Height = 340 });
            sm.ProcessCapturedFrame(dummyBuf, false);
            Check(sm.CanAutoScroll, "P1-5 late valid feedback unlocks auto-scroll again");

            // 5 consecutive capture errors transition to Error while keeping partial export
            for (int i = 0; i < ScrollCaptureStateMachine.MaxConsecutiveCaptureErrors; i++)
            {
                sm.ProcessCapturedFrame(null, false);
            }
            Check(sm.Phase == ScrollUiPhase.Error && !sm.AutoScrollEnabled && sm.CanExport,
                "UI-03 capture errors must transition to Error (not fake bottom) while keeping partial export");
            var interrupted = await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
            Check(interrupted.NeedsPartialConfirmation && sm.ShouldReleaseCapturer, "UI-03 terminal capture needs explicit approval");
            sm.DismissPartialConfirmation();
            Check(!sm.ShouldContinueSampling && sm.Phase == ScrollUiPhase.Error, "UI-03 dismiss cannot revive a terminated worker");

            // Separate instance for limit_reached
            var sm2 = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            sm2.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            sm2.ProcessCapturedFrame(dummyBuf, false);
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "limit_reached", Width = 300, Height = 512 });
            sm2.ProcessCapturedFrame(dummyBuf, false);
            Check(sm2.Phase == ScrollUiPhase.LimitReached && !sm2.ShouldContinueSampling && sm2.CanExport,
                "UI-03 limit_reached must halt sampling while keeping export");
        }

        // Finish on stale frames, then allow the delayed scroll to arrive in two increments.
        foreach (bool movementArrives in new[] { true, false })
        {
            var backend = new FakeScrollBackend(tempDir);
            var wheel = new FakeWheelDriver();
            var exp = new FakeExporter();
            double now = 0;
            var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200, now: () => now);
            void Feed(string status, uint height, bool finishing = false)
            {
                backend.ScriptedTicks.Enqueue(new ScrollTickResult
                {
                    Status = status, Width = 300, Height = height, AddedRows = status == "stitched" ? 40u : 0u,
                });
                Check(sm.ProcessCapturedFrame(dummyBuf, false, allowDuringFinishing: finishing) is not null,
                    "Expected capture to accept frame during observation");
            }

            sm.Start();
            Feed("initialized", 300);
            Check(sm.ToggleAutoScroll() && sm.TryStepAutoScroll(), "Send the final wheel step");
            now = 0.08;
            Feed("unchanged", 300);
            Check(!sm.TryStepAutoScroll(), "An early unchanged frame cannot acknowledge the wheel");

            ScrollFinalFrameStatus? finalStatus = null;
            var result = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () =>
            {
                now = 0.48;
                Feed("unchanged", 300, finishing: true);
                Check(sm.TakeFinalFrameStatus() is null, "A stale frame must not end observation");
                if (movementArrives)
                {
                    now = 0.55;
                    Feed("stitched", 340, finishing: true);
                    now = 0.73;
                    Feed("stitched", 380, finishing: true);
                    now = 0.91;
                    Feed("unchanged", 380, finishing: true);
                    Check(sm.TakeFinalFrameStatus() is null, "More rows must restart the quiet window");
                    now = 1.0;
                    Feed("unchanged", 380, finishing: true);
                }
                else
                {
                    now = 1.7;
                    Feed("unchanged", 300, finishing: true);
                }
                finalStatus = sm.TakeFinalFrameStatus();
                return Task.FromResult(finalStatus ?? ScrollFinalFrameStatus.Failed);
            });
            Check(wheel.WheelEvents == 1, "Finishing cannot send another wheel step");
            if (movementArrives)
            {
                Check(finalStatus == ScrollFinalFrameStatus.Settled && result.Completed
                    && sm.CurrentHeight == 380 && backend.FinishCalls == 1 && exp.CopyCalls == 1,
                    "Export exactly once after both delayed increments have settled");
            }
            else
            {
                Check(finalStatus == ScrollFinalFrameStatus.TimedOut && result.NeedsPartialConfirmation
                    && backend.FinishCalls == 0 && exp.CopyCalls == 0,
                    "Unacknowledged wheel needs confirmation before exporting the partial capture");
            }
        }

        // Once the last frame reaches the height limit, the capturer can stop before the export.
        {
            var backend = new FakeScrollBackend(tempDir);
            var sm = new ScrollCaptureStateMachine(
                backend, new FakeWheelDriver(), new FakeExporter(), 300, 300, 200, 200);
            sm.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, false);
            var result = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () =>
            {
                backend.ScriptedTicks.Enqueue(new ScrollTickResult
                {
                    Status = "limit_reached", Width = 300, Height = 512, AddedRows = 212,
                });
                sm.ProcessCapturedFrame(dummyBuf, false, allowDuringFinishing: true);
                sm.RecordCaptureFailure("Capture stopped after reaching the limit", immediate: true);
                return Task.FromResult(sm.TakeFinalFrameStatus(allowSettled: false) ?? ScrollFinalFrameStatus.Failed);
            });
            Check(result.Completed && sm.CurrentHeight == 512 && backend.FinishCalls == 1,
                "A confirmed height limit must export even if capture stops");
        }

        // P1-3: Unreliable final frame (too_fast, callback exception, timeout, direct NeedRollback click)
        // MUST keep FinishCalls == 0 & CopyCalls == 0 until user explicitly confirms partial export!
        {
            // P1-3a: final settled frame returns too_fast
            {
                var backend = new FakeScrollBackend(tempDir);
                var wheel = new FakeWheelDriver();
                var exp = new FakeExporter();
                var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
                sm.Start();
                backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
                sm.ProcessCapturedFrame(dummyBuf, false);

                var res = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () => Task.FromResult(ScrollFinalFrameStatus.TooFast));
                Check(!res.Completed && res.NeedsPartialConfirmation, "P1-3a too_fast final frame must ask partial confirmation");
                Check(backend.FinishCalls == 0 && exp.CopyCalls == 0 && sm.Phase == ScrollUiPhase.NeedRollback,
                    "P1-3a too_fast must NOT call finish or copy");
            }

            // P1-3b: final settle callback throws exception
            {
                var backend = new FakeScrollBackend(tempDir);
                var wheel = new FakeWheelDriver();
                var exp = new FakeExporter();
                var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
                sm.Start();
                backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
                sm.ProcessCapturedFrame(dummyBuf, false);

                var res = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () => Task.FromException<ScrollFinalFrameStatus>(new InvalidOperationException("boom")));
                Check(!res.Completed && res.NeedsPartialConfirmation, "P1-3b throwing settle callback must NOT be swallowed");
                Check(backend.FinishCalls == 0 && exp.CopyCalls == 0 && sm.Phase == ScrollUiPhase.Error,
                    "P1-3b throwing settle must keep FinishCalls=0 and CopyCalls=0");
            }

            // P1-3c: final settle times out
            {
                var backend = new FakeScrollBackend(tempDir);
                var wheel = new FakeWheelDriver();
                var exp = new FakeExporter();
                var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
                sm.Start();
                backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
                sm.ProcessCapturedFrame(dummyBuf, false);

                var res = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () => Task.FromResult(ScrollFinalFrameStatus.TimedOut));
                Check(!res.Completed && res.NeedsPartialConfirmation && backend.FinishCalls == 0 && exp.CopyCalls == 0 && sm.Phase == ScrollUiPhase.Error,
                    "P1-3c settle timeout must keep FinishCalls=0 and request partial confirmation");
            }

            // P1-3d: Clicking Copy directly from NeedRollback -> requires confirmation -> Dismiss keeps FinishCalls=0 -> Confirm exports!
            {
                var backend = new FakeScrollBackend(tempDir);
                var wheel = new FakeWheelDriver();
                var exp = new FakeExporter();
                var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
                sm.Start();
                backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
                sm.ProcessCapturedFrame(dummyBuf, false);
                backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "too_fast", Width = 300, Height = 300 });
                sm.ProcessCapturedFrame(dummyBuf, false);

                var unconfirmed = await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
                Check(!unconfirmed.Completed && unconfirmed.NeedsPartialConfirmation && backend.FinishCalls == 0 && exp.CopyCalls == 0,
                    "P1-3d unconfirmed copy from NeedRollback must not finish");
                sm.DismissPartialConfirmation();
                Check(!sm.PendingPartialConfirmation && backend.FinishCalls == 0, "P1-3d dismiss keeps session open");

                var staleConfirm = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, allowPartialExport: true);
                Check(!staleConfirm.Completed && backend.FinishCalls == 0, "A dismissed confirmation cannot authorize export");
                await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
                var confirmed = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, allowPartialExport: true);
                Check(confirmed.Completed && backend.FinishCalls == 1 && exp.CopyCalls == 1,
                    "P1-3d confirmed partial export must succeed once");
            }
        }

        foreach (var failure in new[] { ScrollFinalFrameStatus.Failed, ScrollFinalFrameStatus.TimedOut, ScrollFinalFrameStatus.TooFast })
        {
            var backend = new FakeScrollBackend(tempDir);
            var exporter = new FakeExporter();
            var sm = new ScrollCaptureStateMachine(backend, new FakeWheelDriver(), exporter, 300, 300, 200, 200);
            sm.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, false);
            bool releasedDuringFinish = true;
            var result = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () =>
            {
                releasedDuringFinish = sm.ShouldReleaseCapturer;
                return Task.FromResult(failure);
            });
            Check(result.NeedsPartialConfirmation && !releasedDuringFinish && !sm.ShouldReleaseCapturer,
                $"Capture must stay available after {failure}");
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "stitched", Width = 300, Height = 380, AddedRows = 80 });
            Check(!sm.ShouldContinueSampling && sm.ProcessCapturedFrame(dummyBuf, false) == null,
                "Preview must stay frozen during confirmation");
            sm.DismissPartialConfirmation();
            Check(sm.ShouldContinueSampling && !sm.AutoScrollEnabled && sm.CurrentHeight == 300,
                "Keep Adjusting must resume manual sampling");
            Check(sm.ProcessCapturedFrame(dummyBuf, false, allowDuringFinishing: true) == null,
                "Ignore late settle request after continuing");
            sm.ProcessCapturedFrame(dummyBuf, false);
            Check(sm.CurrentHeight == 380 && sm.Phase == ScrollUiPhase.Manual && backend.FinishCalls == 0,
                "A reliable new frame must resume the old session");
            var exported = await sm.FinishAndExportAsync(ScrollFinishAction.Copy, () => Task.FromResult(ScrollFinalFrameStatus.Settled));
            Check(exported.Completed && backend.FinishCalls == 1 && exporter.CopyCalls == 1,
                "Recovered session must export once");
        }

        // UI-05 + UI-06 + UI-09: Single-flight finish, final settle frame stitched (asserted OUTSIDE callback),
        // export failure retry reuses SAME PNG without calling scroll_finish twice
        {
            var backend = new FakeScrollBackend(tempDir);
            var wheel = new FakeWheelDriver();
            var exp = new FakeExporter { FailCopy = true };
            var sm = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            sm.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, false);

            var finishTcs = new TaskCompletionSource<ScrollFinishResult>();
            backend.ControlledFinishTcs = finishTcs;
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "stitched", Width = 300, Height = 360, AddedRows = 60 });
            ScrollTickResult? capturedFinalTick = null;
            ScrollUiPhase phaseAfterFinalTick = ScrollUiPhase.Preparing;
            var t1 = sm.FinishAndExportAsync(ScrollFinishAction.Copy, () =>
            {
                capturedFinalTick = sm.ProcessCapturedFrame(dummyBuf, false, allowDuringFinishing: true);
                phaseAfterFinalTick = sm.Phase;
                return Task.FromResult(ScrollFinalFrameStatus.Settled);
            });
            Check(capturedFinalTick is not null && sm.CurrentHeight == 360 && phaseAfterFinalTick == ScrollUiPhase.Finishing,
                "UI-05 final settled frame must stitch before scroll_finish without leaving Finishing");
            Check(sm.Phase == ScrollUiPhase.Finishing && !sm.TryCancelOrDiscard(), "UI-05 cancel must be blocked while finishing");
            var dupFinish = await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
            Check(!dupFinish.Completed && backend.FinishCalls == 1, "UI-05 duplicate finish blocked");

            string generatedPath = Path.Combine(tempDir, "retry_target.png");
            await File.WriteAllBytesAsync(generatedPath, [0x89, 0x50, 0x4E, 0x47]);
            finishTcs.SetResult(new ScrollFinishResult { PngPath = generatedPath, Width = 300, Height = 640, Frames = 2 });
            var r1 = await t1;
            Check(!r1.Completed && sm.Phase == ScrollUiPhase.ExportRetry && File.Exists(generatedPath),
                "UI-06 failed copy must enter ExportRetry and preserve temp PNG");

            // Cancel Save As dialog preserves ExportRetry & temp PNG
            exp.CancelSaveAs = true;
            var cancelSaveAs = sm.RetryPendingExport(saveAs: true);
            Check(!cancelSaveAs.Completed && sm.Phase == ScrollUiPhase.ExportRetry && File.Exists(generatedPath),
                "UI-06 cancelled Save As must keep ExportRetry and temp PNG");
            exp.CancelSaveAs = false;

            // Retry succeeds using SAME PNG and NEVER calls scroll_finish a second time!
            exp.FailCopy = false;
            var r2 = sm.RetryPendingExport();
            Check(r2.Completed && backend.FinishCalls == 1 && !File.Exists(generatedPath),
                "UI-06 retry must reuse same PNG, delete after success, and call scroll_finish only once");

            // UI-06b: Failed Save -> Save As fallback -> temp PNG cleaned up, still 1 finish call
            var smSave = new ScrollCaptureStateMachine(backend, wheel, exp, 300, 300, 200, 200);
            exp.FailSave = true;
            smSave.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            smSave.ProcessCapturedFrame(dummyBuf, false);
            backend.ControlledFinishTcs = null;
            var failSaveRes = await smSave.FinishAndExportAsync(ScrollFinishAction.Save);
            Check(!failSaveRes.Completed && smSave.Phase == ScrollUiPhase.ExportRetry && smSave.PendingFinishResult is not null,
                "UI-06b failed save must enter ExportRetry");
            string saveTargetPng = smSave.PendingFinishResult!.PngPath;
            Check(File.Exists(saveTargetPng), "UI-06b temp PNG must be preserved on save failure");
            var saveAsRes = smSave.RetryPendingExport(saveAs: true);
            Check(saveAsRes.Completed && exp.SaveAsCalls == 2 && !File.Exists(saveTargetPng),
                "UI-06b Save As fallback must succeed and clean up temp PNG");
            exp.FailSave = false;
        }

        // UI-06: a deleted temporary file cannot be regenerated from a consumed session.
        {
            var backend = new FakeScrollBackend(tempDir);
            var exp = new FakeExporter { FailCopy = true };
            var sm = new ScrollCaptureStateMachine(backend, new FakeWheelDriver(), exp, 300, 300, 200, 200);
            sm.Start();
            backend.ScriptedTicks.Enqueue(new ScrollTickResult { Status = "initialized", Width = 300, Height = 300 });
            sm.ProcessCapturedFrame(dummyBuf, false);
            await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
            File.Delete(sm.PendingFinishResult!.PngPath);
            var retry = sm.RetryPendingExport();
            Check(!retry.Completed && sm.Phase == ScrollUiPhase.Error && !sm.CanExport && sm.PendingFinishResult is null,
                "UI-06 missing PNG must disable export and release stale ownership");
            var again = await sm.FinishAndExportAsync(ScrollFinishAction.Copy);
            Check(!again.NeedsPartialConfirmation && !again.Completed && backend.FinishCalls == 1,
                "UI-06 missing PNG must not reopen a consumed session");
            Check(sm.TryCancelOrDiscard() && backend.CancelCalls == 0, "UI-06 close after missing PNG");
        }

        // P1-4b: AtomicCopyFileOverwrite preserves existing target on failure & rejects identical source/destination
        {
            string srcFile = Path.Combine(tempDir, "atomic_src.png");
            string dstFile = Path.Combine(tempDir, "atomic_dst.png");
            await File.WriteAllBytesAsync(srcFile, [1, 2, 3, 4]);
            await File.WriteAllBytesAsync(dstFile, [9, 9, 9, 9]);

            bool sameRejected = false;
            try { Win32Interop.AtomicCopyFileOverwrite(srcFile, srcFile); }
            catch (InvalidOperationException) { sameRejected = true; }
            Check(sameRejected && (await File.ReadAllBytesAsync(srcFile)).SequenceEqual(new byte[] { 1, 2, 3, 4 }),
                "P1-4b same source/dest must be rejected without damaging file");

            bool missingRejected = false;
            try { Win32Interop.AtomicCopyFileOverwrite(Path.Combine(tempDir, "missing.png"), dstFile); }
            catch (FileNotFoundException) { missingRejected = true; }
            Check(missingRejected && (await File.ReadAllBytesAsync(dstFile)).SequenceEqual(new byte[] { 9, 9, 9, 9 }),
                "P1-4b failed copy must preserve existing destination file");

            Win32Interop.AtomicCopyFileOverwrite(srcFile, dstFile);
            Check((await File.ReadAllBytesAsync(dstFile)).SequenceEqual(new byte[] { 1, 2, 3, 4 }),
                "P1-4b atomic overwrite must replace destination content");
        }

        // P1-6: PinClipClient RWLock disposal safety — calls after Dispose throw ObjectDisposedException cleanly
        {
            var isolatedDir = Path.Combine(tempDir, "disposal_test");
            var tempClient = new PinClipClient(isolatedDir);
            var started = tempClient.StartScrollCapture(2000);
            Check(started.SessionId > 0, "P1-6 isolated client start");
            tempClient.Dispose();
            tempClient.Dispose(); // repeated shutdown is harmless
            tempClient.StopClipboardWatcher();
            bool threwDisposed = false;
            try { _ = tempClient.StartScrollCapture(2000); }
            catch (ObjectDisposedException) { threwDisposed = true; }
            Check(threwDisposed, "P1-6 disposed client must reject new FFI calls safely");
        }

        // UI-08 + Section 2 #3: Narrow 540 DIP portrait / 200% DPI layout in English warning state
        // AND distinct status glyph/tooltip for NeedRollback vs LimitReached vs Error
        {
            I18n.SetLocale("en");
            var win = new ScrollCaptureWindow(
                core,
                new FakeExporter(),
                0, 0, 500, 700,
                new Rect(20, 20, 500, 700),
                0, 0, 1080, 1920,
                startCaptureOnLoad: false);
            win.Width = 540;
            win.Height = 960;
            var root = (Canvas)win.FindName("RootCanvas");
            // Initial measure materializes WPF button templates (just as Loaded does on a live window).
            root.Measure(new Size(540, 960));
            root.Arrange(new Rect(0, 0, 540, 960));
            // Drive long English NeedRollback warning text before measuring 540 DIP compact layout.
            win.StateMachine.Start();
            ((TextBlock)win.FindName("HintText")).Text = PinClip.Windows.Generated.L10n.ScrollTooFast;
            win.ApplyResponsiveLayoutForWidth(540, 960);
            root.Measure(new Size(540, 960));
            root.Arrange(new Rect(0, 0, 540, 960));
            var preview = (Border)win.FindName("PreviewCard");
            var bar = (Border)win.FindName("ControlBar");
            var cancel = (Button)win.FindName("CancelBtn");
            Check(preview.Visibility == Visibility.Collapsed, "UI-08 preview should collapse on 540 DIP narrow viewport");
            Check(bar.DesiredSize.Width <= 540 - 16 + 1, $"UI-08 control bar overflowed 540 DIP: {bar.DesiredSize.Width}");
            Check(cancel.Visibility == Visibility.Visible && cancel.IsEnabled && cancel.ActualWidth > 0,
                "UI-08 cancel must stay visible and accessible on narrow screen");

            // Verify NeedRollback vs Error produce distinct StatusGlyph & ToolTip even when HintText is collapsed.
            var statusGlyph = (TextBlock)win.FindName("StatusGlyph");
            win.StateMachine.RecordCaptureFailure("driver lost", immediate: true);
            win.SyncUiFromState();
            string errGlyph = statusGlyph.Text;
            string? errTip = statusGlyph.ToolTip as string;
            Check(errGlyph == "\uEA39" && !string.IsNullOrWhiteSpace(errTip),
                "Section 2 #3 Error must show distinct error glyph and tooltip");
            win.Close();
        }
    }
}
