using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;

namespace PinClip.Windows.Windows;

public partial class ClipboardWindow : Window
{
    private readonly PinClipClient _core;
    private readonly ThumbnailCache _thumbCache = new(maxEntries: 120);
    private readonly DispatcherTimer _searchDebounce;
    private readonly DispatcherTimer _hideTrimTimer;
    private readonly DispatcherTimer _idleCleanupTimer;

    private List<ClipCardItem> _rows = [];
    private string _activeFilter = "all";
    private bool _suppressDeactivate;
    private ClipCardItem? _previewCard;
    private long _previewGeneration;
    private long _reloadGeneration;

    public event Action<string>? TranslateTextRequested;
    public event Action<string, uint, uint, bool>? TranslateImageRequested;
    public event Action<string, double, double, bool>? PinImageRequested;

    public ClipboardWindow(PinClipClient core)
    {
        InitializeComponent();
        Win32Interop.ConfigureCustomChrome(this, Win32Interop.DWMSBT_TRANSIENTWINDOW);
        _core = core;

        _searchDebounce = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(80) };
        _searchDebounce.Tick += (_, _) =>
        {
            _searchDebounce.Stop();
            ReloadItems();
        };

        _hideTrimTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1200) };
        _hideTrimTimer.Tick += (_, _) =>
        {
            _hideTrimTimer.Stop();
            if (!IsVisible)
            {
                Dispatcher.BeginInvoke(DispatcherPriority.ApplicationIdle, () =>
                {
                    if (!IsVisible)
                    {
                        Win32Interop.TrimProcessMemory(compactLoh: false);
                    }
                });
            }
        };

        _idleCleanupTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(120) };
        _idleCleanupTimer.Tick += (_, _) =>
        {
            _idleCleanupTimer.Stop();
            if (!IsVisible)
            {
                TeardownIdleCache();
            }
        };

        _core.ClipboardChanged += () =>
        {
            if (IsVisible) ReloadItems();
        };

        RefreshLocalizedText();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_TRANSIENTWINDOW);
    }

    public void RefreshLocalizedText()
    {
        SearchPlaceholder.Text = L10n.ClipboardSearchPlaceholder;
        FilterAllBtn.Content = L10n.ClipboardFilterAll;
        FilterTextBtn.Content = L10n.ClipboardFilterText;
        FilterImageBtn.Content = L10n.ClipboardFilterImage;
        FilterPinnedBtn.Content = L10n.ClipboardFilterPinned;
        EmptyStateText.Text = L10n.ClipboardEmpty;
        HintPaste.Text = L10n.ClipboardFooterPaste;
        HintQuick.Text = L10n.ClipboardFooterQuick;
        HintLook.Text = L10n.ClipboardFooterLook;
        HintTab.Text = L10n.ClipboardFooterFilter;
        ClearAllBtn.Content = L10n.ClipboardClearUnpinned;

        PreviewTitleText.Text = L10n.ClipboardPreviewTitle;
        PreviewOpenUrlBtn.Content = L10n.ClipboardTooltipOpenUrl;
        PreviewPinScreenBtn.Content = L10n.ClipboardTooltipPinScreen;
        PreviewTranslateBtn.Content = L10n.TranslateAction;
        PreviewPasteBtn.Content = L10n.ClipboardPasteEnter;

        if (IsVisible)
        {
            ReloadItems();
        }
    }

    public void ShowAndFocus()
    {
        _hideTrimTimer.Stop();
        _idleCleanupTimer.Stop();
        _suppressDeactivate = true;
        ClosePreview();
        SearchBox.Text = string.Empty;
        _activeFilter = "all";
        FilterAllBtn.IsChecked = true;
        PositionNearCursor();
        ReloadItems();
        Show();
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_TRANSIENTWINDOW);
        Activate();
        SearchBox.Focus();
        Dispatcher.BeginInvoke(DispatcherPriority.Input, () =>
        {
            SearchBox.Focus();
            Keyboard.Focus(SearchBox);
            _suppressDeactivate = false;
        });
    }

    public void HideAndRestoreFocus()
    {
        HidePanel();
        _core.RestorePreviousApp();
    }

    private void HidePanel()
    {
        ClosePreview();
        Hide();
        _hideTrimTimer.Stop();
        _hideTrimTimer.Start();
        _idleCleanupTimer.Stop();
        _idleCleanupTimer.Start();
    }

    private void TeardownIdleCache()
    {
        _hideTrimTimer.Stop();
        ClosePreview();
        _rows = [];
        ClipListBox.ItemsSource = null;
        _thumbCache.Clear();
        Win32Interop.TrimProcessMemory(compactLoh: true);
    }

    private void PositionNearCursor()
    {
        var (workArea, dpiX, dpiY) = Win32Interop.GetMonitorInfoAtCursor(this);
        var (px, py) = Win32Interop.GetPhysicalCursorPos();
        double dipX = px / dpiX;
        double dipY = py / dpiY;

        Left = Math.Clamp(dipX - Width / 2, workArea.Left + 12, Math.Max(workArea.Left + 12, workArea.Right - Width - 12));
        Top = Math.Clamp(dipY - 60, workArea.Top + 12, Math.Max(workArea.Top + 12, workArea.Bottom - Height - 12));
    }

    private void ReloadItems()
    {
        _ = ReloadItemsAsync();
    }

    private async Task ReloadItemsAsync()
    {
        long gen = ++_reloadGeneration;
        string? queryText = string.IsNullOrWhiteSpace(SearchBox.Text) ? null : SearchBox.Text.Trim();
        string filter = _activeFilter;

        List<ClipItem> rawItems;
        try
        {
            rawItems = await _core.ListClipboardAsync(new ClipQuery
            {
                Query = queryText,
                Filter = filter,
                Limit = 200,
                IncludeThumbnailDataUrl = false,
                SummaryOnly = true
            });
        }
        catch
        {
            rawItems = [];
        }

        if (gen != _reloadGeneration) return;

        long prevId = SelectedCard?.Id ?? -1;
        var now = DateTimeOffset.Now;
        var built = new List<ClipCardItem>(rawItems.Count);
        for (int i = 0; i < rawItems.Count; i++)
        {
            built.Add(ClipCardItem.Create(rawItems[i], i, now, _thumbCache));
        }
        _rows = built;

        ClipListBox.ItemsSource = _rows;
        CountBadge.Text = _rows.Count.ToString();
        CountPill.Visibility = _rows.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        EmptyStatePanel.Visibility = _rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        if (_rows.Count > 0)
        {
            int idx = _rows.FindIndex(r => r.Id == prevId);
            ClipListBox.SelectedIndex = idx >= 0 ? idx : 0;
        }

        if (_previewCard is not null)
        {
            var updated = _rows.FirstOrDefault(r => r.Id == _previewCard.Id);
            if (updated is not null)
            {
                OpenPreview(updated);
            }
            else
            {
                ClosePreview();
            }
        }
    }

    private ClipCardItem? SelectedCard => ClipListBox.SelectedItem as ClipCardItem;

    private void Card_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: ClipCardItem card })
        {
            card.EnsureThumbnailLoaded(_thumbCache, Dispatcher);
        }
    }

    private void Card_DataContextChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (e.NewValue is ClipCardItem card)
        {
            card.EnsureThumbnailLoaded(_thumbCache, Dispatcher);
        }
    }

    private void PasteCard(ClipCardItem? card, bool autoPaste = true)
    {
        if (card is null) return;
        HidePanel();
        long id = card.Id;
        _ = Task.Run(() =>
        {
            try { _core.CopyClipboardItem(id, autoPaste); }
            catch { /* ignore transient clipboard lock */ }
        });
    }

    private void PasteAtIndex(int index)
    {
        if (index >= 0 && index < _rows.Count)
        {
            PasteCard(_rows[index], autoPaste: true);
        }
    }

    private void OpenCardUrl(ClipCardItem? card)
    {
        if (card is null || !card.IsUrl) return;
        HidePanel();
        if (!card.Item.ContentTruncated && card.FullUri is { } uri)
        {
            Win32Interop.OpenUrlInBrowser(uri);
            return;
        }

        long id = card.Id;
        _ = _core.GetClipboardContentAsync(id).ContinueWith(t =>
        {
            if (t.IsCompletedSuccessfully
                && Uri.TryCreate(t.Result.Trim(), UriKind.Absolute, out var fullUri))
            {
                Win32Interop.OpenUrlInBrowser(fullUri);
            }
        }, TaskScheduler.Default);
    }

    private void PinCardToScreen(ClipCardItem? card)
    {
        if (card is null || !card.IsImage) return;
        var path = card.BestImagePath;
        if (string.IsNullOrWhiteSpace(path)) return;
        HidePanel();
        // ownsTempFile: false — image belongs to persistent clipboard storage
        PinImageRequested?.Invoke(path, card.Item.ImageWidth ?? 0, card.Item.ImageHeight ?? 0, false);
    }

    private void TranslateCard(ClipCardItem? card)
    {
        if (card is null) return;
        HidePanel();
        if (card.IsImage)
        {
            var path = card.BestImagePath;
            if (!string.IsNullOrWhiteSpace(path))
            {
                // ownsTempFile: false — image belongs to persistent clipboard storage
                TranslateImageRequested?.Invoke(path, card.Item.ImageWidth ?? 0, card.Item.ImageHeight ?? 0, false);
            }
        }
        else if (card.Item.ContentTruncated)
        {
            long id = card.Id;
            string fallback = card.Item.Content;
            _ = _core.GetClipboardContentAsync(id).ContinueWith(t =>
            {
                string full = t.IsCompletedSuccessfully && !string.IsNullOrWhiteSpace(t.Result)
                    ? t.Result
                    : fallback;
                Dispatcher.BeginInvoke(() => TranslateTextRequested?.Invoke(full));
            }, TaskScheduler.Default);
        }
        else if (!string.IsNullOrWhiteSpace(card.Item.Content))
        {
            TranslateTextRequested?.Invoke(card.Item.Content);
        }
    }

    // MARK: - Quick Look Preview

    private void TogglePreviewForSelected()
    {
        if (_previewCard is not null)
        {
            ClosePreview();
            return;
        }
        if (SelectedCard is { } card)
        {
            OpenPreview(card);
        }
    }

    private void OpenPreview(ClipCardItem card)
    {
        _previewCard = card;
        long gen = ++_previewGeneration;

        PreviewTitleText.Text = L10n.ClipboardPreviewTitle;
        PreviewTimeText.Text = card.RelativeTime;
        PreviewFullImage.Source = null;

        PreviewOpenUrlBtn.Visibility = card.IsUrl ? Visibility.Visible : Visibility.Collapsed;
        PreviewPinScreenBtn.Visibility = card.PinToScreenVisibility;
        PreviewTranslateBtn.Visibility = (!card.IsImage || !string.IsNullOrEmpty(card.BestImagePath))
            ? Visibility.Visible
            : Visibility.Collapsed;

        if (card.IsImage)
        {
            PreviewFullImage.Visibility = Visibility.Visible;
            PreviewTextStage.Visibility = Visibility.Collapsed;
            PreviewMetaText.Text = (card.Item.ImageWidth.HasValue && card.Item.ImageHeight.HasValue)
                ? $"{card.Item.ImageWidth} × {card.Item.ImageHeight} px"
                : L10n.ClipboardKindImage;

            var path = card.BestImagePath;
            if (!string.IsNullOrWhiteSpace(path))
            {
                _ = Task.Run<BitmapSource?>(() =>
                {
                    if (!File.Exists(path)) return null;
                    try
                    {
                        var bmp = new BitmapImage();
                        bmp.BeginInit();
                        bmp.CacheOption = BitmapCacheOption.OnLoad;
                        bmp.UriSource = new Uri(path);
                        bmp.EndInit();
                        bmp.Freeze();
                        return bmp;
                    }
                    catch
                    {
                        return null;
                    }
                }).ContinueWith(t =>
                {
                    if (t.IsCompletedSuccessfully && t.Result is { } bmp)
                    {
                        Dispatcher.BeginInvoke(() =>
                        {
                            if (_previewGeneration == gen && _previewCard?.Id == card.Id)
                            {
                                PreviewFullImage.Source = bmp;
                            }
                        });
                    }
                }, TaskScheduler.Default);
            }
        }
        else
        {
            PreviewFullImage.Visibility = Visibility.Collapsed;
            PreviewTextStage.Visibility = Visibility.Visible;
            PreviewMetaText.Text = $"{card.CharCount} {L10n.ClipboardUnitChars}";

            if (card.IsColor && card.ColorSwatchBrush is not null)
            {
                PreviewColorBanner.Background = card.ColorSwatchBrush;
                PreviewColorBanner.Visibility = Visibility.Visible;
            }
            else
            {
                PreviewColorBanner.Visibility = Visibility.Collapsed;
            }

            PreviewContentTextBox.FontFamily = (System.Windows.Media.FontFamily)FindResource(
                card.IsMonoText ? "PinMonoFont" : "PinUiFont");
            PreviewContentTextBox.FontSize = card.IsMonoText ? 12.5 : 13.5;
            PreviewContentTextBox.Text = card.Item.Content;

            if (card.Item.ContentTruncated)
            {
                long id = card.Id;
                _ = _core.GetClipboardContentAsync(id).ContinueWith(t =>
                {
                    if (t.IsCompletedSuccessfully)
                    {
                        var fullText = t.Result;
                        Dispatcher.BeginInvoke(() =>
                        {
                            if (_previewGeneration == gen && _previewCard?.Id == id)
                            {
                                PreviewContentTextBox.Text = fullText;
                            }
                        });
                    }
                }, TaskScheduler.Default);
            }
        }

        QuickLookOverlay.Visibility = Visibility.Visible;
    }

    private void ClosePreview()
    {
        _previewGeneration++;
        _previewCard = null;
        PreviewFullImage.Source = null;
        PreviewContentTextBox.Text = string.Empty;
        QuickLookOverlay.Visibility = Visibility.Collapsed;
    }

    // MARK: - Card Action Button Handlers

    private static ClipCardItem? CardFromSender(object sender)
        => (sender as FrameworkElement)?.DataContext as ClipCardItem;

    private void CardOpenUrl_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        OpenCardUrl(CardFromSender(sender));
    }

    private void CardPreview_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (CardFromSender(sender) is { } card)
        {
            ClipListBox.SelectedItem = card;
            OpenPreview(card);
        }
    }

    private void CardPinToScreen_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        PinCardToScreen(CardFromSender(sender));
    }

    private void CardTranslate_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        TranslateCard(CardFromSender(sender));
    }

    private void CardTogglePin_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (CardFromSender(sender) is { } card)
        {
            _core.ToggleClipboardPin(card.Id);
            ReloadItems();
        }
    }

    private void CardDelete_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (CardFromSender(sender) is { } card)
        {
            _core.DeleteClipboardItem(card.Id);
            ReloadItems();
        }
    }

    // MARK: - Quick Look Button Handlers

    private void QuickLookBackdrop_MouseDown(object sender, MouseButtonEventArgs e) => ClosePreview();
    private void ClosePreviewBtn_Click(object sender, RoutedEventArgs e) => ClosePreview();
    private void PreviewOpenUrlBtn_Click(object sender, RoutedEventArgs e) => OpenCardUrl(_previewCard);
    private void PreviewPinScreenBtn_Click(object sender, RoutedEventArgs e) => PinCardToScreen(_previewCard);
    private void PreviewTranslateBtn_Click(object sender, RoutedEventArgs e) => TranslateCard(_previewCard);
    private void PreviewPasteBtn_Click(object sender, RoutedEventArgs e) => PasteCard(_previewCard, autoPaste: true);

    // MARK: - Keyboard Navigation

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            if (_previewCard is not null)
            {
                ClosePreview();
                SearchBox.Focus();
            }
            else
            {
                HideAndRestoreFocus();
            }
            return;
        }

        if (e.Key == Key.Down)
        {
            e.Handled = true;
            MoveSelection(+1);
            return;
        }
        if (e.Key == Key.Up)
        {
            e.Handled = true;
            MoveSelection(-1);
            return;
        }
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            PasteCard(_previewCard ?? SelectedCard, autoPaste: true);
            return;
        }
        if (e.Key == Key.Tab)
        {
            e.Handled = true;
            CycleFilter(reverse: Keyboard.Modifiers.HasFlag(ModifierKeys.Shift));
            return;
        }

        // Space triggers Quick Look when search box is empty (and not selecting text in preview)
        if (e.Key == Key.Space
            && Keyboard.Modifiers == ModifierKeys.None
            && string.IsNullOrEmpty(SearchBox.Text)
            && !ReferenceEquals(Keyboard.FocusedElement, PreviewContentTextBox))
        {
            e.Handled = true;
            TogglePreviewForSelected();
            return;
        }

        if (Keyboard.Modifiers == ModifierKeys.Control)
        {
            // Ctrl+1..9 instant paste
            int digitIdx = e.Key switch
            {
                >= Key.D1 and <= Key.D9 => e.Key - Key.D1,
                >= Key.NumPad1 and <= Key.NumPad9 => e.Key - Key.NumPad1,
                _ => -1
            };
            if (digitIdx >= 0)
            {
                e.Handled = true;
                PasteAtIndex(digitIdx);
                return;
            }

            if (e.Key == Key.Y)
            {
                e.Handled = true;
                TogglePreviewForSelected();
            }
            else if (e.Key == Key.Back && SelectedCard is { } delCard)
            {
                e.Handled = true;
                _core.DeleteClipboardItem(delCard.Id);
                ReloadItems();
            }
            else if (e.Key == Key.P && SelectedCard is { } pinCard)
            {
                e.Handled = true;
                _core.ToggleClipboardPin(pinCard.Id);
                ReloadItems();
            }
            else if (e.Key == Key.T && SelectedCard is { } trCard)
            {
                e.Handled = true;
                TranslateCard(trCard);
            }
        }
    }

    private void MoveSelection(int delta)
    {
        if (_rows.Count == 0) return;
        int current = ClipListBox.SelectedIndex;
        int next = current < 0 ? 0 : Math.Clamp(current + delta, 0, _rows.Count - 1);
        ClipListBox.SelectedIndex = next;
        ClipListBox.ScrollIntoView(_rows[next]);
        if (_previewCard is not null)
        {
            OpenPreview(_rows[next]);
        }
    }

    private void CycleFilter(bool reverse = false)
    {
        string[] order = ["all", "text", "image", "pinned"];
        int idx = Array.IndexOf(order, _activeFilter);
        if (idx < 0) idx = 0;
        int nextIdx = reverse ? (idx - 1 + order.Length) % order.Length : (idx + 1) % order.Length;
        switch (order[nextIdx])
        {
            case "text": FilterTextBtn.IsChecked = true; break;
            case "image": FilterImageBtn.IsChecked = true; break;
            case "pinned": FilterPinnedBtn.IsChecked = true; break;
            default: FilterAllBtn.IsChecked = true; break;
        }
    }

    private void FilterBtn_Checked(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.RadioButton rb && rb.Tag is string tag)
        {
            _activeFilter = tag;
            if (IsLoaded) ReloadItems();
        }
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        bool empty = string.IsNullOrEmpty(SearchBox.Text);
        SearchPlaceholder.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        ClearSearchBtn.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        EscKeycapHint.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        _searchDebounce.Stop();
        _searchDebounce.Start();
    }

    private void ClearSearchBtn_Click(object sender, RoutedEventArgs e)
    {
        SearchBox.Text = string.Empty;
        SearchBox.Focus();
    }

    private void ClearAllBtn_Click(object sender, RoutedEventArgs e)
    {
        ClosePreview();
        _core.ClearUnpinnedClipboard();
        ReloadItems();
    }

    private void ClipListBox_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        // Ignore double-clicks on inline action buttons
        if (e.OriginalSource is DependencyObject dep && FindAncestor<System.Windows.Controls.Button>(dep) is not null)
        {
            return;
        }
        PasteCard(SelectedCard, autoPaste: true);
    }

    private void ClipListBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (IsVisible && _previewCard is null && !SearchBox.IsFocused)
        {
            SearchBox.Focus();
        }
    }

    private void Header_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.LeftButton == MouseButtonState.Pressed) DragMove();
    }

    private void Window_Deactivated(object sender, EventArgs e)
    {
        if (!_suppressDeactivate && IsVisible) HidePanel();
    }

    private static T? FindAncestor<T>(DependencyObject current) where T : DependencyObject
    {
        while (current is not null)
        {
            if (current is T match) return match;
            current = VisualTreeHelper.GetParent(current);
        }
        return null;
    }
}
