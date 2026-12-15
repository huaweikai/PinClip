using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using Orientation = System.Windows.Controls.Orientation;

namespace PinClip.Windows.Windows;

public partial class ClipboardWindow : Window
{
    private readonly PinClipClient _core;
    private readonly DispatcherTimer _searchDebounce;
    private List<ClipItem> _items = [];
    private string _activeFilter = "all";
    private bool _suppressDeactivate;

    public event Action<string>? TranslateTextRequested;

    public ClipboardWindow(PinClipClient core)
    {
        InitializeComponent();
        Tag = Win32Interop.DWMSBT_TRANSIENTWINDOW;
        _core = core;
        _searchDebounce = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
        _searchDebounce.Tick += (_, _) =>
        {
            _searchDebounce.Stop();
            ReloadItems();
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
        SearchPlaceholder.Text = I18n.T("搜索剪贴板历史...", "Search clipboard history...");
        FilterAllBtn.Content = I18n.T("全部", "All");
        FilterTextBtn.Content = I18n.T("文本", "Text");
        FilterImageBtn.Content = I18n.T("图片", "Image");
        FilterPinnedBtn.Content = I18n.T("置顶", "Pinned");
        EmptyStateText.Text = I18n.T("暂无剪贴板记录", "No clipboard history yet");
        HintPaste.Text = I18n.T("粘贴", "Paste");
        HintTab.Text = I18n.T("分类", "Filter");
        HintEsc.Text = I18n.T("关闭", "Hide");
        ClearAllBtn.Content = I18n.T("清空未置顶", "Clear");
    }

    public void ShowAndFocus()
    {
        _suppressDeactivate = true;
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
        Hide();
        _core.RestorePreviousApp();
    }

    private void PositionNearCursor()
    {
        var workArea = SystemParameters.WorkArea;
        var (px, py) = Win32Interop.GetPhysicalCursorPos();
        var dpi = VisualTreeHelper.GetDpi(this);
        double dipX = px / dpi.DpiScaleX;
        double dipY = py / dpi.DpiScaleY;

        Left = Math.Clamp(dipX - Width / 2, workArea.Left + 12, workArea.Right - Width - 12);
        Top = Math.Clamp(dipY - 60, workArea.Top + 12, workArea.Bottom - Height - 12);
    }

    private void ReloadItems()
    {
        try
        {
            _items = _core.ListClipboard(new ClipQuery
            {
                Query = string.IsNullOrWhiteSpace(SearchBox.Text) ? null : SearchBox.Text.Trim(),
                Filter = _activeFilter,
                Limit = 80,
                IncludeThumbnailDataUrl = false
            });
        }
        catch
        {
            _items = [];
        }

        RenderItems();
    }

    private void RenderItems()
    {
        var prevId = (ClipListBox.SelectedItem as FrameworkElement)?.Tag is ClipItem prev ? prev.Id : -1;
        ClipListBox.Items.Clear();

        foreach (var item in _items)
        {
            ClipListBox.Items.Add(BuildItemCard(item));
        }

        CountBadge.Text = _items.Count > 0 ? $"{_items.Count}" : string.Empty;
        EmptyStatePanel.Visibility = _items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        if (_items.Count > 0)
        {
            int idx = _items.FindIndex(i => i.Id == prevId);
            ClipListBox.SelectedIndex = idx >= 0 ? idx : 0;
        }
    }

    private UIElement BuildItemCard(ClipItem item)
    {
        var iconFont = (System.Windows.Media.FontFamily)FindResource("PinIconFont");

        var root = new Grid { Tag = item };
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Leading visual: thumbnail or monoline text badge
        if (item.IsImage)
        {
            var thumbPath = !string.IsNullOrEmpty(item.ThumbnailPath) && File.Exists(item.ThumbnailPath)
                ? item.ThumbnailPath
                : item.ImagePath;

            if (!string.IsNullOrEmpty(thumbPath) && File.Exists(thumbPath))
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.DecodePixelHeight = 52;
                bmp.UriSource = new Uri(thumbPath);
                bmp.EndInit();
                bmp.Freeze();

                var imgBox = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderBrush = (System.Windows.Media.Brush)FindResource("PinBorderBrush"),
                    BorderThickness = new Thickness(1),
                    ClipToBounds = true,
                    Margin = new Thickness(0, 0, 10, 0),
                    Child = new System.Windows.Controls.Image
                    {
                        Source = bmp,
                        MaxHeight = 48,
                        MaxWidth = 88,
                        Stretch = Stretch.Uniform
                    }
                };
                Grid.SetColumn(imgBox, 0);
                root.Children.Add(imgBox);
            }
        }
        else
        {
            var badge = new Border
            {
                Width = 28,
                Height = 28,
                CornerRadius = new CornerRadius(7),
                Background = (System.Windows.Media.Brush)FindResource("PinKeycapBrush"),
                Margin = new Thickness(0, 1, 10, 0),
                VerticalAlignment = VerticalAlignment.Top,
                Child = new TextBlock
                {
                    Text = "\uE8A5",
                    FontFamily = iconFont,
                    FontSize = 13,
                    Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush"),
                    HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };
            Grid.SetColumn(badge, 0);
            root.Children.Add(badge);
        }

        // Center content
        var contentStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        if (item.IsImage)
        {
            contentStack.Children.Add(new TextBlock
            {
                Text = I18n.T("图片截图", "Image"),
                FontWeight = FontWeights.SemiBold,
                FontSize = 13,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
            });
            contentStack.Children.Add(new TextBlock
            {
                Text = $"{item.ImageWidth ?? 0} × {item.ImageHeight ?? 0} px  ·  {FormatRelativeTime(item.UpdatedAt)}",
                FontSize = 11.5,
                Margin = new Thickness(0, 3, 0, 0),
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
            });
        }
        else
        {
            contentStack.Children.Add(new TextBlock
            {
                Text = item.DisplayPreview,
                FontSize = 13,
                LineHeight = 19,
                TextWrapping = TextWrapping.Wrap,
                MaxHeight = 38,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
            });

            var metaRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
            if (item.Pinned)
            {
                metaRow.Children.Add(new TextBlock
                {
                    Text = "\uE718",
                    FontFamily = iconFont,
                    FontSize = 10,
                    Margin = new Thickness(0, 0, 5, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                    Foreground = (System.Windows.Media.Brush)FindResource("PinAccentBrush")
                });
            }
            metaRow.Children.Add(new TextBlock
            {
                Text = FormatRelativeTime(item.UpdatedAt),
                FontSize = 11,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextTertiaryBrush")
            });
            contentStack.Children.Add(metaRow);
        }

        Grid.SetColumn(contentStack, 1);
        root.Children.Add(contentStack);

        // Trailing monoline Fluent icon actions
        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 0, 0)
        };

        if (!item.IsImage)
        {
            actions.Children.Add(CreateFluentAction("\uE8C1", I18n.T("翻译", "Translate"), false, () =>
            {
                Hide();
                TranslateTextRequested?.Invoke(item.Content);
            }));
        }

        actions.Children.Add(CreateFluentAction("\uE718", I18n.T("置顶 / 取消", "Pin / Unpin"), item.Pinned, () =>
        {
            _core.ToggleClipboardPin(item.Id);
            ReloadItems();
        }));

        actions.Children.Add(CreateFluentAction("\uE74D", I18n.T("删除", "Delete"), false, () =>
        {
            _core.DeleteClipboardItem(item.Id);
            ReloadItems();
        }));

        Grid.SetColumn(actions, 2);
        root.Children.Add(actions);

        return root;
    }

    private System.Windows.Controls.Button CreateFluentAction(string glyph, string tooltip, bool accent, Action onClick)
    {
        var btn = new System.Windows.Controls.Button
        {
            Style = (Style)FindResource("GhostIconButtonStyle"),
            ToolTip = tooltip,
            Width = 26,
            Height = 26,
            Margin = new Thickness(2, 0, 0, 0),
            Content = new TextBlock
            {
                Text = glyph,
                FontFamily = (System.Windows.Media.FontFamily)FindResource("PinIconFont"),
                FontSize = 12,
                Foreground = accent
                    ? (System.Windows.Media.Brush)FindResource("PinAccentBrush")
                    : (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
            }
        };
        btn.Click += (_, e) =>
        {
            e.Handled = true;
            onClick();
        };
        return btn;
    }

    private ClipItem? SelectedClipItem => (ClipListBox.SelectedItem as FrameworkElement)?.Tag as ClipItem;

    private void PasteSelected(bool autoPaste = true)
    {
        var item = SelectedClipItem;
        if (item is null) return;
        Hide();
        try { _core.CopyClipboardItem(item.Id, autoPaste); }
        catch { /* ignore transient lock */ }
    }

    private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            HideAndRestoreFocus();
            return;
        }
        if (e.Key == Key.Down)
        {
            e.Handled = true;
            if (ClipListBox.Items.Count > 0)
            {
                ClipListBox.SelectedIndex = Math.Min(ClipListBox.Items.Count - 1, ClipListBox.SelectedIndex + 1);
                ClipListBox.ScrollIntoView(ClipListBox.SelectedItem);
            }
            return;
        }
        if (e.Key == Key.Up)
        {
            e.Handled = true;
            if (ClipListBox.Items.Count > 0)
            {
                ClipListBox.SelectedIndex = Math.Max(0, ClipListBox.SelectedIndex - 1);
                ClipListBox.ScrollIntoView(ClipListBox.SelectedItem);
            }
            return;
        }
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            PasteSelected(autoPaste: true);
            return;
        }
        if (e.Key == Key.Tab)
        {
            e.Handled = true;
            CycleFilter();
            return;
        }

        if (Keyboard.Modifiers == ModifierKeys.Control)
        {
            if (e.Key == Key.Back && SelectedClipItem is { } delItem)
            {
                e.Handled = true;
                _core.DeleteClipboardItem(delItem.Id);
                ReloadItems();
            }
            else if (e.Key == Key.P && SelectedClipItem is { } pinItem)
            {
                e.Handled = true;
                _core.ToggleClipboardPin(pinItem.Id);
                ReloadItems();
            }
            else if (e.Key == Key.T && SelectedClipItem is { IsImage: false } trItem)
            {
                e.Handled = true;
                Hide();
                TranslateTextRequested?.Invoke(trItem.Content);
            }
        }
    }

    private void CycleFilter()
    {
        switch (_activeFilter)
        {
            case "all": FilterTextBtn.IsChecked = true; break;
            case "text": FilterImageBtn.IsChecked = true; break;
            case "image": FilterPinnedBtn.IsChecked = true; break;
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
        _core.ClearUnpinnedClipboard();
        ReloadItems();
    }

    private void ClipListBox_MouseDoubleClick(object sender, MouseButtonEventArgs e) => PasteSelected(autoPaste: true);

    private void ClipListBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (IsVisible && !SearchBox.IsFocused) SearchBox.Focus();
    }

    private void Header_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.LeftButton == MouseButtonState.Pressed) DragMove();
    }

    private void Window_Deactivated(object sender, EventArgs e)
    {
        if (!_suppressDeactivate && IsVisible) Hide();
    }

    private static string FormatRelativeTime(long unixMs)
    {
        var dt = DateTimeOffset.FromUnixTimeMilliseconds(unixMs).ToLocalTime();
        var span = DateTimeOffset.Now - dt;
        if (span.TotalSeconds < 60) return I18n.T("刚刚", "Just now");
        if (span.TotalMinutes < 60) return I18n.T($"{(int)span.TotalMinutes} 分钟前", $"{(int)span.TotalMinutes}m ago");
        if (span.TotalHours < 24) return I18n.T($"{(int)span.TotalHours} 小时前", $"{(int)span.TotalHours}h ago");
        return dt.ToString("MM-dd HH:mm");
    }
}
