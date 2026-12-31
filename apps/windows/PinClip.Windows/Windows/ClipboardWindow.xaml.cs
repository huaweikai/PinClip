using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Controls;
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
    private readonly DispatcherTimer _pasteHideTimer;
    private (long Id, bool AutoPaste, string? Text)? _pendingPaste;
    private readonly HashSet<long> _deletingIds = [];
    private ClipCardItem? _editCard;
    private int _editSession;
    private bool _isEditTextReady;
    private Point _dragStartPoint;
    private ClipCardItem? _dragCandidate;
    private bool _dragInProgress;

    private List<ClipCardItem> _rows = [];
    private string _activeFilter = "all";
    private bool _suppressDeactivate;
    private bool _suppressFilterEvents;
    private bool _isImeComposing;
    private bool _hasPlayedEntrance;
    private ClipCardItem? _previewCard;
    private long _previewGeneration;
    private string _previewOriginalText = string.Empty;
    private DevInspectResult? _previewDevInspect;
    private string? _previewActiveTransformId;
    private bool _diffOpen;
    private bool _suppressDiffComboEvents;
    private bool _diffSemanticJson = true;
    private long _diffGeneration;
    private (string Left, string Right, bool Semantic)? _diffInput;
    private List<DiffCandidate> _diffCandidates = [];
    private long _reloadGeneration;
    private enum ResultsState { Loading, Ready, Failed }
    private ResultsState _resultsState = ResultsState.Loading;

    private sealed record DiffCandidate(long Id, string Label, string PreviewContent, bool ContentTruncated)
    {
        public override string ToString() => Label;
    }
    private HashSet<long> _knownIds = [];

    // Every id ever seen, across all filters. An entry that only shows up
    // because the user switched the filter is NOT a new clipboard entry.
    private readonly HashSet<long> _seenIds = [];

    // A reload caused by the user switching the filter / typing a search is not
    // an "arrival" — the items showing up are not new clipboard entries.
    private bool _suppressArrivalCue;
    private readonly WindowAnimator _animator;

    public event Action<string>? TranslateTextRequested;
    public event Action<string, uint, uint, bool>? TranslateImageRequested;
    public event Action<string, uint, uint>? AnnotateImageRequested;
    public event Action<string, double, double, bool>? PinImageRequested;
    public event Action<string, bool>? PinTextRequested;

    public ClipboardWindow(PinClipClient core)
    {
        InitializeComponent();
        Win32Interop.ConfigureCustomChrome(this, Win32Interop.DWMSBT_TRANSIENTWINDOW);
        _core = core;
        _animator = new WindowAnimator(this);

        RefreshFilterLabels();
        FilterSegment.SelectedKey = "all";
        FilterSegment.SelectionChanged += key =>
        {
            if (_suppressFilterEvents) return;
            ApplyFilter(key);
        };

        _searchDebounce = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(80) };
        _searchDebounce.Tick += (_, _) =>
        {
            _searchDebounce.Stop();
            _suppressArrivalCue = true;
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

        _pasteHideTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(120) };
        _pasteHideTimer.Tick += (_, _) =>
        {
            _pasteHideTimer.Stop();
            if (_pendingPaste is not { } pending) return;
            _pendingPaste = null;

            HidePanel();
            _ = Task.Run(() =>
            {
                try
                {
                    if (pending.Text is { } text)
                    {
                        _core.CopyClipboardText(text, pending.AutoPaste);
                    }
                    else
                    {
                        _core.CopyClipboardItem(pending.Id, pending.AutoPaste);
                    }
                }
                catch { /* ignore transient clipboard lock */ }
            });
        };

        _core.ClipboardChanged += OnClipboardChanged;

        ClipListBox.PreviewMouseLeftButtonDown += ClipListBox_PreviewMouseLeftButtonDown;
        ClipListBox.PreviewMouseMove += ClipListBox_PreviewMouseMove;
        TextCompositionManager.AddPreviewTextInputStartHandler(SearchBox, (_, _) => _isImeComposing = true);
        TextCompositionManager.AddPreviewTextInputUpdateHandler(SearchBox, (_, e) => _isImeComposing = !string.IsNullOrEmpty(e.TextComposition.CompositionText));
        TextCompositionManager.AddPreviewTextInputHandler(SearchBox, (_, _) => _isImeComposing = false);
        SearchBox.LostKeyboardFocus += (_, _) => _isImeComposing = false;

        RefreshLocalizedText();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_TRANSIENTWINDOW);
    }

    private void OnClipboardChanged()
    {
        if (IsVisible) ReloadItems();
    }

    protected override void OnClosed(EventArgs e)
    {
        _core.ClipboardChanged -= OnClipboardChanged;
        _animator.CancelPendingHide();
        _searchDebounce.Stop();
        _hideTrimTimer.Stop();
        _idleCleanupTimer.Stop();
        _pasteHideTimer.Stop();
        _pendingPaste = null;
        _reloadGeneration++;
        ClosePreview();
        CloseEdit();
        CloseDiff();
        base.OnClosed(e);
    }

    public void RefreshLocalizedText()
    {
        SearchPlaceholder.Text = L10n.ClipboardSearchField;
        SearchBox.ToolTip = L10n.ClipboardSearchPlaceholder;
        System.Windows.Automation.AutomationProperties.SetName(SearchBox, L10n.ClipboardSearchField);
        System.Windows.Automation.AutomationProperties.SetHelpText(SearchBox, L10n.ClipboardSearchPlaceholder);
        System.Windows.Automation.AutomationProperties.SetName(ClearSearchBtn, L10n.ClipboardClearSearch);
        ClearSearchBtn.ToolTip = L10n.ClipboardClearSearch;
        RefreshFilterLabels();
        UpdateEmptyState();
        HintPaste.Text = L10n.ClipboardFooterPaste;
        HintQuick.Text = L10n.ClipboardFooterQuick;
        HintLook.Text = L10n.ClipboardFooterLook;
        HintTab.Text = L10n.ClipboardFooterFilter;
        PasteStackBtn.Content = L10n.StackPanelBtn;
        PasteStackBtn.ToolTip = L10n.StackEmptyHintWin;
        ClearAllBtn.Content = L10n.ClipboardClearUnpinned;

        PreviewTitleText.Text = L10n.ClipboardPreviewTitle;
        PreviewOpenUrlBtn.Content = L10n.ClipboardTooltipOpenUrl;
        PreviewDiffBtn.Content = L10n.DevDiffAction;
        PreviewDiffBtn.ToolTip = L10n.DevDiffTooltip;
        PreviewQrPinBtn.ToolTip = L10n.DevQrPinTooltip;
        PreviewAnnotateImageBtn.Content = L10n.ClipboardAnnotateImage;
        PreviewPinScreenBtn.Content = L10n.ClipboardTooltipPinScreen;
        PreviewTranslateBtn.Content = L10n.TranslateAction;
        PreviewPasteBtn.Content = L10n.ClipboardPasteEnter;

        DiffTitleText.Text = L10n.DevDiffTitle;
        DiffLeftLabel.Text = L10n.DevDiffLeftLabel;
        DiffRightLabel.Text = L10n.DevDiffRightLabel;
        DiffSwapBtn.ToolTip = L10n.DevDiffSwap;
        DiffPinBtn.Content = L10n.ClipboardPinText;
        DiffCopyBtn.Content = L10n.DevDiffCopy;

        RefreshEditLabels();
        EditNoteLabel.Text = L10n.ClipboardSnippetNoteLabel;
        EditNoteBox.ToolTip = L10n.ClipboardSnippetNotePlaceholder;
        EditHintText.Text = L10n.ClipboardEditHintWin;
        EditCancelBtn.Content = L10n.ClipboardEditCancel;
        EditConfirmBtn.Content = L10n.ClipboardEditConfirm;

        if (IsVisible)
        {
            ReloadItems();
        }
    }

    public void ShowAndFocus()
    {
        _animator.CancelPendingHide();
        _pasteHideTimer.Stop();
        _pendingPaste = null;
        _deletingIds.Clear();
        _hideTrimTimer.Stop();
        _idleCleanupTimer.Stop();
        _suppressDeactivate = true;
        ClosePreview();
        CloseEdit();
        SearchBox.Text = string.Empty;
        _activeFilter = "all";
        _suppressFilterEvents = true;
        FilterSegment.SelectedKey = "all";
        _suppressFilterEvents = false;
        PositionNearCursor();
        InvalidateResults();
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

        AnimateWindowIn();
    }

    /// <summary>Panel entrance: spring from the cursor anchor (motion.normal + bouncy).</summary>
    private void AnimateWindowIn()
    {
        var (_, dpiX, dpiY) = Win32Interop.GetMonitorInfoAtCursor(this);
        var (px, py) = Win32Interop.GetPhysicalCursorPos();
        var anchor = new Point(px / dpiX - Left, py / dpiY - Top);
        _animator.AnimateIn(RootGrid, anchor);
    }

    public void HideAndRestoreFocus()
    {
        HidePanel();
        _core.RestorePreviousApp();
    }

    internal void HideForCapture()
    {
        if (IsVisible) HidePanel(immediately: true);
    }

    private void HidePanel(bool immediately = false)
    {
        _searchDebounce.Stop();
        _pasteHideTimer.Stop();
        _pendingPaste = null;
        _reloadGeneration++;
        ClosePreview();
        CloseEdit();
        CloseDiff();
        if (immediately)
        {
            _animator.CancelPendingHide();
            Hide();
            ScheduleHiddenCleanup();
            return;
        }

        _animator.AnimateOut(RootGrid, ScheduleHiddenCleanup);
    }

    private void ScheduleHiddenCleanup()
    {
        _hideTrimTimer.Stop();
        _hideTrimTimer.Start();
        _idleCleanupTimer.Stop();
        _idleCleanupTimer.Start();
    }

    private void TeardownIdleCache()
    {
        _hideTrimTimer.Stop();
        ClosePreview();
        CloseEdit();
        CloseDiff();
        _rows = [];
        _knownIds.Clear();
        ClipListBox.ItemsSource = null;
        _thumbCache.Clear();
        HudLayer.Teardown();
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
        _searchDebounce.Stop();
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
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"[ClipboardWindow] ListClipboardAsync failed: {ex}");
            if (gen != _reloadGeneration) return;
            _rows = [];
            ClipListBox.ItemsSource = _rows;
            ClosePreview();
            _resultsState = ResultsState.Failed;
            UpdateEmptyState();
            return;
        }

        if (gen != _reloadGeneration) return;

        long prevId = SelectedCard?.Id ?? -1;
        var now = DateTimeOffset.Now;
        var built = new List<ClipCardItem>(rawItems.Count);
        string highlightQuery = queryText ?? string.Empty;
        for (int i = 0; i < rawItems.Count; i++)
        {
            var card = ClipCardItem.Create(rawItems[i], i, now, _thumbCache);
            card.HighlightQuery = highlightQuery;
            built.Add(card);
        }
        _rows = built;
        _resultsState = ResultsState.Ready;
        _knownIds = new HashSet<long>(built.Select(r => r.Id));

        // Only ids we have never seen in ANY filter count as a new clipboard
        // entry. Switching the filter must not fire the arrival cue.
        bool allowArrival = !_suppressArrivalCue;
        _suppressArrivalCue = false;
        ClipCardItem? fresh = allowArrival ? built.FirstOrDefault(r => !_seenIds.Contains(r.Id)) : null;
        _seenIds.UnionWith(_knownIds);

        ClipListBox.ItemsSource = _rows;
        UpdateEmptyState();

        if (_rows.Count > 0)
        {
            int idx = _rows.FindIndex(r => r.Id == prevId);
            ClipListBox.SelectedIndex = idx >= 0 ? idx : 0;
        }

        PlayArrivalAnimations(fresh, built);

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

    // MARK: - Motion


    private void RefreshFilterLabels()
    {
        string selected = FilterSegment.SelectedKey;
        if (string.IsNullOrEmpty(selected)) selected = "all";

        _suppressFilterEvents = true;
        FilterSegment.SetItems([
            new PinSegmentItem("all", L10n.ClipboardFilterAll),
            new PinSegmentItem("text", L10n.ClipboardFilterText),
            new PinSegmentItem("image", L10n.ClipboardFilterImage),
            new PinSegmentItem("file", L10n.ClipboardFilterFile),
            new PinSegmentItem("pinned", L10n.ClipboardFilterPinned),
        ]);
        FilterSegment.SelectedKey = selected;
        _suppressFilterEvents = false;
    }

    private void UpdateEmptyState()
    {
        bool filtered = _activeFilter != "all" || !string.IsNullOrWhiteSpace(SearchBox.Text);
        bool ready = _resultsState == ResultsState.Ready;
        bool showEmpty = _rows.Count == 0;
        bool showMessage = showEmpty && _resultsState != ResultsState.Loading;
        bool showEntrance = showMessage && EmptyStateHost.Visibility != Visibility.Visible;
        ClipListBox.IsEnabled = ready;
        CountPill.Visibility = _resultsState == ResultsState.Loading || (ready && !showEmpty)
            ? Visibility.Visible : Visibility.Collapsed;
        CountBadge.Text = ready ? _rows.Count.ToString() : L10n.ClipboardLoading;
        EmptyStateHost.Visibility = showMessage ? Visibility.Visible : Visibility.Collapsed;
        if (_resultsState == ResultsState.Failed)
        {
            EmptyState.SetContent("\uE783", L10n.ClipboardLoadFailed, L10n.ClipboardLoadFailedHint);
            EmptyStateAction.Content = L10n.ClipboardRetry;
        }
        else if (filtered)
        {
            EmptyState.SetContent("\uE721", L10n.ClipboardNoResult, L10n.ClipboardNoResultHint);
            EmptyStateAction.Content = L10n.ClipboardClearFilters;
        }
        else
        {
            EmptyState.SetContent("\uF0E3", L10n.ClipboardEmpty, L10n.ClipboardEmptyHint);
        }
        EmptyStateAction.Visibility = filtered || _resultsState == ResultsState.Failed
            ? Visibility.Visible : Visibility.Collapsed;
        if (showEntrance) EmptyState.PlayEntrance();
    }

    private void InvalidateResults()
    {
        _reloadGeneration++;
        _resultsState = ResultsState.Loading;
        _pasteHideTimer.Stop();
        _pendingPaste = null;
        if (_previewCard is not null) ClosePreview();
        UpdateEmptyState();
    }

    private void EmptyStateAction_Click(object sender, RoutedEventArgs e)
    {
        if (_resultsState == ResultsState.Failed)
        {
            InvalidateResults();
            ReloadItems();
        }
        else
        {
            SearchBox.Clear();
            FilterSegment.SelectedKey = "all";
        }
        SearchBox.Focus();
    }

    /// <summary>First open: the first rows fade in with a stagger. Later opens stay instant.</summary>
    private void PlayArrivalAnimations(ClipCardItem? fresh, List<ClipCardItem> rows)
    {
        if (rows.Count == 0) return;

        if (!_hasPlayedEntrance)
        {
            _hasPlayedEntrance = true;
            PlayEntranceStagger();
            return;
        }

        if (!IsVisible) return;

        // Only a genuinely new clipboard entry gets the arrival cue — no flicker spam.
        if (fresh is not null) PlayNewItemArrival(fresh);
    }

    private void PlayEntranceStagger()
    {
        if (PinMotion.IsOff) return;

        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            if (!IsVisible) return;

            int count = Math.Min(DesignTokens.Motion.StaggerMax, _rows.Count);
            var pending = new Queue<int>();
            // Hide every staggered row upfront so rows 1..N do not blink visible
            // before their turn arrives.
            for (int i = 0; i < count; i++)
            {
                if (ContainerAt(i) is { } container)
                {
                    container.Opacity = 0.0;
                    if (PinMotion.AllowsTransform)
                    {
                        var (_, translate) = PinMotion.EnsureTransforms(container);
                        translate.Y = 6.0;
                    }
                    pending.Enqueue(i);
                }
            }

            if (pending.Count == 0) return;

            var timer = new DispatcherTimer { Interval = PinMotion.StaggerStep };
            timer.Tick += (_, _) =>
            {
                if (pending.Count == 0)
                {
                    timer.Stop();
                    // Recycling containers can inherit a hidden state from an
                    // interrupted entrance animation — restore every row.
                    ResetStaggeredContainers();
                    return;
                }

                int index = pending.Dequeue();
                if (ContainerAt(index) is not { } container) return;

                PinMotion.SlideIn(container, 0, 6, PinMotion.Normal, PinMotion.Gentle());
            };
            timer.Start();
        });
    }

    private void PlayNewItemArrival(ClipCardItem card)
    {
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            if (!IsVisible) return;
            if (ClipListBox.ItemContainerGenerator.ContainerFromItem(card) is not FrameworkElement container) return;

            PinMotion.SlideIn(container, 0, -14, PinMotion.Normal, PinMotion.Bouncy());

            FlashCardOutline(container, PinMotion.Signature);

            // Safety net: if the container got recycled mid-animation the row
            // must not stay invisible.
            var reset = new DispatcherTimer { Interval = PinMotion.Signature.TimeSpan };
            reset.Tick += (_, _) =>
            {
                reset.Stop();
                ResetStaggeredContainers();
            };
            reset.Start();
        });
    }

    private void FlashCard(ClipCardItem card)
    {
        if (ClipListBox.ItemContainerGenerator.ContainerFromItem(card) is not FrameworkElement container) return;

        FlashCardOutline(container, PinMotion.Fast);
    }

    /// <summary>
    /// One-shot flash on the card's own outline. The card border already is the
    /// selection stroke, so the arrival / paste cue reuses that single line
    /// instead of stacking a second ring on top of it.
    /// </summary>
    private static void FlashCardOutline(FrameworkElement container, Duration duration)
    {
        if (PinMotion.IsOff) return;
        if (PinVisualTree.FindByName(container, "ItemBorder") is not Border cardBorder) return;

        var flash = PinBrushes.AuroraAnimatable();
        cardBorder.BorderBrush = flash;

        var fade = new DoubleAnimation(1.0, 0.0, duration) { FillBehavior = FillBehavior.HoldEnd };
        fade.Completed += (_, _) =>
        {
            // Clear the local override rather than setting a local resource,
            // so the ControlTemplate's IsSelected trigger stays active on this
            // (and any future recycled) container.
            if (ReferenceEquals(cardBorder.BorderBrush, flash))
            {
                cardBorder.ClearValue(Border.BorderBrushProperty);
            }
        };

        flash.BeginAnimation(Brush.OpacityProperty, fade);
    }

    /// <summary>
    /// Restores rows that were left hidden by an interrupted entrance animation.
    /// The virtualizing ListBox recycles containers, so a container that was
    /// faded out can be reused for a different row.
    /// </summary>
    private void ResetStaggeredContainers()
    {
        // The generator's Items collection holds the DATA items, not the
        // containers — walk the realized containers instead.
        for (int i = 0; i < _rows.Count; i++)
        {
            if (ContainerAt(i) is not { } container) continue;
            if (container.Opacity >= 1.0) continue;

            // A row that is still animating is fine; only recover rows that
            // were left hidden by an interrupted entrance animation.
            if (container.HasAnimatedProperties) continue;

            ResetContainerTransform(container);
        }
    }

    private FrameworkElement? ContainerAt(int index)
    {
        if (index < 0 || index >= _rows.Count) return null;
        return ClipListBox.ItemContainerGenerator.ContainerFromIndex(index) as FrameworkElement;
    }

    private static void ResetContainerTransform(FrameworkElement container)
    {
        PinMotion.Stop(container);
        container.Opacity = 1.0;
        var (_, translate) = PinMotion.EnsureTransforms(container);
        translate.X = 0.0;
        translate.Y = 0.0;
    }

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
        if (card is null || _resultsState != ResultsState.Ready) return;

        long id = card.Id;
        if (PinMotion.IsOff)
        {
            _pasteHideTimer.Stop();
            _pendingPaste = null;
            HidePanel();
            _ = Task.Run(() =>
            {
                try { _core.CopyClipboardItem(id, autoPaste); }
                catch { /* ignore transient clipboard lock */ }
            });
            return;
        }

        // 120ms highlight flash first, then collapse + paste so restoring the
        // previous app's focus does not cut off the highlight via Deactivated.
        FlashCard(card);
        _pendingPaste = (id, autoPaste, null);
        _pasteHideTimer.Stop();
        _pasteHideTimer.Start();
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

    private void AnnotateImageCard(ClipCardItem? card)
    {
        if (card is null || !card.IsImage) return;
        var path = card.BestImagePath;
        if (string.IsNullOrWhiteSpace(path)) return;
        ClosePreview();
        HidePanel();
        AnnotateImageRequested?.Invoke(path, card.Item.ImageWidth ?? 0, card.Item.ImageHeight ?? 0);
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
        PreviewDiffBtn.Content = L10n.DevDiffAction;
        PreviewDiffBtn.ToolTip = L10n.DevDiffTooltip;
        PreviewDiffBtn.Visibility = card.IsImage ? Visibility.Collapsed : Visibility.Visible;
        PreviewQrPinBtn.ToolTip = L10n.DevQrPinTooltip;
        PreviewQrPinBtn.IsEnabled = !card.Item.ContentTruncated;
        PreviewQrPinBtn.Visibility = card.IsImage ? Visibility.Collapsed : Visibility.Visible;
        PreviewAnnotateImageBtn.Content = L10n.ClipboardAnnotateImage;
        PreviewAnnotateImageBtn.Visibility = card.AnnotateImageVisibility;
        PreviewPinScreenBtn.Content = L10n.ClipboardPinText;
        PreviewPinScreenBtn.Visibility = card.IsImage ? card.PinToScreenVisibility : Visibility.Visible;
        PreviewCopyBtn.Content = L10n.CommonCopy;
        PreviewCopyBtn.Visibility = card.IsImage ? Visibility.Collapsed : Visibility.Visible;
        PreviewTranslateBtn.Visibility = (!card.IsImage || !string.IsNullOrEmpty(card.BestImagePath))
            ? Visibility.Visible
            : Visibility.Collapsed;

        _previewOriginalText = string.Empty;
        _previewDevInspect = null;
        _previewActiveTransformId = null;
        ClearPreviewDevTools();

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
            _previewOriginalText = card.Item.Content;
            PreviewContentTextBox.Text = _previewOriginalText;

            long id = card.Id;
            bool truncated = card.Item.ContentTruncated;
            string initialText = _previewOriginalText;
            _ = Task.Run(async () =>
            {
                string fullText = truncated ? await _core.GetClipboardContentAsync(id) : initialText;
                DevInspectResult inspect;
                try
                {
                    inspect = await _core.DevInspectTextAsync(fullText);
                }
                catch
                {
                    inspect = new DevInspectResult();
                }
                return (fullText, inspect);
            }).ContinueWith(t =>
            {
                if (!t.IsCompletedSuccessfully)
                {
                    Dispatcher.BeginInvoke(() =>
                    {
                        if (_previewGeneration == gen)
                            HudLayer.Show(L10n.DevTextUnavailable, "\uE783");
                    });
                    return;
                }
                var (fullText, inspect) = t.Result;
                Dispatcher.BeginInvoke(() =>
                {
                    if (_previewGeneration != gen || _previewCard?.Id != id) return;
                    _previewOriginalText = fullText;
                    PreviewQrPinBtn.IsEnabled = true;
                    _previewDevInspect = inspect;
                    RenderPreviewDevTools(inspect);
                    ApplyPreviewTextState();
                });
            }, TaskScheduler.Default);
        }

        QuickLookOverlay.Visibility = Visibility.Visible;
        if (IsVisible && !QuickLookOverlay.IsKeyboardFocusWithin) PreviewPasteBtn.Focus();
    }

    private void ClosePreview()
    {
        bool restoreSearchFocus = QuickLookOverlay.IsKeyboardFocusWithin;
        _previewGeneration++;
        _previewCard = null;
        _previewOriginalText = string.Empty;
        _previewDevInspect = null;
        _previewActiveTransformId = null;
        ClearPreviewDevTools();
        PreviewFullImage.Source = null;
        PreviewContentTextBox.Text = string.Empty;
        QuickLookOverlay.Visibility = Visibility.Collapsed;
        if (restoreSearchFocus && IsActive) SearchBox.Focus();
    }

    private void ClearPreviewDevTools()
    {
        PreviewDevInsightsPanel.Children.Clear();
        PreviewDevInsightsPanel.Visibility = Visibility.Collapsed;
        PreviewDevTransformsPanel.Children.Clear();
        PreviewDevTransformsScroll.Visibility = Visibility.Collapsed;
    }

    private string GetActivePreviewText()
    {
        if (_previewActiveTransformId is { } id && _previewDevInspect is not null)
        {
            var found = _previewDevInspect.Transforms.FirstOrDefault(t => t.Id == id);
            if (found is not null) return found.Output;
        }
        return _previewOriginalText;
    }

    private void ApplyPreviewTextState()
    {
        if (_previewCard is null || _previewCard.IsImage) return;
        string display = GetActivePreviewText();
        bool useMono = _previewActiveTransformId is not null || _previewCard.IsMonoText;
        PreviewContentTextBox.FontFamily = (System.Windows.Media.FontFamily)FindResource(
            useMono ? "PinMonoFont" : "PinUiFont");
        PreviewContentTextBox.FontSize = useMono ? 12.5 : 13.5;
        PreviewContentTextBox.Text = display;
        int charCount = _previewActiveTransformId is null ? _previewCard.CharCount : display.Length;
        PreviewMetaText.Text = $"{charCount} {L10n.ClipboardUnitChars}";
        UpdateTransformChipSelection();
    }

    private void RenderPreviewDevTools(DevInspectResult inspect)
    {
        ClearPreviewDevTools();

        if (inspect.Insights.Count > 0)
        {
            var monoFont = TryFindResource("PinMonoFont") as System.Windows.Media.FontFamily;
            foreach (var insight in inspect.Insights.Take(2))
            {
                var rowBorder = new Border
                {
                    CornerRadius = new CornerRadius(8),
                    Padding = new Thickness(8, 5, 8, 5),
                    Margin = new Thickness(0, 0, 0, 5),
                    BorderThickness = new Thickness(1),
                };
                rowBorder.SetResourceReference(Border.BackgroundProperty, "PinCardBrush");
                rowBorder.SetResourceReference(Border.BorderBrushProperty, "PinBorderBrush");

                var dock = new DockPanel();
                var badgeBorder = new Border
                {
                    CornerRadius = new CornerRadius(4),
                    Padding = new Thickness(6, 2, 6, 2),
                    Margin = new Thickness(0, 0, 8, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                };
                DockPanel.SetDock(badgeBorder, Dock.Left);

                var badgeText = new TextBlock
                {
                    Text = FormatInsightLabel(insight),
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                };
                if (insight.Status == "expired")
                {
                    badgeBorder.SetResourceReference(Border.BackgroundProperty, "PinDangerSoftBrush");
                    badgeText.SetResourceReference(TextBlock.ForegroundProperty, "PinDangerBrush");
                }
                else if (insight.Status == "valid")
                {
                    badgeBorder.SetResourceReference(Border.BackgroundProperty, "PinSuccessSoftBrush");
                    badgeText.SetResourceReference(TextBlock.ForegroundProperty, "PinSuccessBrush");
                }
                else
                {
                    badgeBorder.SetResourceReference(Border.BackgroundProperty, "PinAccentSoftBrush");
                    badgeText.SetResourceReference(TextBlock.ForegroundProperty, "PinAccentBrush");
                }
                badgeBorder.Child = badgeText;
                dock.Children.Add(badgeBorder);

                var valueText = new TextBox
                {
                    Text = insight.Value,
                    IsReadOnly = true,
                    BorderThickness = new Thickness(0),
                    Background = System.Windows.Media.Brushes.Transparent,
                    FontSize = 11.5,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                if (monoFont is not null) valueText.FontFamily = monoFont;
                valueText.SetResourceReference(TextBox.ForegroundProperty, "PinTextPrimaryBrush");
                dock.Children.Add(valueText);

                rowBorder.Child = dock;
                PreviewDevInsightsPanel.Children.Add(rowBorder);
            }
            PreviewDevInsightsPanel.Visibility = Visibility.Visible;
        }

        if (inspect.Transforms.Count > 0)
        {
            PreviewDevTransformsPanel.Children.Add(CreateTransformChip(null, L10n.DevTfOriginal));
            foreach (var tf in inspect.Transforms)
            {
                PreviewDevTransformsPanel.Children.Add(CreateTransformChip(tf.Id, FormatTransformLabel(tf.Id)));
            }
            PreviewDevTransformsScroll.Visibility = Visibility.Visible;
            UpdateTransformChipSelection();
        }
    }

    private System.Windows.Controls.Button CreateTransformChip(string? transformId, string label)
    {
        var btn = new System.Windows.Controls.Button
        {
            Content = label,
            Tag = transformId,
            FontSize = 11,
            Padding = new Thickness(9, 3, 9, 3),
            Margin = new Thickness(0, 0, 6, 0),
            Cursor = System.Windows.Input.Cursors.Hand,
        };
        if (TryFindResource("SecondaryButtonStyle") is Style s) btn.Style = s;
        btn.Click += (_, _) =>
        {
            _previewActiveTransformId = transformId is null
                ? null
                : (_previewActiveTransformId == transformId ? null : transformId);
            ApplyPreviewTextState();
        };
        return btn;
    }

    private void UpdateTransformChipSelection()
    {
        foreach (var child in PreviewDevTransformsPanel.Children)
        {
            if (child is not System.Windows.Controls.Button btn) continue;
            string? id = btn.Tag as string;
            bool selected = id == _previewActiveTransformId;
            if (selected)
            {
                btn.SetResourceReference(System.Windows.Controls.Control.BorderBrushProperty, "PinAccentBrush");
                btn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "PinAccentBrush");
            }
            else
            {
                btn.ClearValue(System.Windows.Controls.Control.BorderBrushProperty);
                btn.ClearValue(System.Windows.Controls.Control.ForegroundProperty);
            }
        }
    }

    private static string FormatInsightLabel(DevInsight insight) => insight.LabelKey switch
    {
        "jwt" => insight.Status switch
        {
            "expired" => $"{L10n.DevInsightJwt} · {L10n.DevInsightJwtExpired}",
            "valid" => $"{L10n.DevInsightJwt} · {L10n.DevInsightJwtValid}",
            _ => L10n.DevInsightJwt,
        },
        "timestamp" => L10n.DevInsightTimestamp,
        "datetime" => L10n.DevInsightDatetime,
        "json_escaped" => L10n.DevInsightJsonEscaped,
        "url_query" => L10n.DevInsightUrlQuery,
        "url_decoded" => L10n.DevInsightUrlDecoded,
        "base64" => L10n.DevInsightBase64,
        "curl" => L10n.DevInsightCurl,
        "cron" => L10n.DevInsightCron,
        _ => insight.LabelKey,
    };

    private static string FormatTransformLabel(string id) => id switch
    {
        "jwt_decode" => L10n.DevTfJwtDecode,
        "curl_summary" => L10n.DevTfCurlSummary,
        "curl_redact" => L10n.DevTfCurlRedact,
        "cron_schedule" => L10n.DevTfCronSchedule,
        "timestamp_local" => L10n.DevTfTimestampLocal,
        "timestamp_utc" => L10n.DevTfTimestampUtc,
        "datetime_unix_s" => L10n.DevTfDatetimeUnixS,
        "datetime_unix_ms" => L10n.DevTfDatetimeUnixMs,
        "json_pretty" => L10n.DevTfJsonPretty,
        "json_minify" => L10n.DevTfJsonMinify,
        "json_unescape" => L10n.DevTfJsonUnescape,
        "url_decode" => L10n.DevTfUrlDecode,
        "url_encode" => L10n.DevTfUrlEncode,
        "url_query_json" => L10n.DevTfUrlQueryJson,
        "base64_decode" => L10n.DevTfBase64Decode,
        "base64_encode" => L10n.DevTfBase64Encode,
        "redact_secrets" => L10n.DevTfRedactSecrets,
        "single_line" => L10n.DevTfSingleLine,
        "case_camel" => L10n.DevTfCaseCamel,
        "case_snake" => L10n.DevTfCaseSnake,
        "case_pascal" => L10n.DevTfCasePascal,
        "case_kebab" => L10n.DevTfCaseKebab,
        "case_upper_snake" => L10n.DevTfCaseUpperSnake,
        _ => id,
    };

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

    private void CardAnnotateImage_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        AnnotateImageCard(CardFromSender(sender));
    }

    private void CardTranslate_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        TranslateCard(CardFromSender(sender));
    }

    private void CardEdit_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (CardFromSender(sender) is { } card)
        {
            ClipListBox.SelectedItem = card;
            BeginEdit(card);
        }
    }

    // MARK: - Edit & Paste Overlay

    private void BeginEdit(ClipCardItem? card)
    {
        if (card is null) return;
        ClosePreview();
        _editCard = card;
        int session = ++_editSession;
        bool allowText = !card.IsImage && !card.IsFile;
        EditCard.VerticalAlignment = allowText ? VerticalAlignment.Stretch : VerticalAlignment.Center;
        EditNoteBox.Text = card.Item.Note ?? string.Empty;
        _isEditTextReady = allowText && !card.Item.ContentTruncated;
        EditNoteBox.IsUndoEnabled = true;
        EditTextBox.IsUndoEnabled = true;
        EditTextBox.IsReadOnly = !_isEditTextReady;
        EditConfirmBtn.IsEnabled = _isEditTextReady;
        RefreshEditLabels();
        EditPlaceholderHintText.Visibility = allowText ? Visibility.Visible : Visibility.Collapsed;
        EditTextBox.Visibility = allowText ? Visibility.Visible : Visibility.Collapsed;
        EditConfirmBtn.Visibility = allowText ? Visibility.Visible : Visibility.Collapsed;
        EditHintText.Visibility = allowText ? Visibility.Visible : Visibility.Collapsed;

        EditTextBox.FontFamily = (System.Windows.Media.FontFamily)FindResource(
            card.IsMonoText ? "PinMonoFont" : "PinUiFont");
        EditTextBox.FontSize = card.IsMonoText ? 12.5 : 13.5;
        EditTextBox.Text = (!allowText || card.Item.ContentTruncated) ? string.Empty : card.Item.Content;
        EditOverlay.Visibility = Visibility.Visible;
        if (allowText)
        {
            EditTextBox.Focus();
            Keyboard.Focus(EditTextBox);
            EditTextBox.CaretIndex = EditTextBox.Text.Length;
        }
        else
        {
            EditNoteBox.Focus();
            Keyboard.Focus(EditNoteBox);
            EditNoteBox.CaretIndex = EditNoteBox.Text.Length;
        }

        if (allowText && card.Item.ContentTruncated)
        {
            EditPlaceholderHintText.Text = L10n.ClipboardSnippetContentLoading;
            _ = LoadEditContentAsync(card.Id, session);
        }
    }

    private async Task LoadEditContentAsync(long id, int session)
    {
        string full;
        try { full = await _core.GetClipboardContentAsync(id); }
        catch
        {
            if (_editCard is not null && _editSession == session)
                EditPlaceholderHintText.Text = L10n.ClipboardSnippetContentUnavailable;
            return;
        }

        if (_editCard is null || _editSession != session) return;
        EditTextBox.Text = full;
        EditTextBox.CaretIndex = full.Length;
        _isEditTextReady = true;
        EditTextBox.IsReadOnly = false;
        EditConfirmBtn.IsEnabled = true;
        RefreshEditLabels();
    }

    private void RefreshEditLabels()
    {
        bool noteOnly = _editCard is { IsImage: true } or { IsFile: true };
        EditTitleText.Text = noteOnly ? L10n.ClipboardSnippetNoteTitle : L10n.ClipboardEditTitle;
        EditDescText.Text = noteOnly ? L10n.ClipboardSnippetNoteDescription : L10n.ClipboardEditDesc;
        if (_isEditTextReady) EditPlaceholderHintText.Text = L10n.ClipboardSnippetPlaceholderHint;
        EditSaveSnippetBtn.Content = _isEditTextReady ? L10n.ClipboardSnippetSave : L10n.ClipboardSnippetSaveNote;
    }

    private void EditSaveSnippetBtn_Click(object sender, RoutedEventArgs e) => SaveSnippetEdit();

    private void SaveSnippetEdit()
    {
        if (_editCard is null) return;
        long id = _editCard.Id;
        string note = EditNoteBox.Text;
        string? content = _isEditTextReady ? EditTextBox.Text : null;
        try
        {
            _core.UpdateClipboardSnippet(id, note, content);
            CloseEdit();
            SearchBox.Focus();
            ReloadItems();
            HudLayer.Show(L10n.ClipboardSnippetSaved, "\uE73E");
        }
        catch (Exception ex)
        {
            HudLayer.Show(ex.Message, "\uE783");
        }
    }

    private void ConfirmEdit()
    {
        if (_editCard is null || !_isEditTextReady) return;
        string text = EditTextBox.Text;
        if (text.Length == 0) return;
        CloseEdit();

        if (PinMotion.IsOff)
        {
            HidePanel();
            _ = Task.Run(() =>
            {
                try { _core.CopyClipboardText(text, autoPaste: true); }
                catch { /* ignore transient clipboard lock */ }
            });
            return;
        }

        _pendingPaste = (-1, true, text);
        _pasteHideTimer.Stop();
        _pasteHideTimer.Start();
    }

    private void CloseEdit()
    {
        if (_editCard is null && EditOverlay.Visibility != Visibility.Visible) return;
        _editCard = null;
        _isEditTextReady = false;
        EditNoteBox.IsUndoEnabled = false;
        EditTextBox.IsUndoEnabled = false;
        EditNoteBox.Clear();
        EditTextBox.Clear();
        EditOverlay.Visibility = Visibility.Collapsed;
    }

    private void EditBackdrop_MouseDown(object sender, MouseButtonEventArgs e)
    {
        CloseEdit();
        SearchBox.Focus();
    }

    private void EditCancelBtn_Click(object sender, RoutedEventArgs e)
    {
        CloseEdit();
        SearchBox.Focus();
    }

    private void EditConfirmBtn_Click(object sender, RoutedEventArgs e) => ConfirmEdit();

    private void CardTogglePin_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (CardFromSender(sender) is not { } card) return;

        // Star bounce (motion.normal + bouncy).
        if (sender is FrameworkElement button)
        {
            PinMotion.Pop(button, 1.24, PinMotion.Normal, PinMotion.Bouncy());
        }

        bool wasPinned = card.IsPinned;
        _core.ToggleClipboardPin(card.Id);
        ReloadItems();
        HudLayer.Show(wasPinned ? L10n.ClipboardUnpinned : L10n.ClipboardPinned, "\uE718");
    }

    private void CardDelete_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (CardFromSender(sender) is { } card) AnimateDelete(card);
    }

    // MARK: - Drag Out (file for images, plain text for text cards)

    private void ClipListBox_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        _dragCandidate = null;
        if (e.OriginalSource is DependencyObject src && FindAncestor<Button>(src) is not null) return;
        _dragStartPoint = e.GetPosition(this);
        _dragCandidate = (e.OriginalSource as FrameworkElement)?.DataContext as ClipCardItem;
    }

    private void ClipListBox_PreviewMouseMove(object sender, MouseEventArgs e)
    {
        if (_dragCandidate is not { } card || e.LeftButton != MouseButtonState.Pressed) return;
        if (_editCard is not null || _previewCard is not null) return;

        var pos = e.GetPosition(this);
        if (Math.Abs(pos.X - _dragStartPoint.X) < SystemParameters.MinimumHorizontalDragDistance
            && Math.Abs(pos.Y - _dragStartPoint.Y) < SystemParameters.MinimumVerticalDragDistance)
        {
            return;
        }

        _dragCandidate = null;
        if (_dragInProgress) return;
        _dragInProgress = true;
        try
        {
            DataObject data = new();
            if (card.IsImage)
            {
                var path = card.BestImagePath;
                if (string.IsNullOrWhiteSpace(path)) return;
                data.SetFileDropList(new System.Collections.Specialized.StringCollection { path });
            }
            else if (card.IsFile)
            {
                var paths = card.Item.FilePaths?.ToArray();
                if (paths is null || paths.Length == 0) return;
                var files = new System.Collections.Specialized.StringCollection();
                files.AddRange(paths);
                data.SetFileDropList(files);
            }
            else
            {
                string text = card.Item.Content;
                if (card.Item.ContentTruncated)
                {
                    try { text = _core.GetClipboardContent(card.Id); } catch { /* keep preview */ }
                }
                if (string.IsNullOrEmpty(text)) return;
                data.SetText(text);
            }
            DragDrop.DoDragDrop(ClipListBox, data, DragDropEffects.Copy);
        }
        finally
        {
            _dragInProgress = false;
        }
    }

    /// <summary>Fade + slide left, then really delete the item.</summary>
    private void AnimateDelete(ClipCardItem card)
    {
        if (!_deletingIds.Add(card.Id)) return;

        if (ClipListBox.ItemContainerGenerator.ContainerFromItem(card) is not FrameworkElement container)
        {
            CommitDelete(card);
            return;
        }

        PinMotion.SlideOut(container, -28, 0, PinMotion.Fast, PinMotion.Exit(), () =>
        {
            ResetContainerTransform(container);
            CommitDelete(card);
        });
    }

    private void CommitDelete(ClipCardItem card)
    {
        _deletingIds.Remove(card.Id);
        _core.DeleteClipboardItem(card.Id);
        ReloadItems();
        HudLayer.Show(L10n.ClipboardDeleted, "\uE74D");
    }

    // MARK: - Quick Look Button Handlers

    private void QuickLookBackdrop_MouseDown(object sender, MouseButtonEventArgs e) => ClosePreview();
    private void ClosePreviewBtn_Click(object sender, RoutedEventArgs e) => ClosePreview();
    private void PreviewOpenUrlBtn_Click(object sender, RoutedEventArgs e) => OpenCardUrl(_previewCard);

    private void PreviewDiffBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_previewCard is null || _previewCard.IsImage) return;
        var card = _previewCard;
        ClosePreview();
        OpenDiffForCard(card);
    }

    private async void PreviewQrPinBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_previewCard is null || _previewCard.IsImage || !PreviewQrPinBtn.IsEnabled) return;
        string text = GetActivePreviewText();
        if (string.IsNullOrWhiteSpace(text)) return;

        long generation = _previewGeneration;
        PreviewQrPinBtn.IsEnabled = false;
        try
        {
            var generated = await _core.DevGenerateQrPngAsync(text, size: 340);
            if (generation != _previewGeneration || PinImageRequested is null)
            {
                File.Delete(generated.PngPath);
                return;
            }
            HidePanel();
            PinImageRequested.Invoke(generated.PngPath, 240, 240, true);
        }
        catch (Exception ex)
        {
            if (generation == _previewGeneration)
                HudLayer.Show(ex.Message == "qr_too_long" ? L10n.DevQrTooLong : L10n.DevQrFailed, "\uE783");
        }
        finally
        {
            if (generation == _previewGeneration) PreviewQrPinBtn.IsEnabled = true;
        }
    }

    // MARK: - Text Diff Overlay (Unified + Inline + Semantic JSON)

    private void OpenDiffForCard(ClipCardItem? anchor)
    {
        var textCards = _rows.Where(r => !r.IsImage).ToList();
        if (textCards.Count < 2)
        {
            HudLayer.Show(L10n.DevDiffNeedTwo, "\uE946");
            return;
        }

        int anchorIdx = anchor is not null
            ? textCards.FindIndex(r => r.Id == anchor.Id)
            : 0;
        if (anchorIdx < 0)
        {
            HudLayer.Show(L10n.DevTextUnavailable, "\uE783");
            return;
        }

        // Default pair: compare older (anchorIdx + 1) as Base against newer (anchorIdx) as Compare,
        // or if anchor is the oldest item, compare (anchorIdx - 1) against anchorIdx.
        int leftIdx = anchorIdx + 1 < textCards.Count ? anchorIdx + 1 : anchorIdx - 1;
        int rightIdx = anchorIdx;

        _diffCandidates = textCards
            .Select((c, idx) =>
            {
                var snippet = c.PreviewText.Replace("\r\n", " ").Replace('\n', ' ').Trim();
                if (snippet.Length > 34) snippet = snippet[..34] + "…";
                return new DiffCandidate(c.Id, $"#{idx + 1} · {snippet}", c.Item.Content, c.Item.ContentTruncated);
            })
            .ToList();

        _suppressDiffComboEvents = true;
        DiffLeftCombo.ItemsSource = _diffCandidates;
        DiffRightCombo.ItemsSource = _diffCandidates;
        DiffLeftCombo.SelectedIndex = leftIdx;
        DiffRightCombo.SelectedIndex = rightIdx;
        _suppressDiffComboEvents = false;

        _diffSemanticJson = true;
        _diffOpen = true;
        DiffTitleText.Text = L10n.DevDiffTitle;
        DiffLeftLabel.Text = L10n.DevDiffLeftLabel;
        DiffRightLabel.Text = L10n.DevDiffRightLabel;
        DiffSwapBtn.ToolTip = L10n.DevDiffSwap;
        DiffPinBtn.Content = L10n.ClipboardPinText;
        DiffCopyBtn.Content = L10n.DevDiffCopy;
        DiffOverlay.Visibility = Visibility.Visible;
        DiffContentBox.Focus();

        RunDiffAsync();
    }

    private void CloseDiff()
    {
        _diffGeneration++;
        _diffOpen = false;
        _diffInput = null;
        DiffPinBtn.IsEnabled = DiffCopyBtn.IsEnabled = false;
        _diffCandidates = [];
        _suppressDiffComboEvents = true;
        DiffLeftCombo.ItemsSource = null;
        DiffRightCombo.ItemsSource = null;
        _suppressDiffComboEvents = false;
        DiffContentBox.Document = new FlowDocument();
        DiffSemanticBtn.Visibility = Visibility.Collapsed;
        DiffOverlay.Visibility = Visibility.Collapsed;
    }

    private void DiffBackdrop_MouseDown(object sender, MouseButtonEventArgs e) { CloseDiff(); SearchBox.Focus(); }
    private void CloseDiffBtn_Click(object sender, RoutedEventArgs e) { CloseDiff(); SearchBox.Focus(); }

    private void DiffTargetCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressDiffComboEvents || !_diffOpen) return;
        RunDiffAsync();
    }

    private void DiffSwapBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!_diffOpen) return;
        int l = DiffLeftCombo.SelectedIndex;
        int r = DiffRightCombo.SelectedIndex;
        if (l < 0 || r < 0) return;
        _suppressDiffComboEvents = true;
        DiffLeftCombo.SelectedIndex = r;
        DiffRightCombo.SelectedIndex = l;
        _suppressDiffComboEvents = false;
        RunDiffAsync();
    }

    private void DiffSemanticBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!_diffOpen) return;
        _diffSemanticJson = !_diffSemanticJson;
        RunDiffAsync();
    }

    private async void DiffCopyBtn_Click(object sender, RoutedEventArgs e) => await ExportDiffAsync(pin: false);
    private async void DiffPinBtn_Click(object sender, RoutedEventArgs e) => await ExportDiffAsync(pin: true);

    private async Task ExportDiffAsync(bool pin)
    {
        if (_diffInput is not { } input) return;
        long gen = _diffGeneration;
        DiffPinBtn.IsEnabled = DiffCopyBtn.IsEnabled = false;
        try
        {
            var patch = await _core.DevDiffPatchAsync(input.Left, input.Right, input.Semantic);
            if (gen != _diffGeneration) return;
            if (pin)
            {
                HidePanel();
                PinTextRequested?.Invoke(patch, true);
                return;
            }

            await Task.Run(() => _core.CopyClipboardText(patch, autoPaste: false));
            if (gen == _diffGeneration) HudLayer.Show(L10n.DevDiffCopied, "\uE73E");
        }
        catch (Exception)
        {
            if (gen == _diffGeneration)
                HudLayer.Show(pin ? L10n.DevDiffFailed : L10n.PinToastCopyFailed, "\uE783");
        }
        finally
        {
            if (gen == _diffGeneration) DiffPinBtn.IsEnabled = DiffCopyBtn.IsEnabled = true;
        }
    }

    private async void RunDiffAsync()
    {
        long gen = ++_diffGeneration;
        _diffInput = null;
        DiffPinBtn.IsEnabled = DiffCopyBtn.IsEnabled = false;
        DiffSemanticBtn.Visibility = Visibility.Collapsed;
        DiffStatsText.Text = L10n.DevDiffLoading;
        DiffStatsPill.SetResourceReference(Border.BackgroundProperty, "PinKeycapBrush");
        DiffStatsText.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");
        DiffFooterMetaText.Text = string.Empty;
        DiffPartialNotice.Visibility = Visibility.Collapsed;
        DiffContentBox.Document = new FlowDocument();
        if (DiffLeftCombo.SelectedItem is not DiffCandidate leftCand
            || DiffRightCombo.SelectedItem is not DiffCandidate rightCand) return;

        bool semantic = _diffSemanticJson;
        try
        {
            string left = leftCand.ContentTruncated
                ? await _core.GetClipboardContentAsync(leftCand.Id) : leftCand.PreviewContent;
            if (gen != _diffGeneration) return;
            string right = rightCand.ContentTruncated
                ? await _core.GetClipboardContentAsync(rightCand.Id) : rightCand.PreviewContent;
            if (gen != _diffGeneration) return;
            var result = await _core.DevDiffTextAsync(left, right, semantic);
            if (gen != _diffGeneration) return;
            RenderDiffResult(result);
            _diffInput = (left, right, semantic);
            DiffPinBtn.IsEnabled = DiffCopyBtn.IsEnabled = true;
        }
        catch (Exception ex)
        {
            if (gen != _diffGeneration) return;
            DiffStatsText.Text = string.Empty;
            HudLayer.Show(ex.Message == "diff_limit" ? L10n.DevDiffLimit : L10n.DevDiffFailed, "\uE783");
        }
    }

    private void RenderDiffResult(TextDiffResult res)
    {
        if (res.Identical)
        {
            DiffStatsText.Text = L10n.DevDiffIdentical;
            DiffStatsPill.SetResourceReference(Border.BackgroundProperty, "PinSuccessSoftBrush");
            DiffStatsText.SetResourceReference(TextBlock.ForegroundProperty, "PinSuccessBrush");
        }
        else
        {
            DiffStatsText.Text = $"+{res.AddedLines}  -{res.RemovedLines}";
            DiffStatsPill.SetResourceReference(Border.BackgroundProperty, "PinKeycapBrush");
            DiffStatsText.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");
        }

        if (res.CanSemanticJson)
        {
            DiffSemanticBtn.Visibility = Visibility.Visible;
            DiffSemanticBtn.Content = res.SemanticJsonApplied
                ? L10n.DevDiffSemanticJson
                : L10n.DevDiffRawText;
            if (res.SemanticJsonApplied)
            {
                DiffSemanticBtn.SetResourceReference(System.Windows.Controls.Control.BorderBrushProperty, "PinAccentBrush");
                DiffSemanticBtn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "PinAccentBrush");
            }
            else
            {
                DiffSemanticBtn.ClearValue(System.Windows.Controls.Control.BorderBrushProperty);
                DiffSemanticBtn.ClearValue(System.Windows.Controls.Control.ForegroundProperty);
            }
        }
        else
        {
            DiffSemanticBtn.Visibility = Visibility.Collapsed;
        }

        var count = res.AddedLines + res.RemovedLines + res.UnchangedLines;
        DiffFooterMetaText.Text = $"{count} {L10n.DevDiffLines} · Esc";
        DiffPartialNotice.Visibility = res.Truncated ? Visibility.Visible : Visibility.Collapsed;
        DiffPartialNotice.Text = L10n.DevDiffPartial;

        Brush BrushFor(string key) => (Brush)FindResource(key);
        var addedLineBg = BrushFor("PinDiffAddedBrush");
        var addedInlineBg = BrushFor("PinDiffInsertBrush");
        var removedLineBg = BrushFor("PinDiffRemovedBrush");
        var removedInlineBg = BrushFor("PinDiffDeleteBrush");
        var addedGutterFg = BrushFor("PinDiffPositiveBrush");
        var removedGutterFg = BrushFor("PinDiffNegativeBrush");
        var mutedFg = BrushFor("PinTextTertiaryBrush");

        var doc = new FlowDocument
        {
            PagePadding = new Thickness(DesignTokens.Space.S1),
            PageWidth = 2400,
        };

        foreach (var line in res.Lines)
        {
            var para = new Paragraph
            {
                Margin = new Thickness(0),
                LineHeight = DesignTokens.TypeScale.MonoSize + DesignTokens.Space.S1,
            };
            bool isAdded = line.Kind == "added";
            bool isRemoved = line.Kind == "removed";
            if (isAdded) para.Background = addedLineBg;
            else if (isRemoved) para.Background = removedLineBg;

            string lNum = line.LeftLine.HasValue ? line.LeftLine.Value.ToString().PadLeft(3) : "   ";
            string rNum = line.RightLine.HasValue ? line.RightLine.Value.ToString().PadLeft(3) : "   ";
            para.Inlines.Add(new Run($"{lNum} {rNum} ") { Foreground = mutedFg });

            string marker = isAdded ? "+ " : isRemoved ? "- " : "  ";
            var markerRun = new Run(marker)
            {
                FontWeight = FontWeights.Bold,
                Foreground = isAdded ? addedGutterFg : isRemoved ? removedGutterFg : mutedFg,
            };
            para.Inlines.Add(markerRun);

            if (line.Spans.Count > 0)
            {
                foreach (var span in line.Spans)
                {
                    var run = new Run(span.Text);
                    if (span.Changed)
                    {
                        run.Background = isAdded ? addedInlineBg : removedInlineBg;
                    }
                    para.Inlines.Add(run);
                }
            }
            else if (!string.IsNullOrEmpty(line.Text))
            {
                para.Inlines.Add(new Run(line.Text));
            }

            doc.Blocks.Add(para);
        }

        DiffContentBox.Document = doc;
        DiffContentBox.ScrollToHome();
    }


    private void PreviewAnnotateImageBtn_Click(object sender, RoutedEventArgs e) => AnnotateImageCard(_previewCard);

    private void PreviewPinScreenBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_previewCard is null) return;
        if (_previewCard.IsImage)
        {
            PinCardToScreen(_previewCard);
            return;
        }
        string text = GetActivePreviewText();
        if (string.IsNullOrWhiteSpace(text)) return;
        bool isCode = _previewActiveTransformId is not null || _previewCard.IsMonoText;
        ClosePreview();
        HidePanel();
        PinTextRequested?.Invoke(text, isCode);
    }
    private void PreviewTranslateBtn_Click(object sender, RoutedEventArgs e) => TranslateCard(_previewCard);

    private void PreviewCopyBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_previewCard is null || _previewCard.IsImage) return;
        string text = GetActivePreviewText();
        if (string.IsNullOrEmpty(text)) return;
        _ = Task.Run(() =>
        {
            try { _core.CopyClipboardText(text, autoPaste: false); }
            catch { /* ignore transient clipboard lock */ }
        });
        HudLayer.Show(_previewActiveTransformId is null ? L10n.ClipboardCopied : L10n.DevTransformedCopied, "\uE73E");
    }

    private void PreviewPasteBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_resultsState != ResultsState.Ready || _previewCard is null) return;
        if (_previewActiveTransformId is not null)
        {
            string text = GetActivePreviewText();
            if (string.IsNullOrEmpty(text)) return;
            ClosePreview();
            if (PinMotion.IsOff)
            {
                HidePanel();
                _ = Task.Run(() =>
                {
                    try { _core.CopyClipboardText(text, autoPaste: true); }
                    catch { /* ignore transient clipboard lock */ }
                });
                return;
            }
            _pendingPaste = (-1, true, text);
            _pasteHideTimer.Stop();
            _pasteHideTimer.Start();
            return;
        }
        PasteCard(_previewCard, autoPaste: true);
    }

    // MARK: - Keyboard Navigation

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_diffOpen)
        {
            if (!DiffOverlay.IsKeyboardFocusWithin) DiffContentBox.Focus();
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                CloseDiff();
                SearchBox.Focus();
            }
            return;
        }

        if (_editCard is not null)
        {
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                CloseEdit();
                SearchBox.Focus();
            }
            else if (e.Key == Key.Enter)
            {
                bool allowText = !_editCard.IsImage && !_editCard.IsFile;
                if (!allowText)
                {
                    e.Handled = true;
                    SaveSnippetEdit();
                }
                else if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
                {
                    e.Handled = true;
                    ConfirmEdit();
                }
            }
            return;
        }

        if (e.Key == Key.ImeProcessed || _isImeComposing)
        {
            return;
        }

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

        bool fromSearch = SearchBox.IsKeyboardFocusWithin;
        bool fromList = ClipListBox.IsKeyboardFocusWithin &&
            Keyboard.FocusedElement is not System.Windows.Controls.Primitives.ButtonBase;
        if (fromSearch && e.Key == Key.Down)
        {
            e.Handled = true;
            MoveSelection(+1);
            return;
        }
        if (fromSearch && e.Key == Key.Up)
        {
            e.Handled = true;
            MoveSelection(-1);
            return;
        }
        if (e.Key == Key.Enter && (fromSearch || fromList))
        {
            e.Handled = true;
            if (_resultsState != ResultsState.Ready) return;
            var target = _previewCard ?? SelectedCard;
            if (Keyboard.Modifiers == ModifierKeys.Shift && target is { IsFile: true })
            {
                HidePanel();
                long fileId = target.Id;
                _ = Task.Run(() =>
                {
                    try { _core.CopyClipboardFilePaths(fileId, autoPaste: true); }
                    catch { /* ignore */ }
                });
                return;
            }
            PasteCard(target, autoPaste: true);
            return;
        }
        if (e.Key == Key.Tab &&
            (Keyboard.Modifiers == ModifierKeys.Control ||
             Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift)))
        {
            e.Handled = true;
            CycleFilter(reverse: Keyboard.Modifiers.HasFlag(ModifierKeys.Shift));
            return;
        }

        // Space triggers Quick Look when search box is empty (and not selecting text in preview)
        if (e.Key == Key.Space
            && fromSearch
            && Keyboard.Modifiers == ModifierKeys.None
            && string.IsNullOrEmpty(SearchBox.Text)
            && !ReferenceEquals(Keyboard.FocusedElement, PreviewContentTextBox))
        {
            e.Handled = true;
            TogglePreviewForSelected();
            return;
        }

        if (Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Shift) && e.Key == Key.Q)
        {
            e.Handled = true;
            if (_resultsState != ResultsState.Ready) return;
            if (SelectedCard is { } queueCard)
            {
                try
                {
                    _core.PasteStackEnqueue(queueCard.Id);
                    HudLayer.Show(L10n.StackAddedToast, "\uE8FD");
                }
                catch { /* ignore */ }
            }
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

            if (_resultsState != ResultsState.Ready) return;
            if (e.Key == Key.E)
            {
                e.Handled = true;
                if (SelectedCard is { } editCard) BeginEdit(editCard);
            }
            else if (e.Key == Key.D)
            {
                e.Handled = true;
                var target = _previewCard ?? SelectedCard;
                if (target is { IsImage: false })
                {
                    ClosePreview();
                    OpenDiffForCard(target);
                }
            }
            else if (e.Key == Key.Y)
            {
                e.Handled = true;
                TogglePreviewForSelected();
            }
            else if (e.Key == Key.Back && fromList && SelectedCard is { } delCard)
            {
                e.Handled = true;
                AnimateDelete(delCard);
            }
            else if (e.Key == Key.P && SelectedCard is { } pinCard)
            {
                e.Handled = true;
                bool wasPinned = pinCard.IsPinned;
                _core.ToggleClipboardPin(pinCard.Id);
                ReloadItems();
                HudLayer.Show(wasPinned ? L10n.ClipboardUnpinned : L10n.ClipboardPinned, "\uE718");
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
        if (_resultsState != ResultsState.Ready || _rows.Count == 0) return;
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
        string[] order = ["all", "text", "image", "file", "pinned"];
        int idx = Array.IndexOf(order, _activeFilter);
        if (idx < 0) idx = 0;
        int nextIdx = reverse ? (idx - 1 + order.Length) % order.Length : (idx + 1) % order.Length;

        _suppressFilterEvents = true;
        FilterSegment.SelectedKey = order[nextIdx];
        _suppressFilterEvents = false;

        ApplyFilter(order[nextIdx]);
    }

    private void ApplyFilter(string key)
    {
        if (_activeFilter == key) return;
        _activeFilter = key;
        _suppressArrivalCue = true;
        InvalidateResults();
        ReloadItems();
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        bool empty = string.IsNullOrEmpty(SearchBox.Text);
        SearchPlaceholder.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        ClearSearchBtn.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        EscKeycapHint.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        if (_searchDebounce is null) return;
        InvalidateResults();
        _searchDebounce.Stop();
        _searchDebounce.Start();
    }

    private void ClearSearchBtn_Click(object sender, RoutedEventArgs e)
    {
        SearchBox.Text = string.Empty;
        SearchBox.Focus();
    }

    private void PasteStackBtn_Click(object sender, RoutedEventArgs e)
    {
        try { _core.PasteStackStart(); } catch { /* ignore */ }
        HideAndRestoreFocus();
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
        if (IsVisible && _previewCard is null && !SearchBox.IsFocused && Mouse.LeftButton == MouseButtonState.Pressed)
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
