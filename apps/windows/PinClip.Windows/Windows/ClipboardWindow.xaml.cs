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
        _core = core;
        _searchDebounce = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(110) };
        _searchDebounce.Tick += (_, _) =>
        {
            _searchDebounce.Stop();
            ReloadItems();
        };

        _core.ClipboardChanged += () =>
        {
            if (IsVisible)
            {
                ReloadItems();
            }
        };

        RefreshLocalizedText();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_NONE);
    }

    public void RefreshLocalizedText()
    {
        SearchPlaceholder.Text = I18n.T("搜索剪贴板历史...", "Search clipboard history...");
        FilterAllBtn.Content = I18n.T("全部", "All");
        FilterTextBtn.Content = I18n.T("文本", "Text");
        FilterImageBtn.Content = I18n.T("图片", "Image");
        FilterPinnedBtn.Content = I18n.T("置顶", "Pinned");
        EmptyStateText.Text = I18n.T("暂无剪贴板记录", "No clipboard history yet");
        FooterHints.Text = I18n.T(
            "↵ 粘贴 · Tab 分类 · Ctrl+P 置顶 · Ctrl+T 翻译 · Esc 关闭",
            "↵ Paste · Tab Filter · Ctrl+P Pin · Ctrl+T Translate · Esc Hide");
        ClearAllBtn.Content = I18n.T("清空", "Clear");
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

        double left = Math.Clamp(dipX - Width / 2, workArea.Left + 12, workArea.Right - Width - 12);
        double top = Math.Clamp(dipY - 60, workArea.Top + 12, workArea.Bottom - Height - 12);
        Left = left;
        Top = top;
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
        var previousSelectedId = (ClipListBox.SelectedItem as FrameworkElement)?.Tag is ClipItem prev ? prev.Id : -1;
        ClipListBox.Items.Clear();

        foreach (var item in _items)
        {
            ClipListBox.Items.Add(BuildItemCard(item));
        }

        CountBadge.Text = _items.Count > 0 ? $"{_items.Count}" : string.Empty;
        EmptyStateText.Visibility = _items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        if (_items.Count > 0)
        {
            int idx = _items.FindIndex(i => i.Id == previousSelectedId);
            ClipListBox.SelectedIndex = idx >= 0 ? idx : 0;
        }
    }

    private UIElement BuildItemCard(ClipItem item)
    {
        var root = new Grid { Tag = item };
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var contentStack = new StackPanel();
        if (item.IsImage)
        {
            var imgRow = new StackPanel { Orientation = Orientation.Horizontal };
            var thumbPath = !string.IsNullOrEmpty(item.ThumbnailPath) && File.Exists(item.ThumbnailPath)
                ? item.ThumbnailPath
                : item.ImagePath;

            if (!string.IsNullOrEmpty(thumbPath) && File.Exists(thumbPath))
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.DecodePixelHeight = 58;
                bmp.UriSource = new Uri(thumbPath);
                bmp.EndInit();
                bmp.Freeze();

                imgRow.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(6),
                    ClipToBounds = true,
                    Margin = new Thickness(0, 0, 10, 0),
                    Child = new System.Windows.Controls.Image
                    {
                        Source = bmp,
                        MaxHeight = 56,
                        MaxWidth = 120,
                        Stretch = Stretch.Uniform
                    }
                });
            }

            var meta = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            meta.Children.Add(new TextBlock
            {
                Text = I18n.T("图片", "Image"),
                FontWeight = FontWeights.SemiBold,
                FontSize = 12.5,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
            });
            meta.Children.Add(new TextBlock
            {
                Text = $"{item.ImageWidth ?? 0} × {item.ImageHeight ?? 0} px",
                FontSize = 11.5,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
            });
            imgRow.Children.Add(meta);
            contentStack.Children.Add(imgRow);
        }
        else
        {
            contentStack.Children.Add(new TextBlock
            {
                Text = item.DisplayPreview,
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
                MaxHeight = 40,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
            });
        }

        // Subtitle: relative time + pinned badge
        var subRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
        if (item.Pinned)
        {
            subRow.Children.Add(new TextBlock
            {
                Text = "📌 ",
                FontSize = 10.5,
                Foreground = (System.Windows.Media.Brush)FindResource("PinAccentBrush")
            });
        }
        subRow.Children.Add(new TextBlock
        {
            Text = FormatRelativeTime(item.UpdatedAt),
            FontSize = 11,
            Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
        });
        contentStack.Children.Add(subRow);

        Grid.SetColumn(contentStack, 0);
        root.Children.Add(contentStack);

        // Quick action buttons
        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 0, 0)
        };

        if (!item.IsImage)
        {
            var translateBtn = CreateTinyActionButton("译", I18n.T("翻译", "Translate"), () =>
            {
                Hide();
                TranslateTextRequested?.Invoke(item.Content);
            });
            actions.Children.Add(translateBtn);
        }

        var pinBtn = CreateTinyActionButton(item.Pinned ? "★" : "☆", I18n.T("置顶 / 取消置顶", "Pin / Unpin"), () =>
        {
            _core.ToggleClipboardPin(item.Id);
            ReloadItems();
        });
        actions.Children.Add(pinBtn);

        var delBtn = CreateTinyActionButton("✕", I18n.T("删除", "Delete"), () =>
        {
            _core.DeleteClipboardItem(item.Id);
            ReloadItems();
        });
        actions.Children.Add(delBtn);

        Grid.SetColumn(actions, 1);
        root.Children.Add(actions);

        return root;
    }

    private static System.Windows.Controls.Button CreateTinyActionButton(string glyph, string tooltip, Action onClick)
    {
        var btn = new System.Windows.Controls.Button
        {
            Content = glyph,
            ToolTip = tooltip,
            Width = 24,
            Height = 24,
            Padding = new Thickness(0),
            Margin = new Thickness(2, 0, 0, 0),
            FontSize = 11.5,
            Background = System.Windows.Media.Brushes.Transparent,
            BorderThickness = new Thickness(0)
        };
        btn.Click += (_, e) =>
        {
            e.Handled = true;
            onClick();
        };
        return btn;
    }

    private ClipItem? SelectedClipItem =>
        (ClipListBox.SelectedItem as FrameworkElement)?.Tag as ClipItem;

    private void PasteSelected(bool autoPaste = true)
    {
        var item = SelectedClipItem;
        if (item is null) return;
        Hide();
        try
        {
            _core.CopyClipboardItem(item.Id, autoPaste);
        }
        catch
        {
            // Ignore transient OS clipboard lock.
        }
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

    private void ClipListBox_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        PasteSelected(autoPaste: true);
    }

    private void ClipListBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        // Keep focus on SearchBox so typing immediately filters without needing to click back.
        if (IsVisible && !SearchBox.IsFocused)
        {
            SearchBox.Focus();
        }
    }

    private void Header_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.LeftButton == MouseButtonState.Pressed)
        {
            DragMove();
        }
    }

    private void Window_Deactivated(object sender, EventArgs e)
    {
        if (!_suppressDeactivate && IsVisible)
        {
            Hide();
        }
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
