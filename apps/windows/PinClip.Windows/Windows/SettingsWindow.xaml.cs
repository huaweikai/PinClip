using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using PinClip.Windows.Core;
using PinClip.Windows.Platform;
using KeyEventArgs = System.Windows.Input.KeyEventArgs;
using Orientation = System.Windows.Controls.Orientation;

namespace PinClip.Windows.Windows;

public partial class SettingsWindow : Window
{
    private sealed record ChoiceItem(string Value, string Label)
    {
        public override string ToString() => Label;
    }

    private readonly PinClipClient _core;
    private readonly GlobalHotkeyService _hotkeys;
    private bool _suppressEvents;

    public SettingsWindow(PinClipClient core, GlobalHotkeyService hotkeys)
    {
        InitializeComponent();
        Tag = Win32Interop.DWMSBT_TABBEDWINDOW;
        _core = core;
        _hotkeys = hotkeys;

        BuildPresetButtons();
        LoadAllState();
        RefreshLocalizedText();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_TABBEDWINDOW);
    }

    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    private void QuickClipboard_Click(object sender, RoutedEventArgs e) => App.CurrentApp.ToggleClipboardWindow();
    private void QuickTranslate_Click(object sender, RoutedEventArgs e) => App.CurrentApp.OpenTranslateWithText(string.Empty);
    private void QuickShotTranslate_Click(object sender, RoutedEventArgs e) => App.CurrentApp.StartScreenshotFlow("translate");
    private void QuickScreenshot_Click(object sender, RoutedEventArgs e) => App.CurrentApp.StartScreenshotFlow("annotate");

    public void RefreshLocalizedText()
    {
        Title = I18n.T("PinClip 设置", "PinClip Settings");
        SubtitleText.Text = I18n.T("Windows 原生版 · v0.2", "Windows Native · v0.2");
        NavGeneralLabel.Text = I18n.T("常规与外观", "General");
        NavClipboardLabel.Text = I18n.T("剪贴板策略", "Clipboard");
        NavShortcutsLabel.Text = I18n.T("全局快捷键", "Shortcuts");
        NavPluginsLabel.Text = I18n.T("翻译插件", "Plugins");
        OpenDataDirLabel.Text = I18n.T("打开数据目录", "Data Folder");

        GeneralHeading.Text = I18n.T("常规与外观", "General & Appearance");
        QuickLaunchTitle.Text = I18n.T("快速启动", "Quick Launch");
        QuickClipText.Text = I18n.T("剪贴板", "Clipboard");
        QuickTransText.Text = I18n.T("文本翻译", "Translate");
        QuickShotTransText.Text = I18n.T("截图翻译", "OCR Trans");
        QuickShotText.Text = I18n.T("截图标注", "Screenshot");
        PrefsTitle.Text = I18n.T("系统偏好", "Preferences");

        AutostartTitle.Text = I18n.T("开机自动启动", "Launch at Login");
        AutostartDesc.Text = I18n.T("登录 Windows 时自动静默常驻系统托盘", "Start PinClip automatically in the system tray");
        LangTitle.Text = I18n.T("界面语言", "Interface Language");
        LangDesc.Text = I18n.T("切换原生窗口与系统托盘菜单显示语言", "Choose UI and tray menu language");
        ThemeTitle.Text = I18n.T("外观主题", "Appearance");
        ThemeDesc.Text = I18n.T("跟随 Windows 11 系统浅色 / 深色与 Mica 毛玻璃", "Follow Windows 11 system theme & Mica backdrop");

        ClipboardHeading.Text = I18n.T("剪贴板隐私与保留策略", "Clipboard Privacy & Retention");
        ConcealedTitle.Text = I18n.T("自动忽略密码管理器内容", "Ignore Password Managers");
        ConcealedDesc.Text = I18n.T("跳过带有 Windows 隐私剪贴板标记（1Password / Bitwarden 等）的敏感记录", "Skip concealed clipboard items written by password managers");
        MaxItemsTitle.Text = I18n.T("最大未置顶条数（0 = 不限）", "Max Unpinned Items (0 = Unlimited)");
        MaxItemsDesc.Text = I18n.T("超出上限自动清理最旧未置顶记录，置顶记录始终豁免", "Oldest unpinned items are pruned automatically; pinned items stay");
        RetentionTitle.Text = I18n.T("保留天数（0 = 永久）", "Retention Days (0 = Forever)");
        RetentionDesc.Text = I18n.T("超过指定天数的未置顶记录将自动清理", "Automatically expire unpinned items older than N days");
        SaveClipboardBtn.Content = I18n.T("保存策略", "Save Policy");
        ClearUnpinnedBtn.Content = I18n.T("立即清空所有未置顶记录", "Clear Unpinned Now");

        ShortcutsHeading.Text = I18n.T("全局快捷键", "Global Shortcuts");
        ShortcutsSub.Text = I18n.T("点击任意键帽框后按下新的组合键即可录制，保存后立即全局生效", "Click any keycap box and press a new combination to record");
        ScClipboardLabel.Text = I18n.T("剪贴板历史", "Clipboard History");
        ScClipboardHint.Text = I18n.T("唤起悬浮剪贴板搜索面板", "Toggle floating clipboard history panel");
        ScTranslateLabel.Text = I18n.T("划词 / 文本翻译", "Selection Translate");
        ScTranslateHint.Text = I18n.T("无污染抓取选中文本并立即翻译", "Capture selected text cleanly and translate");
        ScShotTranslateLabel.Text = I18n.T("截图翻译", "Screenshot Translate");
        ScShotTranslateHint.Text = I18n.T("框选区域 → 本地 OCR → 原位覆盖译文", "Select region → local OCR → in-place overlay");
        ScShotAnnotateLabel.Text = I18n.T("截图 & 贴图", "Screenshot & Pin");
        ScShotAnnotateHint.Text = I18n.T("框选区域进行标注、马赛克或置顶贴图", "Select region to annotate or pin on screen");
        SaveShortcutsBtn.Content = I18n.T("保存快捷键", "Save Shortcuts");
        ResetShortcutsBtn.Content = I18n.T("恢复默认", "Reset Defaults");

        PluginsHeading.Text = I18n.T("翻译插件管理", "Translator Plugins");
        ReloadPluginsLabel.Text = I18n.T("重载", "Reload");
        OpenPluginsDirLabel.Text = I18n.T("插件目录", "Folder");
        CustomPluginTitle.Text = I18n.T("安装自定义 HTTP / LLM 翻译插件", "Install Custom HTTP / LLM Plugin");
        InstallPluginBtn.Content = I18n.T("安装 / 更新插件", "Install / Update Plugin");

        PopulateCombos(_core.GetAppSettings());
        RenderPlugins(_core.ListTranslatorPlugins());
    }

    private void LoadAllState()
    {
        _suppressEvents = true;
        var appSettings = _core.GetAppSettings();
        AutostartCheck.IsChecked = Win32Interop.GetAutostartEnabled();
        PopulateCombos(appSettings);

        IgnoreConcealedCheck.IsChecked = appSettings.Clipboard.IgnoreConcealed;
        MaxItemsBox.Text = appSettings.Clipboard.MaxItems.ToString();
        RetentionDaysBox.Text = appSettings.Clipboard.RetentionDays.ToString();

        ApplyShortcutsToUi(_core.GetShortcuts());
        RenderPlugins(_core.ListTranslatorPlugins());
        _suppressEvents = false;
    }

    private void ApplyShortcutsToUi(ShortcutConfig shortcuts)
    {
        ScClipboardBox.Text = shortcuts.Clipboard;
        ScTranslateBox.Text = shortcuts.Translate;
        ScShotTranslateBox.Text = shortcuts.ScreenshotTranslate;
        ScShotAnnotateBox.Text = shortcuts.Screenshot;

        QuickClipHint.Text = shortcuts.Clipboard;
        QuickTransHint.Text = shortcuts.Translate;
        QuickShotTransHint.Text = shortcuts.ScreenshotTranslate;
        QuickShotHint.Text = shortcuts.Screenshot;
    }

    private void PopulateCombos(AppSettingsSnapshot settings)
    {
        bool prev = _suppressEvents;
        _suppressEvents = true;

        LanguageCombo.Items.Clear();
        LanguageCombo.Items.Add(new ChoiceItem("auto", I18n.T("跟随系统", "System Default")));
        LanguageCombo.Items.Add(new ChoiceItem("zh-CN", "简体中文"));
        LanguageCombo.Items.Add(new ChoiceItem("en", "English"));
        SelectComboByValue(LanguageCombo, settings.Language);

        ThemeCombo.Items.Clear();
        ThemeCombo.Items.Add(new ChoiceItem("auto", I18n.T("跟随系统", "System Default")));
        ThemeCombo.Items.Add(new ChoiceItem("light", I18n.T("浅色", "Light")));
        ThemeCombo.Items.Add(new ChoiceItem("dark", I18n.T("深色", "Dark")));
        SelectComboByValue(ThemeCombo, settings.Theme);

        _suppressEvents = prev;
    }

    private static void SelectComboByValue(System.Windows.Controls.ComboBox combo, string val)
    {
        for (int i = 0; i < combo.Items.Count; i++)
        {
            if (combo.Items[i] is ChoiceItem item && item.Value == val)
            {
                combo.SelectedIndex = i;
                return;
            }
        }
        if (combo.Items.Count > 0) combo.SelectedIndex = 0;
    }

    private void Nav_Checked(object sender, RoutedEventArgs e)
    {
        if (TabGeneral is null || sender is not System.Windows.Controls.RadioButton rb) return;
        var tag = rb.Tag as string;
        TabGeneral.Visibility = tag == "general" ? Visibility.Visible : Visibility.Collapsed;
        TabClipboard.Visibility = tag == "clipboard" ? Visibility.Visible : Visibility.Collapsed;
        TabShortcuts.Visibility = tag == "shortcuts" ? Visibility.Visible : Visibility.Collapsed;
        TabPlugins.Visibility = tag == "plugins" ? Visibility.Visible : Visibility.Collapsed;
    }

    private void AutostartCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents) return;
        Win32Interop.SetAutostartEnabled(AutostartCheck.IsChecked == true);
        ShowStatus(I18n.T("已更新开机自启设置", "Updated autostart setting"));
    }

    private void LanguageCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressEvents || LanguageCombo.SelectedItem is not ChoiceItem item) return;
        try
        {
            var res = _core.SetLanguage(item.Value);
            I18n.SetLocale(res.ResolvedLocale);
            ShowStatus(I18n.T("已切换语言", "Language updated"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ThemeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressEvents || ThemeCombo.SelectedItem is not ChoiceItem item) return;
        try
        {
            var saved = _core.SetTheme(item.Value);
            ThemeService.Apply(saved);
            ShowStatus(I18n.T("已切换主题外观", "Theme updated"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void SaveClipboardBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!uint.TryParse(MaxItemsBox.Text.Trim(), out var maxItems)
            || !uint.TryParse(RetentionDaysBox.Text.Trim(), out var retentionDays))
        {
            ShowError(I18n.T("请输入有效的非负整数", "Please enter valid non-negative integers"));
            return;
        }

        try
        {
            var saved = _core.SaveClipboardSettings(new ClipboardSettings
            {
                IgnoreConcealed = IgnoreConcealedCheck.IsChecked == true,
                MaxItems = maxItems,
                RetentionDays = retentionDays
            });
            MaxItemsBox.Text = saved.MaxItems.ToString();
            RetentionDaysBox.Text = saved.RetentionDays.ToString();
            ShowStatus(I18n.T("剪贴板策略已保存", "Clipboard policy saved"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ClearUnpinnedBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            _core.ClearUnpinnedClipboard();
            ShowStatus(I18n.T("已清空所有未置顶记录", "Cleared all unpinned clipboard items"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ShortcutBox_GotFocus(object sender, RoutedEventArgs e) => _hotkeys.SetPaused(true);
    private void ShortcutBox_LostFocus(object sender, RoutedEventArgs e) => _hotkeys.SetPaused(false);

    private void ShortcutBox_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        e.Handled = true;
        if (sender is not System.Windows.Controls.TextBox tb) return;

        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt
            or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin or Key.None)
        {
            return;
        }

        var mods = Keyboard.Modifiers;
        if (mods == ModifierKeys.None) return;

        var parts = new List<string>();
        if (mods.HasFlag(ModifierKeys.Control)) parts.Add("Ctrl");
        if (mods.HasFlag(ModifierKeys.Alt)) parts.Add("Alt");
        if (mods.HasFlag(ModifierKeys.Shift)) parts.Add("Shift");
        if (mods.HasFlag(ModifierKeys.Windows)) parts.Add("Super");

        var keyStr = FormatWpfKey(key);
        if (string.IsNullOrEmpty(keyStr)) return;
        parts.Add(keyStr);
        tb.Text = string.Join("+", parts);
    }

    private static string FormatWpfKey(Key key)
    {
        if (key is >= Key.A and <= Key.Z) return key.ToString();
        if (key is >= Key.D0 and <= Key.D9) return ((char)('0' + (key - Key.D0))).ToString();
        if (key is >= Key.F1 and <= Key.F24) return key.ToString();
        return key switch
        {
            Key.Space => "Space",
            Key.Tab => "Tab",
            Key.Return => "Enter",
            Key.Back => "Backspace",
            Key.Delete => "Delete",
            Key.OemMinus => "-",
            Key.OemPlus => "=",
            Key.OemOpenBrackets => "[",
            Key.OemCloseBrackets => "]",
            Key.OemSemicolon => ";",
            Key.OemQuotes => "'",
            Key.OemComma => ",",
            Key.OemPeriod => ".",
            Key.OemQuestion => "/",
            Key.OemPipe => "\\",
            Key.OemTilde => "`",
            _ => string.Empty
        };
    }

    private void SaveShortcutsBtn_Click(object sender, RoutedEventArgs e)
    {
        _hotkeys.SetPaused(false);
        try
        {
            var saved = _core.SaveShortcuts(new ShortcutConfig
            {
                Clipboard = ScClipboardBox.Text.Trim(),
                Translate = ScTranslateBox.Text.Trim(),
                ScreenshotTranslate = ScShotTranslateBox.Text.Trim(),
                Screenshot = ScShotAnnotateBox.Text.Trim()
            });
            ApplyShortcutsToUi(saved);
            ShowStatus(I18n.T("快捷键已保存并生效", "Shortcuts saved and active"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ResetShortcutsBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var saved = _core.ResetShortcuts();
            ApplyShortcutsToUi(saved);
            ShowStatus(I18n.T("已恢复默认快捷键", "Shortcuts reset to defaults"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void BuildPresetButtons()
    {
        PresetButtonsPanel.Children.Clear();
        foreach (var preset in PluginTemplates.Presets)
        {
            var btn = new System.Windows.Controls.Button
            {
                Content = preset.Name.Split(' ')[0],
                ToolTip = preset.Description,
                Style = (Style)FindResource("SecondaryButtonStyle"),
                Padding = new Thickness(9, 4, 9, 4),
                Margin = new Thickness(5, 0, 0, 0),
                FontSize = 11.5
            };
            btn.Click += (_, _) => CustomPluginJsonBox.Text = preset.SpecJson;
            PresetButtonsPanel.Children.Add(btn);
        }
    }

    private void RenderPlugins(List<TranslatorPluginView> plugins)
    {
        PluginsListPanel.Children.Clear();
        foreach (var plugin in plugins)
        {
            PluginsListPanel.Children.Add(BuildPluginCard(plugin));
        }
    }

    private UIElement BuildPluginCard(TranslatorPluginView plugin)
    {
        var card = new Border
        {
            Style = (Style)FindResource("SettingsCardStyle"),
            BorderBrush = plugin.IsDefault
                ? (System.Windows.Media.Brush)FindResource("PinAccentBrush")
                : (System.Windows.Media.Brush)FindResource("PinBorderBrush")
        };

        var root = new StackPanel();
        var header = new DockPanel();

        var controls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        DockPanel.SetDock(controls, Dock.Right);

        var enabledSwitch = new System.Windows.Controls.CheckBox
        {
            IsChecked = plugin.Enabled,
            Style = (Style)FindResource("FluentToggleSwitchStyle"),
            Margin = new Thickness(0, 0, 8, 0)
        };
        enabledSwitch.Click += (_, _) =>
        {
            try { RenderPlugins(_core.SetPluginEnabled(plugin.Id, enabledSwitch.IsChecked == true)); }
            catch (Exception ex) { ShowError(ex.Message); }
        };
        controls.Children.Add(enabledSwitch);

        if (!plugin.IsDefault)
        {
            var defaultBtn = new System.Windows.Controls.Button
            {
                Content = I18n.T("设为默认", "Default"),
                Style = (Style)FindResource("SecondaryButtonStyle"),
                Padding = new Thickness(9, 4, 9, 4),
                Margin = new Thickness(0, 0, 5, 0),
                FontSize = 11.5
            };
            defaultBtn.Click += (_, _) =>
            {
                try { RenderPlugins(_core.SetPluginDefault(plugin.Id)); ShowStatus($"{plugin.Name} → {I18n.T("默认引擎", "Default")}"); }
                catch (Exception ex) { ShowError(ex.Message); }
            };
            controls.Children.Add(defaultBtn);
        }

        controls.Children.Add(MakeIconBtn("\uE74A", I18n.T("上移", "Move Up"), () => RenderPlugins(_core.MovePlugin(plugin.Id, "up"))));
        controls.Children.Add(MakeIconBtn("\uE74B", I18n.T("下移", "Move Down"), () => RenderPlugins(_core.MovePlugin(plugin.Id, "down"))));

        var testBtn = new System.Windows.Controls.Button
        {
            Content = I18n.T("测试", "Test"),
            Style = (Style)FindResource("SecondaryButtonStyle"),
            Padding = new Thickness(9, 4, 9, 4),
            Margin = new Thickness(4, 0, 4, 0),
            FontSize = 11.5
        };
        testBtn.Click += async (_, _) =>
        {
            testBtn.IsEnabled = false;
            ShowStatus(I18n.T($"正在测试 {plugin.Name}...", $"Testing {plugin.Name}..."));
            try
            {
                var res = await _core.TestProviderAsync(plugin.Id);
                ShowStatus($"{plugin.Name} OK: {res.TranslatedText}");
            }
            catch (Exception ex) { ShowError(ex.Message); }
            finally { testBtn.IsEnabled = true; }
        };
        controls.Children.Add(testBtn);

        if (!plugin.Builtin)
        {
            controls.Children.Add(MakeIconBtn("\uE74D", I18n.T("删除插件", "Delete Plugin"), () =>
            {
                try { RenderPlugins(_core.DeleteCustomPlugin(plugin.Id)); ShowStatus(I18n.T("已删除插件", "Plugin deleted")); }
                catch (Exception ex) { ShowError(ex.Message); }
            }));
        }

        header.Children.Add(controls);

        var titleStack = new StackPanel();
        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleRow.Children.Add(new TextBlock
        {
            Text = plugin.Name,
            FontWeight = FontWeights.SemiBold,
            FontSize = 14,
            Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
        });
        if (plugin.IsDefault)
        {
            titleRow.Children.Add(MakePill(I18n.T("默认", "Default"), "PinAccentSoftBrush", "PinAccentBrush"));
        }
        if (plugin.Builtin)
        {
            titleRow.Children.Add(MakePill(I18n.T("内置", "Built-in"), "PinKeycapBrush", "PinTextSecondaryBrush"));
        }
        titleStack.Children.Add(titleRow);
        titleStack.Children.Add(new TextBlock
        {
            Text = $"{plugin.Id} · v{plugin.Version} · {plugin.Description}",
            FontSize = 11.5,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 3, 0, 0),
            Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
        });
        header.Children.Add(titleStack);
        root.Children.Add(header);

        if (plugin.ConfigSchema.Count > 0)
        {
            var fieldInputs = new Dictionary<string, Func<string>>();
            var formStack = new StackPanel { Margin = new Thickness(0, 12, 0, 0) };

            foreach (var field in plugin.ConfigSchema)
            {
                var row = new Grid { Margin = new Thickness(0, 0, 0, 8) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(150) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

                row.Children.Add(new TextBlock
                {
                    Text = field.Required ? $"{field.Label} *" : field.Label,
                    VerticalAlignment = VerticalAlignment.Center,
                    FontSize = 12,
                    Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
                });

                var initialVal = plugin.Config.TryGetValue(field.Key, out var v) ? v : (field.DefaultValue ?? string.Empty);
                if (field.FieldType == "secret")
                {
                    var pb = new PasswordBox
                    {
                        Password = initialVal,
                        Style = (Style)FindResource("ModernPasswordBoxStyle")
                    };
                    Grid.SetColumn(pb, 1);
                    row.Children.Add(pb);
                    fieldInputs[field.Key] = () => pb.Password;
                }
                else
                {
                    var tb = new System.Windows.Controls.TextBox
                    {
                        Text = initialVal,
                        Style = (Style)FindResource("ModernTextBoxStyle"),
                        AcceptsReturn = field.FieldType == "textarea",
                        TextWrapping = field.FieldType == "textarea" ? TextWrapping.Wrap : TextWrapping.NoWrap,
                        Height = field.FieldType == "textarea" ? 64 : double.NaN
                    };
                    Grid.SetColumn(tb, 1);
                    row.Children.Add(tb);
                    fieldInputs[field.Key] = () => tb.Text;
                }

                formStack.Children.Add(row);
            }

            var saveCfgBtn = new System.Windows.Controls.Button
            {
                Content = I18n.T("保存配置", "Save Config"),
                Style = (Style)FindResource("PrimaryButtonStyle"),
                HorizontalAlignment = System.Windows.HorizontalAlignment.Left,
                Padding = new Thickness(12, 5, 12, 5),
                Margin = new Thickness(150, 4, 0, 0),
                FontSize = 12
            };
            saveCfgBtn.Click += (_, _) =>
            {
                var dict = fieldInputs.ToDictionary(kv => kv.Key, kv => kv.Value());
                try
                {
                    RenderPlugins(_core.SavePluginConfig(plugin.Id, dict));
                    ShowStatus(I18n.T($"已保存 {plugin.Name} 配置", $"Saved {plugin.Name} config"));
                }
                catch (Exception ex) { ShowError(ex.Message); }
            };
            formStack.Children.Add(saveCfgBtn);
            root.Children.Add(formStack);
        }

        card.Child = root;
        return card;
    }

    private Border MakePill(string text, string bgKey, string fgKey) => new()
    {
        CornerRadius = new CornerRadius(5),
        Background = (System.Windows.Media.Brush)FindResource(bgKey),
        Padding = new Thickness(6, 2, 6, 2),
        Margin = new Thickness(7, 0, 0, 0),
        VerticalAlignment = VerticalAlignment.Center,
        Child = new TextBlock
        {
            Text = text,
            FontSize = 10.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = (System.Windows.Media.Brush)FindResource(fgKey)
        }
    };

    private System.Windows.Controls.Button MakeIconBtn(string glyph, string tooltip, Action onClick)
    {
        var btn = new System.Windows.Controls.Button
        {
            Style = (Style)FindResource("GhostIconButtonStyle"),
            ToolTip = tooltip,
            Width = 28,
            Height = 28,
            Content = new TextBlock
            {
                Text = glyph,
                FontFamily = (System.Windows.Media.FontFamily)FindResource("PinIconFont"),
                FontSize = 12
            }
        };
        btn.Click += (_, _) => onClick();
        return btn;
    }

    private void InstallPluginBtn_Click(object sender, RoutedEventArgs e)
    {
        var json = CustomPluginJsonBox.Text.Trim();
        if (string.IsNullOrEmpty(json)) return;
        try
        {
            RenderPlugins(_core.InstallCustomPlugin(json));
            ShowStatus(I18n.T("自定义插件已安装", "Custom plugin installed"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ReloadPluginsBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            RenderPlugins(_core.ReloadPlugins());
            ShowStatus(I18n.T("已重新加载插件目录", "Plugins reloaded"));
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void OpenPluginsDirBtn_Click(object sender, RoutedEventArgs e) => Win32Interop.OpenFolderInExplorer(_core.GetPluginsDir());
    private void OpenDataDirBtn_Click(object sender, RoutedEventArgs e) => Win32Interop.OpenFolderInExplorer(_core.Invoke<string>("get_data_dir"));

    private void ShowStatus(string message)
    {
        FeedbackPill.Visibility = Visibility.Visible;
        FeedbackPill.Background = (System.Windows.Media.Brush)FindResource("PinSuccessSoftBrush");
        FeedbackBanner.Foreground = (System.Windows.Media.Brush)FindResource("PinSuccessBrush");
        FeedbackBanner.Text = message;
    }

    private void ShowError(string message)
    {
        FeedbackPill.Visibility = Visibility.Visible;
        FeedbackPill.Background = (System.Windows.Media.Brush)FindResource("PinDangerSoftBrush");
        FeedbackBanner.Foreground = (System.Windows.Media.Brush)FindResource("PinDangerBrush");
        FeedbackBanner.Text = message;
    }
}
