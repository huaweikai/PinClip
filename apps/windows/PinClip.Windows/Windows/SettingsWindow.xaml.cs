using System.Diagnostics;
using System.ComponentModel;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using Microsoft.Win32;
using PinClip.Windows.Controls;
using PinClip.Windows.Core;
using PinClip.Windows.Generated;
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
    private readonly WindowAnimator _animator;
    private bool _suppressEvents;
    private bool _hasPlayedEntrance;
    private string? _expandedPluginId;
    private List<TranslatorPluginView> _lastPlugins = [];
    private System.Windows.Controls.TextBox? _pulsingRecorder;
    private LinearGradientBrush? _aboutAuroraBrush;
    private bool _backupBusy;
    private List<PackStatus> _packs = [];
    private bool _packsBusy;
    private bool _backupUiLoading;
    private ClipboardSettings? _savedClipboardSettings;
    private ShortcutConfig? _savedShortcuts;
    private BackupConfig? _savedBackupSettings;
    private long _backupVersionsRequest;
    private bool _closeConfirmed;
    private List<string> _ignoredApps = [];
    private List<KnownAppItem> _knownApps = [];
    private List<GlossaryEntry> _glossaryEntries = [];
    private const int HistoryListLimit = 200;
    private readonly System.Windows.Threading.DispatcherTimer _historySearchDebounce;
    private bool _suppressHistorySearchEvents;
    private bool _suppressHistoryFilterEvents;
    private string _historyFilter = "all";
    private string _historyAppliedQuery = string.Empty;
    private TranslateHistoryItem? _previewHistoryItem;

    public SettingsWindow(PinClipClient core, GlobalHotkeyService hotkeys)
    {
        InitializeComponent();
        Win32Interop.ConfigureCustomChrome(this, Win32Interop.DWMSBT_TABBEDWINDOW);
        _core = core;
        _hotkeys = hotkeys;
        _animator = new WindowAnimator(this);
        _core.HistoryChanged += OnTranslationHistoryChanged;
        _core.PluginDebugLogChanged += OnPluginDebugLogChanged;

        _historySearchDebounce = new System.Windows.Threading.DispatcherTimer
        {
            Interval = TimeSpan.FromMilliseconds(150)
        };
        _historySearchDebounce.Tick += (_, _) =>
        {
            _historySearchDebounce.Stop();
            ApplyHistoryQuery();
        };
        PreviewKeyDown += SettingsWindow_PreviewKeyDown;

        MotionSegment.SelectionChanged += key =>
        {
            if (_suppressEvents) return;
            try
            {
                var saved = _core.SetMotionLevel(key);
                PinMotion.ApplyLevel(saved);
                ShowStatus(L10n.SettingsStatusMotionUpdated);
            }
            catch (Exception ex) { ShowError(ex.Message); }
        };

        HistoryFilterSegment.SelectionChanged += key =>
        {
            if (_suppressHistoryFilterEvents) return;
            _historyFilter = key;
            RefreshHistory();
        };

        RefreshNavBadges();
        BuildPresetButtons();
        LoadAllState();
        RefreshLocalizedText();
        LoadBackupConfigIntoUi();
        TrackDraftChanges();
        UpdateDraftIndicators();
    }

    private void Window_Loaded(object sender, RoutedEventArgs e)
    {
        Win32Interop.ApplyWin11Chrome(this, ThemeService.IsDark, Win32Interop.DWMSBT_TABBEDWINDOW);
        ThemeService.ThemeChanged += RefreshNavBadges;
        if (!_hasPlayedEntrance)
        {
            _hasPlayedEntrance = true;
            _animator.AnimateIn(RootGrid);
        }
    }

    protected override void OnClosed(EventArgs e)
    {
        ThemeService.ThemeChanged -= RefreshNavBadges;
        _core.HistoryChanged -= OnTranslationHistoryChanged;
        _core.PluginDebugLogChanged -= OnPluginDebugLogChanged;
        _historySearchDebounce?.Stop();
        StopRecorderPulse();
        StopAboutAuroraFlow();
        base.OnClosed(e);
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        if (!_closeConfirmed && !ConfirmClose()) e.Cancel = true;
        base.OnClosing(e);
    }

    internal bool ConfirmClose() =>
        !HasUnsavedChanges || System.Windows.MessageBox.Show(
            this, L10n.SettingsDiscardChangesMessage, L10n.SettingsDiscardChangesTitle,
            MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes;

    internal void CloseAfterConfirmation()
    {
        _closeConfirmed = true;
        Close();
    }

    private bool HasUnsavedChanges => ClipboardDraftChanged || ShortcutsDraftChanged || BackupDraftChanged;

    private bool ClipboardDraftChanged => _savedClipboardSettings is { } saved &&
        ((IgnoreConcealedCheck.IsChecked == true) != saved.IgnoreConcealed ||
         (IgnoreSecretsCheck.IsChecked == true) != saved.IgnoreSecrets ||
         (IndexImageOcrCheck.IsChecked == true) != saved.IndexImageOcr ||
         !_ignoredApps.SequenceEqual(saved.IgnoredApps ?? []) ||
         !string.IsNullOrWhiteSpace(IgnoredAppInputBox.Text) ||
         MaxItemsBox.Text.Trim() != saved.MaxItems.ToString() ||
         RetentionDaysBox.Text.Trim() != saved.RetentionDays.ToString());

    private bool ShortcutsDraftChanged => _savedShortcuts is { } saved &&
        (ScClipboardBox.Text.Trim() != saved.Clipboard || ScTranslateBox.Text.Trim() != saved.Translate ||
         ScShotAnnotateBox.Text.Trim() != saved.Screenshot || ScPinClipboardBox.Text.Trim() != saved.PinClipboard);

    private bool BackupDraftChanged
    {
        get
        {
            if (_savedBackupSettings is not { } saved) return false;
            var draft = ReadBackupConfigFromUi();
            return !SameBackupDestination(draft, saved) || draft.IncludeImages != saved.IncludeImages ||
                   draft.AutoEnabled != saved.AutoEnabled || draft.AutoIntervalMinutes != saved.AutoIntervalMinutes ||
                   draft.VersionCount != saved.VersionCount || draft.SavePassphrase != saved.SavePassphrase ||
                   (draft.SavePassphrase && !string.IsNullOrEmpty(BackupPassphraseBox.Password));
        }
    }

    private bool BackupDestinationChanged => _savedBackupSettings is { } saved &&
        !SameBackupDestination(ReadBackupConfigFromUi(), saved);

    private static bool SameBackupDestination(BackupConfig left, BackupConfig right) =>
        left.Url == right.Url && left.Username == right.Username &&
        left.Password == right.Password && left.RemoteDir == right.RemoteDir;

    private void TrackDraftChanges()
    {
        foreach (var field in new[] { MaxItemsBox, RetentionDaysBox, IgnoredAppInputBox,
                     ScClipboardBox, ScTranslateBox, ScShotAnnotateBox, ScPinClipboardBox,
                     BackupUrlBox, BackupUserBox, BackupRemoteDirBox })
            field.TextChanged += (_, _) => UpdateDraftIndicators();

        foreach (var field in new[] { BackupPasswordBox, BackupPassphraseBox })
            field.PasswordChanged += (_, _) => UpdateDraftIndicators();

        foreach (var check in new[] { IgnoreConcealedCheck, IgnoreSecretsCheck, IndexImageOcrCheck,
                     BackupImagesCheck, BackupAutoCheck, BackupSavePassphraseCheck })
        {
            check.Checked += (_, _) => UpdateDraftIndicators();
            check.Unchecked += (_, _) => UpdateDraftIndicators();
        }

        foreach (var combo in new[] { BackupIntervalCombo, BackupVersionsCombo })
            combo.SelectionChanged += (_, _) => UpdateDraftIndicators();

        BackupAutoCheck.Click += (_, _) => RefreshBackupStateUi();
        BackupSavePassphraseCheck.Click += (_, _) => RefreshBackupStateUi();
    }

    private void UpdateDraftIndicators()
    {
        if (_suppressEvents || _backupUiLoading) return;
        UnsavedDraftStatus.Visibility = HasUnsavedChanges ? Visibility.Visible : Visibility.Collapsed;
        SaveBackupBtn.IsEnabled = BackupDraftChanged && !_backupBusy;
        bool changedDestination = BackupDestinationChanged;
        BackupRestoreVersionCombo.IsEnabled = !changedDestination && !_backupBusy;
        BackupRestoreBtn.IsEnabled = !changedDestination && !_backupBusy;
        BackupRestoreBtn.ToolTip = changedDestination ? L10n.SettingsBackupSaveDestinationFirst : null;
    }

    private void RefreshNavBadges()
    {
        NavGeneralBadge.Background = PinBrushes.Aurora();
        NavClipboardBadge.Background = PinBrushes.Soft(DesignTokens.ContentType.Image, 1.0);
        NavShortcutsBadge.Background = PinBrushes.Soft(DesignTokens.ContentType.Code, 1.0);
        NavPluginsBadge.Background = PinBrushes.Soft(DesignTokens.ContentType.File, 1.0);
        NavHistoryBadge.Background = PinBrushes.Soft(DesignTokens.ContentType.Text, 1.0);
        NavAboutBadge.Background = PinBrushes.Soft(DesignTokens.ContentType.Link, 1.0);
        NavBackupBadge.Background = PinBrushes.Soft(DesignTokens.ContentType.Image, 1.0);
        AboutVersionBadge.Background = PinBrushes.Aurora();
        UpdateAboutHeroBrush(isVisible: TabAbout.Visibility == Visibility.Visible);
    }

    private static string GetDisplayVersion()
    {
        var asmVer = Assembly.GetExecutingAssembly()
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?
            .InformationalVersion;
        if (!string.IsNullOrWhiteSpace(asmVer))
        {
            var clean = asmVer.Split('+')[0].Trim().TrimStart('v', 'V');
            if (!string.IsNullOrWhiteSpace(clean))
                return $"v{clean}";
        }
        return AppInfo.DisplayVersion;
    }

    private static string GetPlatformSummary()
    {
        var os = Environment.OSVersion.Version;
        var arch = RuntimeInformation.OSArchitecture.ToString().ToLowerInvariant();
        return $"Windows {os.Major}.{os.Minor}.{os.Build} ({arch})";
    }

    private void UpdateAboutHeroBrush(bool isVisible)
    {
        StopAboutAuroraFlow();
        var brush = PinBrushes.AuroraAnimatable();
        brush.Opacity = ThemeService.IsDark ? 0.22 : 0.14;
        AboutHeroCard.Background = brush;
        _aboutAuroraBrush = brush;

        if (isVisible && PinMotion.AllowsLoops)
        {
            var startAnim = new PointAnimation(
                new System.Windows.Point(0, 0),
                new System.Windows.Point(0.35, 1.0),
                new Duration(TimeSpan.FromSeconds(7.5)))
            {
                AutoReverse = true,
                RepeatBehavior = RepeatBehavior.Forever,
                EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
            };
            var endAnim = new PointAnimation(
                new System.Windows.Point(1, 1),
                new System.Windows.Point(0.65, 0.0),
                new Duration(TimeSpan.FromSeconds(7.5)))
            {
                AutoReverse = true,
                RepeatBehavior = RepeatBehavior.Forever,
                EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
            };
            brush.BeginAnimation(LinearGradientBrush.StartPointProperty, startAnim);
            brush.BeginAnimation(LinearGradientBrush.EndPointProperty, endAnim);
        }
    }

    private void StopAboutAuroraFlow()
    {
        if (_aboutAuroraBrush is not null)
        {
            _aboutAuroraBrush.BeginAnimation(LinearGradientBrush.StartPointProperty, null);
            _aboutAuroraBrush.BeginAnimation(LinearGradientBrush.EndPointProperty, null);
            _aboutAuroraBrush = null;
        }
    }

    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Close();

    private void QuickClipboard_Click(object sender, RoutedEventArgs e) => App.CurrentApp.ToggleClipboardWindow();
    private void QuickTranslate_Click(object sender, RoutedEventArgs e) => App.CurrentApp.OpenTranslateEmpty();
    private void QuickShotTranslate_Click(object sender, RoutedEventArgs e) => App.CurrentApp.StartScreenshotFlow("translate");
    private void QuickScreenshot_Click(object sender, RoutedEventArgs e) => App.CurrentApp.StartScreenshotFlow("annotate");

    public void RefreshLocalizedText()
    {
        var displayVersion = GetDisplayVersion();
        Title = L10n.SettingsWindowTitle;
        SubtitleText.Text = $"{L10n.SettingsWindowsSubtitle} · {displayVersion}";
        NavGeneralLabel.Text = L10n.SettingsTabGeneral;
        NavClipboardLabel.Text = L10n.SettingsTabClipboard;
        NavShortcutsLabel.Text = L10n.SettingsTabShortcuts;
        NavPluginsLabel.Text = L10n.SettingsTabPlugins;
        NavHistoryLabel.Text = L10n.SettingsTabHistory;
        NavAboutLabel.Text = L10n.SettingsTabAbout;
        NavBackupLabel.Text = L10n.SettingsTabBackup;
        OpenDataDirLabel.Text = L10n.CommonDataFolder;

        GeneralHeading.Text = L10n.SettingsHeadingGeneral;
        QuickLaunchTitle.Text = L10n.SettingsQuickLaunch;
        QuickClipText.Text = L10n.SettingsQuickClipboard;
        QuickTransText.Text = L10n.SettingsQuickTranslate;
        QuickShotTransText.Text = L10n.SettingsQuickOcrTranslate;
        QuickShotText.Text = L10n.SettingsQuickScreenshot;
        PrefsTitle.Text = L10n.SettingsSectionPreferences;

        AutostartTitle.Text = L10n.SettingsAutostartTitle;
        AutostartDesc.Text = L10n.SettingsAutostartDesc;
        LangTitle.Text = L10n.SettingsLangTitle;
        LangDesc.Text = L10n.SettingsLangDesc;
        ThemeTitle.Text = L10n.SettingsThemeTitle;
        ThemeDesc.Text = L10n.SettingsThemeDesc;
        MotionTitle.Text = L10n.SettingsMotionTitle;
        MotionDesc.Text = L10n.SettingsMotionDesc;
        PinGlowTitle.Text = L10n.SettingsPinGlowTitle;
        PinGlowDesc.Text = L10n.SettingsPinGlowDesc;
        PrivacyAvatarsTitle.Text = L10n.SettingsPrivacyAvatarsTitle;
        PrivacyAvatarsDesc.Text = L10n.SettingsPrivacyAvatarsDesc;

        PacksCaption.Text = L10n.SettingsPacksCaption;
        PacksImportBtn.Content = L10n.SettingsPacksImport;
        PacksOpenReleasesBtn.Content = L10n.SettingsPacksReleases;
        PacksHintText.Text = L10n.SettingsPacksHint;
        RenderPacks(_packs);

        ClipboardHeading.Text = L10n.SettingsHeadingClipboard;
        ConcealedTitle.Text = L10n.SettingsClipConcealedTitle;
        ConcealedDesc.Text = L10n.SettingsClipConcealedDesc;
        SecretsTitle.Text = L10n.SettingsClipSecretsTitle;
        SecretsDesc.Text = L10n.SettingsClipSecretsDesc;
        ImageOcrTitle.Text = L10n.SettingsClipImageOcrTitle;
        ImageOcrDesc.Text = L10n.SettingsClipImageOcrDesc;
        IgnoredAppsTitle.Text = L10n.SettingsClipIgnoredAppsTitle;
        IgnoredAppsDesc.Text = L10n.SettingsClipIgnoredAppsDesc;
        IgnoredAppInputBox.ToolTip = L10n.SettingsClipIgnoredAppsPlaceholder;
        AddIgnoredAppBtn.Content = L10n.SettingsClipIgnoredAppsAdd;
        IgnoredAppsEmptyText.Text = L10n.SettingsClipIgnoredAppsEmpty;
        KnownAppsHintText.Text = L10n.SettingsClipIgnoredAppsRecent;
        MaxItemsTitle.Text = L10n.SettingsClipMaxTitle;
        MaxItemsDesc.Text = L10n.SettingsClipMaxDesc;
        RetentionTitle.Text = L10n.SettingsClipDaysTitle;
        RetentionDesc.Text = L10n.SettingsClipDaysDesc;
        SaveClipboardBtn.Content = L10n.SettingsClipSave;
        ClearUnpinnedBtn.Content = L10n.SettingsClipClear;

        ShortcutsHeading.Text = L10n.SettingsTabShortcuts;
        ShortcutsSub.Text = L10n.SettingsSectionShortcuts;
        ScClipboardLabel.Text = L10n.MenuClipboard;
        ScClipboardHint.Text = L10n.SettingsScClipboardDesc;
        ScTranslateLabel.Text = L10n.MenuTranslate;
        ScTranslateHint.Text = L10n.SettingsScTranslateDesc;
        ScShotAnnotateLabel.Text = L10n.MenuScreenshotPin;
        ScShotAnnotateHint.Text = L10n.SettingsScScreenshotDesc;
        ScPinClipboardLabel.Text = L10n.SettingsScPinClipboardTitle;
        ScPinClipboardHint.Text = L10n.SettingsScPinClipboardDesc;
        SaveShortcutsBtn.Content = L10n.SettingsScSave;
        ResetShortcutsBtn.Content = L10n.SettingsScReset;

        PluginsHeading.Text = L10n.SettingsTabPlugins;
        PluginDebugLogToggleLabel.Text = L10n.SettingsPluginDebugLogToggle;
        PluginDebugLogTitle.Text = L10n.SettingsPluginDebugLogSection;
        PluginDebugLogDesc.Text = L10n.SettingsPluginDebugLogDesc;
        PluginDebugLogCopyBtn.Content = L10n.SettingsPluginDebugLogCopy;
        PluginDebugLogClearBtn.Content = L10n.SettingsPluginDebugLogClear;
        ReloadPluginsLabel.Text = L10n.CommonReload;
        OpenPluginsDirLabel.Text = L10n.CommonFolder;
        GlossaryTitle.Text = L10n.SettingsGlossarySection;
        GlossaryDesc.Text = L10n.SettingsGlossaryDesc;
        GlossarySourceBox.ToolTip = L10n.SettingsGlossarySourcePlaceholder;
        GlossaryTargetBox.ToolTip = L10n.SettingsGlossaryTargetPlaceholder;
        GlossaryAddBtn.Content = L10n.SettingsGlossaryAdd;
        GlossaryEmptyText.Text = L10n.SettingsGlossaryEmpty;
        CustomPluginTitle.Text = L10n.SettingsSectionInstallPlugin;
        InstallPluginBtn.Content = L10n.SettingsPluginInstall;

        BackupHeading.Text = L10n.SettingsTabBackup;
        BackupSub.Text = L10n.SettingsBackupSubtitle;
        BackupServerCaption.Text = L10n.SettingsBackupSectionServer;
        BackupUrlTitle.Text = L10n.SettingsBackupUrlTitle;
        BackupUrlBox.ToolTip = L10n.SettingsBackupUrlPlaceholder;
        BackupUserTitle.Text = L10n.SettingsBackupUserTitle;
        BackupPasswordTitle.Text = L10n.SettingsBackupPasswordTitle;
        BackupRemoteDirTitle.Text = L10n.SettingsBackupRemoteDirTitle;
        BackupRemoteDirBox.ToolTip = L10n.SettingsBackupRemoteDirPlaceholder;
        BackupOptionsCaption.Text = L10n.SettingsBackupSectionOptions;
        BackupImagesCheck.Content = L10n.SettingsBackupImagesTitle;
        BackupImagesDesc.Text = L10n.SettingsBackupImagesDesc;
        BackupPassphraseTitle.Text = L10n.SettingsBackupPassphraseTitle;
        BackupAutoCaption.Text = L10n.SettingsBackupSectionAuto;
        BackupAutoCheck.Content = L10n.SettingsBackupAutoEnable;
        BackupAutoDesc.Text = L10n.SettingsBackupAutoDesc;
        BackupIntervalTitle.Text = L10n.SettingsBackupAutoInterval;
        BackupVersionsTitle.Text = L10n.SettingsBackupAutoVersions;
        BackupAutoUnencryptedHint.Text = L10n.SettingsBackupAutoUnencryptedHint;
        BackupSavePassphraseCheck.Content = L10n.SettingsBackupSavePassphrase;
        BackupSavePassphraseDesc.Text = L10n.SettingsBackupSavePassphraseDesc;
        BackupRestoreVersionTitle.Text = L10n.SettingsBackupRestoreVersionTitle;
        var curInterval = uint.TryParse((BackupIntervalCombo.SelectedItem as ChoiceItem)?.Value, out var iv) ? iv : 1440u;
        var curVersions = uint.TryParse((BackupVersionsCombo.SelectedItem as ChoiceItem)?.Value, out var vc) ? vc : 5u;
        PopulateBackupPreferenceCombos(curInterval, curVersions);
        RefreshBackupStateUi();
        BackupRunBtn.Content = L10n.SettingsBackupRun;
        BackupRestoreBtn.Content = L10n.SettingsBackupRestore;
        SaveBackupBtn.Content = L10n.SettingsBackupSaveSettings;
        UnsavedDraftStatus.Text = L10n.SettingsUnsavedChanges;

        AboutHeading.Text = L10n.SettingsTabAbout;        AboutVersionBadgeText.Text = displayVersion;
        AboutTaglineText.Text = L10n.AboutTagline;
        CopyVersionLabel.Text = L10n.AboutCopyVersion;
        OpenRepoLabel.Text = L10n.AboutOpenRepo;
        AboutOpenDataLabel.Text = L10n.AboutOpenData;
        AboutInfoSectionTitle.Text = L10n.AboutSectionInfo;
        AboutVersionRowTitle.Text = L10n.AboutVersion;
        AboutVersionRowValue.Text = displayVersion;
        AboutCoreRowTitle.Text = L10n.AboutCoreEngine;
        AboutCoreRowValue.Text = L10n.AboutCoreValue;
        AboutPlatformRowTitle.Text = L10n.AboutPlatform;
        AboutPlatformRowValue.Text = GetPlatformSummary();
        AboutLicenseRowTitle.Text = L10n.AboutLicense;
        AboutLicenseRowValue.Text = L10n.AboutLicenseValue;
        AboutCopyrightText.Text = L10n.AboutCopyright;

        HistoryHeading.Text = L10n.SettingsTabHistory;
        HistorySub.Text = L10n.SettingsHistorySubtitle;
        HistorySearchPlaceholder.Text = L10n.SettingsHistorySearchPlaceholder;
        ExportHistoryMdBtn.Content = L10n.SettingsHistoryExportMd;
        ExportHistoryCsvBtn.Content = L10n.SettingsHistoryExportCsv;
        ClearHistoryBtn.Content = L10n.SettingsHistoryClearUnstarred;
        _suppressHistoryFilterEvents = true;
        HistoryFilterSegment.SetItems([
            new PinSegmentItem("all", L10n.SettingsHistoryFilterAll),
            new PinSegmentItem("starred", L10n.SettingsHistoryFilterStarred),
        ]);
        HistoryFilterSegment.SelectedKey = _historyFilter;
        _suppressHistoryFilterEvents = false;
        HistoryPreviewTitle.Text = L10n.SettingsHistoryPreviewTitle;
        HistoryPreviewCopyOrigBtn.Content = L10n.SettingsHistoryCopyOrig;
        HistoryPreviewCopyTransBtn.Content = L10n.SettingsHistoryCopyTrans;
        HistoryPreviewCloseTextBtn.Content = L10n.CommonClose;
        HistoryEmptyText.Text = L10n.SettingsHistoryEmpty;

        PopulateCombos(_core.GetAppSettings());
        RenderPlugins(_core.ListTranslatorPlugins());
        RefreshGlossaryUi();
        RefreshPluginDebugLogs();
        RefreshHistory();
        if (_previewHistoryItem is { } previewItem)
        {
            OpenHistoryPreview(previewItem);
        }
    }

    private void LoadAllState()
    {
        bool keepClipboardDraft = ClipboardDraftChanged;
        bool keepShortcutsDraft = ShortcutsDraftChanged;
        _suppressEvents = true;
        var appSettings = _core.GetAppSettings();
        AutostartCheck.IsChecked = Win32Interop.GetAutostartEnabled();
        PinGlowCheck.IsChecked = appSettings.PinFocusGlow;
        PrivacyAvatarsCheck.IsChecked = appSettings.PrivacyRedactAvatars;
        PopulateCombos(appSettings);

        _savedClipboardSettings = appSettings.Clipboard;
        if (!keepClipboardDraft)
        {
            IgnoreConcealedCheck.IsChecked = appSettings.Clipboard.IgnoreConcealed;
            IgnoreSecretsCheck.IsChecked = appSettings.Clipboard.IgnoreSecrets;
            IndexImageOcrCheck.IsChecked = appSettings.Clipboard.IndexImageOcr;
            _ignoredApps = appSettings.Clipboard.IgnoredApps?.ToList() ?? [];
            MaxItemsBox.Text = appSettings.Clipboard.MaxItems.ToString();
            RetentionDaysBox.Text = appSettings.Clipboard.RetentionDays.ToString();
        }
        RefreshKnownAppsAndChips();

        ApplyShortcutsToUi(_core.GetShortcuts(), keepShortcutsDraft);
        RenderPlugins(_core.ListTranslatorPlugins());
        RefreshPluginDebugLogs();
        RefreshPacks();
        _suppressEvents = false;
        UpdateDraftIndicators();
    }

    private void ApplyShortcutsToUi(ShortcutConfig shortcuts, bool keepDraft = false)
    {
        _savedShortcuts = shortcuts;
        if (!keepDraft)
        {
            ScClipboardBox.Text = shortcuts.Clipboard;
            ScTranslateBox.Text = shortcuts.Translate;
            ScShotAnnotateBox.Text = shortcuts.Screenshot;
            ScPinClipboardBox.Text = shortcuts.PinClipboard;
        }

        QuickClipHint.Text = shortcuts.Clipboard;
        QuickTransHint.Text = shortcuts.Translate;
        QuickShotTransHint.Text = "OCR";
        QuickShotHint.Text = shortcuts.Screenshot;
        UpdateDraftIndicators();
    }

    private void PopulateCombos(AppSettingsSnapshot settings)
    {
        bool prev = _suppressEvents;
        _suppressEvents = true;

        LanguageCombo.Items.Clear();
        LanguageCombo.Items.Add(new ChoiceItem("auto", L10n.SettingsLangAuto));
        LanguageCombo.Items.Add(new ChoiceItem("zh-CN", "简体中文"));
        LanguageCombo.Items.Add(new ChoiceItem("en", "English"));
        SelectComboByValue(LanguageCombo, settings.Language);

        ThemeCombo.Items.Clear();
        ThemeCombo.Items.Add(new ChoiceItem("auto", L10n.SettingsThemeAuto));
        ThemeCombo.Items.Add(new ChoiceItem("light", L10n.SettingsThemeLight));
        ThemeCombo.Items.Add(new ChoiceItem("dark", L10n.SettingsThemeDark));
        SelectComboByValue(ThemeCombo, settings.Theme);

        MotionSegment.SetItems([
            new PinSegmentItem("full", L10n.SettingsMotionFull),
            new PinSegmentItem("simplified", L10n.SettingsMotionSimplified),
            new PinSegmentItem("off", L10n.SettingsMotionOff),
        ]);
        MotionSegment.SelectedKey = settings.MotionLevel;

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
        TabHistory.Visibility = tag == "history" ? Visibility.Visible : Visibility.Collapsed;
        TabBackup.Visibility = tag == "backup" ? Visibility.Visible : Visibility.Collapsed;
        TabAbout.Visibility = tag == "about" ? Visibility.Visible : Visibility.Collapsed;

        if (tag == "clipboard")
        {
            RefreshKnownAppsAndChips();
        }
        if (tag == "history")
        {
            RefreshHistory();
        }
        if (tag == "backup" && _savedBackupSettings is null)
        {
            LoadBackupConfigIntoUi();
        }

        UpdateAboutHeroBrush(isVisible: tag == "about");

        FrameworkElement? active = tag switch
        {
            "clipboard" => TabClipboard,
            "shortcuts" => TabShortcuts,
            "plugins" => TabPlugins,
            "history" => TabHistory,
            "backup" => TabBackup,
            "about" => TabAbout,
            _ => TabGeneral
        };
        if (active is not null && IsLoaded)
        {
            PinMotion.SlideIn(active, 8, 0, PinMotion.Normal, PinMotion.Gentle());
        }
    }

    private void AutostartCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents) return;
        Win32Interop.SetAutostartEnabled(AutostartCheck.IsChecked == true);
        ShowStatus(L10n.SettingsStatusAutostartUpdated);
    }

    private void LanguageCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressEvents || LanguageCombo.SelectedItem is not ChoiceItem item) return;
        try
        {
            var res = _core.SetLanguage(item.Value);
            I18n.SetLocale(res.ResolvedLocale);
            ShowStatus(L10n.SettingsStatusLanguageUpdated);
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
            ShowStatus(L10n.SettingsStatusThemeUpdated);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void PinGlowCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents) return;
        try
        {
            bool saved = _core.SetPinFocusGlow(PinGlowCheck.IsChecked == true);
            PinWindow.FocusGlowEnabled = saved;
            ShowStatus(L10n.SettingsStatusPinGlowUpdated);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void PrivacyAvatarsCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents) return;
        try
        {
            _core.SetPrivacyRedactAvatars(PrivacyAvatarsCheck.IsChecked == true);
            ShowStatus(L10n.SettingsStatusPrivacyAvatarsUpdated);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void RefreshKnownAppsAndChips()
    {
        try
        {
            _knownApps = _core.ListKnownClipboardApps();
        }
        catch
        {
            _knownApps = [];
        }
        RenderIgnoredAppsUi();
    }

    private bool IsKnownAppIgnored(KnownAppItem app)
    {
        string fileName = System.IO.Path.GetFileName(app.Id);
        string fileStem = System.IO.Path.GetFileNameWithoutExtension(app.Id);
        return _ignoredApps.Any(rule =>
            string.Equals(rule, app.Id, StringComparison.OrdinalIgnoreCase)
            || string.Equals(rule, app.Name, StringComparison.OrdinalIgnoreCase)
            || (!string.IsNullOrEmpty(fileName) && string.Equals(rule, fileName, StringComparison.OrdinalIgnoreCase))
            || (!string.IsNullOrEmpty(fileStem) && string.Equals(rule, fileStem, StringComparison.OrdinalIgnoreCase)));
    }

    private void AddIgnoredApp(string raw)
    {
        string trimmed = raw.Trim();
        if (string.IsNullOrEmpty(trimmed)) return;
        if (!_ignoredApps.Any(r => string.Equals(r, trimmed, StringComparison.OrdinalIgnoreCase)))
        {
            _ignoredApps.Add(trimmed);
        }
        IgnoredAppInputBox.Text = string.Empty;
        RenderIgnoredAppsUi();
    }

    private void ToggleKnownAppIgnored(KnownAppItem app)
    {
        if (IsKnownAppIgnored(app))
        {
            string fileName = System.IO.Path.GetFileName(app.Id);
            string fileStem = System.IO.Path.GetFileNameWithoutExtension(app.Id);
            _ignoredApps.RemoveAll(rule =>
                string.Equals(rule, app.Id, StringComparison.OrdinalIgnoreCase)
                || string.Equals(rule, app.Name, StringComparison.OrdinalIgnoreCase)
                || (!string.IsNullOrEmpty(fileName) && string.Equals(rule, fileName, StringComparison.OrdinalIgnoreCase))
                || (!string.IsNullOrEmpty(fileStem) && string.Equals(rule, fileStem, StringComparison.OrdinalIgnoreCase)));
        }
        else
        {
            string exeName = System.IO.Path.GetFileName(app.Id);
            string preferred = !string.IsNullOrEmpty(exeName) ? exeName : (!string.IsNullOrEmpty(app.Name) ? app.Name : app.Id);
            if (!string.IsNullOrEmpty(preferred))
            {
                _ignoredApps.Add(preferred);
            }
        }
        RenderIgnoredAppsUi();
    }

    private void RenderIgnoredAppsUi()
    {
        IgnoredAppsWrap.Children.Clear();
        IgnoredAppsEmptyText.Visibility = _ignoredApps.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        IgnoredAppsWrap.Visibility = _ignoredApps.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (var entry in _ignoredApps)
        {
            string captured = entry;
            var chip = new Border
            {
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(9, 4, 7, 4),
                Margin = new Thickness(0, 0, 6, 6),
                BorderThickness = new Thickness(1),
            };
            chip.SetResourceReference(Border.BackgroundProperty, "PinDangerSoftBrush");
            chip.SetResourceReference(Border.BorderBrushProperty, "PinDangerBrush");

            var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var label = new TextBlock
            {
                Text = captured,
                ToolTip = captured,
                MaxWidth = DesignTokens.Space.S8 * 8,
                TextTrimming = TextTrimming.CharacterEllipsis,
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 6, 0),
            };
            label.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");

            var removeBtn = new System.Windows.Controls.Button
            {
                Content = "×",
                FontSize = 12.5,
                FontWeight = FontWeights.Bold,
                Padding = new Thickness(2, 0, 2, 0),
                Background = System.Windows.Media.Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Cursor = System.Windows.Input.Cursors.Hand,
                VerticalAlignment = VerticalAlignment.Center,
            };
            removeBtn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, "PinTextSecondaryBrush");
            removeBtn.Click += (_, _) =>
            {
                _ignoredApps.RemoveAll(r => string.Equals(r, captured, StringComparison.OrdinalIgnoreCase));
                RenderIgnoredAppsUi();
            };

            row.Children.Add(label);
            row.Children.Add(removeBtn);
            chip.Child = row;
            IgnoredAppsWrap.Children.Add(chip);
        }

        KnownAppsWrap.Children.Clear();
        KnownAppsSection.Visibility = _knownApps.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        foreach (var app in _knownApps)
        {
            var captured = app;
            bool selected = IsKnownAppIgnored(captured);
            var btn = new System.Windows.Controls.Button
            {
                Content = selected ? $"✓ {captured.Name}" : $"+ {captured.Name}",
                ToolTip = captured.Id,
                FontSize = 11.5,
                Padding = new Thickness(9, 4, 9, 4),
                Margin = new Thickness(0, 0, 6, 6),
                BorderThickness = new Thickness(1),
                Cursor = System.Windows.Input.Cursors.Hand,
            };
            btn.SetResourceReference(System.Windows.Controls.Control.BackgroundProperty, selected ? "PinDangerSoftBrush" : "PinCardRestBrush");
            btn.SetResourceReference(System.Windows.Controls.Control.BorderBrushProperty, selected ? "PinDangerBrush" : "PinBorderBrush");
            btn.SetResourceReference(System.Windows.Controls.Control.ForegroundProperty, selected ? "PinDangerBrush" : "PinTextSecondaryBrush");
            btn.Click += (_, _) => ToggleKnownAppIgnored(captured);
            KnownAppsWrap.Children.Add(btn);
        }
        UpdateDraftIndicators();
    }

    private void AddIgnoredAppBtn_Click(object sender, RoutedEventArgs e)
        => AddIgnoredApp(IgnoredAppInputBox.Text);

    private void IgnoredAppInputBox_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            AddIgnoredApp(IgnoredAppInputBox.Text);
        }
    }

    private void SaveClipboardBtn_Click(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrWhiteSpace(IgnoredAppInputBox.Text))
        {
            AddIgnoredApp(IgnoredAppInputBox.Text);
        }
        if (!uint.TryParse(MaxItemsBox.Text.Trim(), out var maxItems)
            || !uint.TryParse(RetentionDaysBox.Text.Trim(), out var retentionDays))
        {
            ShowError(L10n.SettingsErrorInvalidInteger);
            return;
        }

        try
        {
            var saved = _core.SaveClipboardSettings(new ClipboardSettings
            {
                IgnoreConcealed = IgnoreConcealedCheck.IsChecked == true,
                IgnoreSecrets = IgnoreSecretsCheck.IsChecked == true,
                IndexImageOcr = IndexImageOcrCheck.IsChecked == true,
                IgnoredApps = _ignoredApps.ToList(),
                MaxItems = maxItems,
                RetentionDays = retentionDays
            });
            _savedClipboardSettings = saved;
            IgnoreConcealedCheck.IsChecked = saved.IgnoreConcealed;
            IgnoreSecretsCheck.IsChecked = saved.IgnoreSecrets;
            IndexImageOcrCheck.IsChecked = saved.IndexImageOcr;
            _ignoredApps = saved.IgnoredApps?.ToList() ?? [];
            MaxItemsBox.Text = saved.MaxItems.ToString();
            RetentionDaysBox.Text = saved.RetentionDays.ToString();
            RenderIgnoredAppsUi();
            ShowStatus(L10n.SettingsStatusClipboardSaved);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ClearUnpinnedBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            _core.ClearUnpinnedClipboard();
            ShowStatus(L10n.SettingsStatusClipboardCleared);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ShortcutBox_GotFocus(object sender, RoutedEventArgs e)
    {
        _hotkeys.SetPaused(true);
        StopRecorderPulse();
        if (sender is System.Windows.Controls.TextBox tb && PinMotion.AllowsLoops)
        {
            _pulsingRecorder = tb;
            var anim = new DoubleAnimationUsingKeyFrames
            {
                Duration = PinMotion.Skeleton,
                RepeatBehavior = RepeatBehavior.Forever
            };
            anim.KeyFrames.Add(new EasingDoubleKeyFrame(0.62, KeyTime.FromPercent(0.0)));
            anim.KeyFrames.Add(new EasingDoubleKeyFrame(1.0, KeyTime.FromPercent(0.5)));
            anim.KeyFrames.Add(new EasingDoubleKeyFrame(0.62, KeyTime.FromPercent(1.0)));
            tb.BeginAnimation(OpacityProperty, anim);
        }
    }

    private void ShortcutBox_LostFocus(object sender, RoutedEventArgs e)
    {
        _hotkeys.SetPaused(false);
        StopRecorderPulse();
    }

    private void StopRecorderPulse()
    {
        if (_pulsingRecorder is null) return;
        _pulsingRecorder.BeginAnimation(OpacityProperty, null);
        _pulsingRecorder.Opacity = 1.0;
        _pulsingRecorder = null;
    }

    private void ShortcutBox_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Tab && (Keyboard.Modifiers == ModifierKeys.None || Keyboard.Modifiers == ModifierKeys.Shift)) return;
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

        string candidate = string.Join("+", parts);
        var others = new[] { ScClipboardBox, ScTranslateBox, ScShotAnnotateBox, ScPinClipboardBox };
        foreach (var other in others)
        {
            if (!ReferenceEquals(other, tb)
                && string.Equals(other.Text.Trim(), candidate, StringComparison.OrdinalIgnoreCase))
            {
                PinMotion.Shake(tb, 5.0);
                ShowError(L10n.SettingsScConflict);
                return;
            }
        }

        tb.Text = candidate;
        PinMotion.Pop(tb, 1.06, PinMotion.Normal, PinMotion.Bouncy());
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
                Screenshot = ScShotAnnotateBox.Text.Trim(),
                PinClipboard = ScPinClipboardBox.Text.Trim()
            });
            ApplyShortcutsToUi(saved);
            ShowStatus(L10n.SettingsStatusShortcutsSaved);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ResetShortcutsBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var saved = _core.ResetShortcuts();
            ApplyShortcutsToUi(saved);
            ShowStatus(L10n.SettingsStatusShortcutsReset);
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
        _lastPlugins = plugins;
        if (_expandedPluginId is not null && !plugins.Any(p => p.Id == _expandedPluginId))
        {
            _expandedPluginId = null;
        }
        PluginsListPanel.Children.Clear();
        foreach (var plugin in plugins)
        {
            PluginsListPanel.Children.Add(BuildPluginCard(plugin));
        }
    }

    private static bool IsSensitiveField(PluginFieldSpec field)
    {
        if (string.Equals(field.FieldType, "secret", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        var key = field.Key.ToLowerInvariant();
        return key.Contains("secret", StringComparison.Ordinal)
            || key.Contains("api_key", StringComparison.Ordinal)
            || key.Contains("apikey", StringComparison.Ordinal)
            || key.Contains("access_key", StringComparison.Ordinal)
            || key.Contains("token", StringComparison.Ordinal)
            || key.Contains("password", StringComparison.Ordinal);
    }

    private UIElement BuildPluginCard(TranslatorPluginView plugin)
    {
        bool isExpanded = _expandedPluginId == plugin.Id;

        var card = new Border
        {
            Style = (Style)FindResource("SettingsCardStyle"),
            BorderBrush = plugin.IsDefault
                ? PinBrushes.Aurora()
                : (System.Windows.Media.Brush)FindResource("PinBorderBrush")
        };

        var cardLayout = new Grid();
        cardLayout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        cardLayout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var accentBar = new Border
        {
            Width = 3,
            CornerRadius = new CornerRadius(1.5),
            Margin = new Thickness(0, 2, 12, 2),
            Background = plugin.IsDefault
                ? PinBrushes.Aurora()
                : plugin.Enabled
                    ? (System.Windows.Media.Brush)FindResource("PinAccentBrush")
                    : (System.Windows.Media.Brush)FindResource("PinBorderBrush"),
            Opacity = plugin.Enabled ? 1.0 : 0.45
        };
        cardLayout.Children.Add(accentBar);

        var root = new StackPanel();
        Grid.SetColumn(root, 1);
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
                Content = L10n.SettingsPluginSetDefault,
                Style = (Style)FindResource("SecondaryButtonStyle"),
                Padding = new Thickness(9, 4, 9, 4),
                Margin = new Thickness(0, 0, 5, 0),
                FontSize = 11.5
            };
            defaultBtn.Click += (_, _) =>
            {
                try { RenderPlugins(_core.SetPluginDefault(plugin.Id)); ShowStatus($"{plugin.Name} → {L10n.SettingsPluginDefaultEngine}"); }
                catch (Exception ex) { ShowError(ex.Message); }
            };
            controls.Children.Add(defaultBtn);
        }

        if (plugin.ConfigSchema.Count > 0)
        {
            var toggleCfgBtn = new System.Windows.Controls.Button
            {
                Content = isExpanded ? L10n.SettingsPluginHide : L10n.SettingsPluginConfig,
                Style = (Style)FindResource("SecondaryButtonStyle"),
                Padding = new Thickness(9, 4, 9, 4),
                Margin = new Thickness(0, 0, 5, 0),
                FontSize = 11.5
            };
            toggleCfgBtn.Click += (_, _) =>
            {
                _expandedPluginId = isExpanded ? null : plugin.Id;
                RenderPlugins(_lastPlugins);
            };
            controls.Children.Add(toggleCfgBtn);
        }

        controls.Children.Add(MakeVectorIconBtn(PinVectorIcons.MoveUp, L10n.SettingsPluginMoveUp, () => RenderPlugins(_core.MovePlugin(plugin.Id, "up"))));
        controls.Children.Add(MakeVectorIconBtn(PinVectorIcons.MoveDown, L10n.SettingsPluginMoveDown, () => RenderPlugins(_core.MovePlugin(plugin.Id, "down"))));

        var testBtn = new System.Windows.Controls.Button
        {
            Content = L10n.SettingsPluginTest,
            Style = (Style)FindResource("SecondaryButtonStyle"),
            Padding = new Thickness(9, 4, 9, 4),
            Margin = new Thickness(4, 0, 4, 0),
            FontSize = 11.5
        };
        testBtn.Click += async (_, _) =>
        {
            testBtn.IsEnabled = false;
            ShowStatus($"{L10n.SettingsPluginTestingPrefix}{plugin.Name}...");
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
            controls.Children.Add(MakeVectorIconBtn(PinVectorIcons.Trash, L10n.SettingsPluginDelete, () =>
            {
                try { RenderPlugins(_core.DeleteCustomPlugin(plugin.Id)); ShowStatus(L10n.SettingsPluginDeleted); }
                catch (Exception ex) { ShowError(ex.Message); }
            }, isDanger: true));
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
            titleRow.Children.Add(MakePill(L10n.CommonDefault, "PinAccentSoftBrush", "PinAccentBrush"));
        }
        titleRow.Children.Add(MakePill(
            plugin.Builtin ? L10n.CommonBuiltin : L10n.CommonCustom,
            "PinKeycapBrush",
            "PinTextSecondaryBrush"));
        if (!plugin.Configured)
        {
            titleRow.Children.Add(MakePill(L10n.CommonSetupRequired, "PinDangerSoftBrush", "PinDangerBrush"));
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

        if (isExpanded && plugin.ConfigSchema.Count > 0)
        {
            root.Children.Add(new Border
            {
                Height = 1,
                Background = (System.Windows.Media.Brush)FindResource("PinDividerBrush"),
                Margin = new Thickness(0, 12, 0, 12)
            });

            var fieldInputs = new Dictionary<string, Func<string>>();
            var formStack = new StackPanel();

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
                if (IsSensitiveField(field))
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
                else if (string.Equals(field.FieldType, "select", StringComparison.OrdinalIgnoreCase) && field.Options.Count > 0)
                {
                    var cb = new System.Windows.Controls.ComboBox();
                    int selIdx = 0;
                    for (int i = 0; i < field.Options.Count; i++)
                    {
                        cb.Items.Add(new ChoiceItem(field.Options[i].Value, field.Options[i].Label));
                        if (field.Options[i].Value == initialVal) selIdx = i;
                    }
                    cb.SelectedIndex = selIdx;
                    Grid.SetColumn(cb, 1);
                    row.Children.Add(cb);
                    fieldInputs[field.Key] = () => (cb.SelectedItem as ChoiceItem)?.Value ?? initialVal;
                }
                else if (string.Equals(field.FieldType, "boolean", StringComparison.OrdinalIgnoreCase))
                {
                    var chk = new System.Windows.Controls.CheckBox
                    {
                        IsChecked = string.Equals(initialVal, "true", StringComparison.OrdinalIgnoreCase),
                        Style = (Style)FindResource("FluentToggleSwitchStyle"),
                        HorizontalAlignment = System.Windows.HorizontalAlignment.Left
                    };
                    Grid.SetColumn(chk, 1);
                    row.Children.Add(chk);
                    fieldInputs[field.Key] = () => chk.IsChecked == true ? "true" : "false";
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

            var actionRow = new StackPanel
            {
                Orientation = System.Windows.Controls.Orientation.Horizontal,
                Margin = new Thickness(150, 4, 0, 0)
            };
            var saveCfgBtn = new System.Windows.Controls.Button
            {
                Content = L10n.SettingsPluginSaveConfig,
                Style = (Style)FindResource("PrimaryButtonStyle"),
                Padding = new Thickness(12, 5, 12, 5),
                FontSize = 12
            };
            saveCfgBtn.Click += (_, _) =>
            {
                var dict = fieldInputs.ToDictionary(kv => kv.Key, kv => kv.Value());
                try
                {
                    _expandedPluginId = null; // Collapse back immediately after saving to keep keys hidden
                    RenderPlugins(_core.SavePluginConfig(plugin.Id, dict));
                    ShowStatus($"{plugin.Name}: {L10n.SettingsPluginConfigSaved}");
                }
                catch (Exception ex) { ShowError(ex.Message); }
            };
            actionRow.Children.Add(saveCfgBtn);

            if (!plugin.Builtin && !string.IsNullOrWhiteSpace(plugin.CustomSpecJson))
            {
                var editJsonBtn = new System.Windows.Controls.Button
                {
                    Content = L10n.SettingsPluginEditJson,
                    Style = (Style)FindResource("SecondaryButtonStyle"),
                    Padding = new Thickness(10, 5, 10, 5),
                    Margin = new Thickness(8, 0, 0, 0),
                    FontSize = 12
                };
                editJsonBtn.Click += (_, _) =>
                {
                    CustomPluginJsonBox.Text = plugin.CustomSpecJson!;
                    CustomPluginJsonBox.Focus();
                    ShowStatus(L10n.SettingsPluginEditJsonLoaded);
                };
                actionRow.Children.Add(editJsonBtn);
            }

            formStack.Children.Add(actionRow);
            root.Children.Add(formStack);
        }

        cardLayout.Children.Add(root);
        card.Child = cardLayout;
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

    private System.Windows.Controls.Button MakeVectorIconBtn(
        PinVectorIconSpec spec,
        string tooltip,
        Action onClick,
        bool isDanger = false,
        bool checkMorphOnClick = false)
    {
        var icon = new PinVectorIcon(spec, size: 13.5);
        var btn = new System.Windows.Controls.Button
        {
            Style = (Style)FindResource("GhostIconButtonStyle"),
            ToolTip = tooltip,
            Width = 28,
            Height = 28,
            Content = icon
        };
        if (isDanger)
        {
            btn.MouseEnter += (_, _) => icon.SetResourceReference(PinVectorIcon.IconBrushProperty, "PinDangerBrush");
            btn.MouseLeave += (_, _) => icon.ClearValue(PinVectorIcon.IconBrushProperty);
        }
        btn.Click += (_, _) =>
        {
            onClick();
            if (checkMorphOnClick)
            {
                CheckMorph.Play(btn, icon, spec);
            }
        };
        return btn;
    }

    // MARK: - WebDAV Backup

    private void LoadBackupConfigIntoUi()
    {
        try
        {
            var cfg = _core.GetBackupConfig();
            _backupUiLoading = true;
            try
            {
                BackupUrlBox.Text = cfg.Url;
                BackupUserBox.Text = cfg.Username;
                BackupPasswordBox.Password = cfg.Password;
                BackupRemoteDirBox.Text = cfg.RemoteDir;
                BackupImagesCheck.IsChecked = cfg.IncludeImages;
                BackupPassphraseBox.Password = "";
                BackupAutoCheck.IsChecked = cfg.AutoEnabled;
                BackupSavePassphraseCheck.IsChecked = cfg.SavePassphrase;
            }
            finally { _backupUiLoading = false; }
            PopulateBackupPreferenceCombos(cfg.AutoIntervalMinutes, cfg.VersionCount);
            _savedBackupSettings = ReadBackupConfigFromUi();
            UpdateDraftIndicators();
            RefreshBackupStateUi();
            ResetBackupRestoreVersions();
            RefreshBackupRestoreVersionsAsync();
        }
        catch { /* backup config is best-effort UI state */ }
    }

    private void PopulateBackupPreferenceCombos(uint intervalMinutes, uint versionCount)
    {
        var prevSuppress = _suppressEvents;
        _suppressEvents = true;
        try
        {
            BackupIntervalCombo.Items.Clear();
            BackupIntervalCombo.Items.Add(new ChoiceItem("1440", L10n.SettingsBackupAutoIntervalDaily));
            BackupIntervalCombo.Items.Add(new ChoiceItem("4320", L10n.SettingsBackupAutoInterval3days));
            BackupIntervalCombo.Items.Add(new ChoiceItem("10080", L10n.SettingsBackupAutoIntervalWeekly));
            SelectComboByValue(BackupIntervalCombo, intervalMinutes.ToString());

            BackupVersionsCombo.Items.Clear();
            BackupVersionsCombo.Items.Add(new ChoiceItem("0", L10n.SettingsBackupAutoVersionsLatestOnly));
            BackupVersionsCombo.Items.Add(new ChoiceItem("3", L10n.SettingsBackupAutoVersions3));
            BackupVersionsCombo.Items.Add(new ChoiceItem("5", L10n.SettingsBackupAutoVersions5));
            BackupVersionsCombo.Items.Add(new ChoiceItem("10", L10n.SettingsBackupAutoVersions10));
            SelectComboByValue(BackupVersionsCombo, versionCount.ToString());
        }
        finally { _suppressEvents = prevSuppress; }
    }

    private void RefreshBackupStateUi()
    {
        try
        {
            var state = _core.GetBackupState();
            bool hasSaved = BackupSavePassphraseCheck.IsChecked == true && state.HasSavedPassphrase;
            BackupPassphraseBox.ToolTip = hasSaved ? L10n.SettingsBackupPassphraseSavedPlaceholder : L10n.SettingsBackupPassphrasePlaceholder;
            BackupPassphraseDesc.Text = hasSaved ? L10n.SettingsBackupPassphraseSavedDesc : L10n.SettingsBackupPassphraseDesc;
            BackupAutoUnencryptedHint.Visibility = (BackupAutoCheck.IsChecked == true && !state.HasSavedPassphrase)
                ? Visibility.Visible
                : Visibility.Collapsed;
            string line;
            if (state.LastSuccessAtMs.HasValue)
            {
                line = L10n.SettingsBackupLastSuccessPrefix +
                       DateTimeOffset.FromUnixTimeMilliseconds(state.LastSuccessAtMs.Value).ToLocalTime().ToString("yyyy-MM-dd HH:mm");
            }
            else
            {
                line = L10n.SettingsBackupNeverBackedUp;
            }
            if (!string.IsNullOrEmpty(state.LastError))
            {
                line += "\n" + L10n.SettingsBackupLastErrorPrefix + state.LastError;
            }
            BackupStateText.Text = line;
        }
        catch { /* best-effort status line */ }
    }

    private async void RefreshBackupRestoreVersionsAsync()
    {
        long request = ++_backupVersionsRequest;
        try
        {
            var versions = await _core.ListBackupVersionsAsync();
            if (request != _backupVersionsRequest) return;
            var prevSuppress = _suppressEvents;
            _suppressEvents = true;
            try
            {
                string selectedVersion = (BackupRestoreVersionCombo.SelectedItem as ChoiceItem)?.Value ?? "";
                ResetBackupRestoreVersions();
                foreach (var v in versions)
                {
                    if (v.Latest) continue;
                    string label = v.CreatedAtMs.HasValue
                        ? DateTimeOffset.FromUnixTimeMilliseconds(v.CreatedAtMs.Value).ToLocalTime().ToString("yyyy-MM-dd HH:mm")
                        : v.Name;
                    if (v.Size.HasValue) label += $" · {FormatBackupBytes(v.Size.Value)}";
                    BackupRestoreVersionCombo.Items.Add(new ChoiceItem(v.Name, label));
                }
                SelectComboByValue(BackupRestoreVersionCombo, selectedVersion);
            }
            finally { _suppressEvents = prevSuppress; }
        }
        catch
        {
            // Backups may not exist yet or the server may be unreachable; the picker keeps "latest".
        }
    }

    private void ResetBackupRestoreVersions()
    {
        BackupRestoreVersionCombo.Items.Clear();
        BackupRestoreVersionCombo.Items.Add(new ChoiceItem("", L10n.SettingsBackupPickVersionLatest));
        BackupRestoreVersionCombo.SelectedIndex = 0;
    }

    private BackupConfig ReadBackupConfigFromUi() => new()
        {
            Url = BackupUrlBox.Text.Trim(),
            Username = BackupUserBox.Text.Trim(),
            Password = BackupPasswordBox.Password,
            RemoteDir = BackupRemoteDirBox.Text.Trim(),
            IncludeImages = BackupImagesCheck.IsChecked == true,
            SavePassphrase = BackupSavePassphraseCheck.IsChecked == true,
            AutoEnabled = BackupAutoCheck.IsChecked == true,
            AutoIntervalMinutes = uint.TryParse((BackupIntervalCombo.SelectedItem as ChoiceItem)?.Value, out var iv) ? iv : 1440u,
            VersionCount = uint.TryParse((BackupVersionsCombo.SelectedItem as ChoiceItem)?.Value, out var vc) ? vc : 5u,
        };

    private BackupConfig SaveBackupConfigFromUi()
    {
        var cfg = ReadBackupConfigFromUi();
        bool changedDestination = _savedBackupSettings is not { } previous || !SameBackupDestination(cfg, previous);
        var passphrase = string.IsNullOrEmpty(BackupPassphraseBox.Password) ? null : BackupPassphraseBox.Password;
        var saved = _core.SaveBackupConfig(cfg, passphrase);
        if (saved.SavePassphrase && !string.IsNullOrEmpty(BackupPassphraseBox.Password))
        {
            // The passphrase is now in OS secure storage; clear the field and show the saved state.
            BackupPassphraseBox.Password = "";
        }
        BackupUrlBox.Text = saved.Url;
        BackupUserBox.Text = saved.Username;
        BackupRemoteDirBox.Text = saved.RemoteDir;
        BackupImagesCheck.IsChecked = saved.IncludeImages;
        BackupAutoCheck.IsChecked = saved.AutoEnabled;
        BackupSavePassphraseCheck.IsChecked = saved.SavePassphrase;
        PopulateBackupPreferenceCombos(saved.AutoIntervalMinutes, saved.VersionCount);
        _savedBackupSettings = ReadBackupConfigFromUi();
        if (changedDestination)
        {
            ResetBackupRestoreVersions();
            RefreshBackupRestoreVersionsAsync();
        }
        UpdateDraftIndicators();
        RefreshBackupStateUi();
        return saved;
    }

    private void SaveBackupBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_backupBusy) return;
        try
        {
            SaveBackupConfigFromUi();
            BackupStatusText.Text = L10n.SettingsBackupSettingsSaved;
            ShowStatus(L10n.SettingsBackupSettingsSaved);
        }
        catch (Exception ex)
        {
            BackupStatusText.Text = L10n.SettingsBackupErrorPrefix + ex.Message;
        }
    }

    private static string FormatBackupBytes(ulong bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        double kb = bytes / 1024.0;
        if (kb < 1024) return $"{kb:0.#} KB";
        double mb = kb / 1024.0;
        if (mb < 1024) return $"{mb:0.##} MB";
        return $"{mb / 1024.0:0.##} GB";
    }

    private async void BackupRunBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_backupBusy) return;
        BackupConfig cfg;
        try { cfg = SaveBackupConfigFromUi(); }
        catch (Exception ex)
        {
            BackupStatusText.Text = L10n.SettingsBackupErrorPrefix + ex.Message;
            return;
        }
        if (string.IsNullOrWhiteSpace(cfg.Url))
        {
            BackupStatusText.Text = L10n.SettingsBackupErrorNoUrl;
            return;
        }

        _backupBusy = true;
        UpdateDraftIndicators();
        BackupRunBtn.IsEnabled = false;
        BackupStatusText.Text = L10n.SettingsBackupStatusRunning;
        try
        {
            string? pass = string.IsNullOrEmpty(BackupPassphraseBox.Password) ? null : BackupPassphraseBox.Password;
            var res = await _core.RunBackupAsync(pass);
            string msg = $"{L10n.SettingsBackupStatusDone} · {FormatBackupBytes(res.Bytes)}";
            if (res.Encrypted) msg += $" · {L10n.SettingsBackupEncryptedBadge}";
            BackupStatusText.Text = msg;
            ShowStatus(msg);
            RefreshBackupStateUi();
            RefreshBackupRestoreVersionsAsync();
        }
        catch (Exception ex)
        {
            BackupStatusText.Text = L10n.SettingsBackupErrorPrefix + ex.Message;
        }
        finally
        {
            _backupBusy = false;
            UpdateDraftIndicators();
            BackupRunBtn.IsEnabled = true;
        }
    }

    private async void BackupRestoreBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_backupBusy || BackupDestinationChanged) return;
        if (string.IsNullOrWhiteSpace(BackupUrlBox.Text))
        {
            BackupStatusText.Text = L10n.SettingsBackupErrorNoUrl;
            return;
        }

        var confirm = System.Windows.MessageBox.Show(
            this,
            L10n.SettingsBackupRestoreConfirmMessage,
            L10n.SettingsBackupRestoreConfirmTitle,
            MessageBoxButton.YesNo,
            MessageBoxImage.Question);
        if (confirm != MessageBoxResult.Yes) return;
        try { SaveBackupConfigFromUi(); }
        catch (Exception ex)
        {
            BackupStatusText.Text = L10n.SettingsBackupRestoreErrorPrefix + ex.Message;
            return;
        }

        _backupBusy = true;
        UpdateDraftIndicators();
        BackupRunBtn.IsEnabled = false;
        BackupStatusText.Text = L10n.SettingsBackupStatusRestoring;
        try
        {
            string? pass = string.IsNullOrEmpty(BackupPassphraseBox.Password) ? null : BackupPassphraseBox.Password;
            string? version = (BackupRestoreVersionCombo.SelectedItem as ChoiceItem)?.Value;
            if (string.IsNullOrEmpty(version)) version = null;
            await _core.RestoreBackupAsync(pass, version);
            try { LoadAllState(); } catch { /* refresh is best-effort */ }
            RefreshLocalizedText();
            if (TabHistory.Visibility == Visibility.Visible)
            {
                CloseHistoryPreview();
                RefreshHistory();
            }
            BackupStatusText.Text = L10n.SettingsBackupStatusRestoreDone;
            ShowStatus(L10n.SettingsBackupStatusRestoreDone);
            RefreshBackupStateUi();
        }
        catch (Exception ex)
        {
            BackupStatusText.Text = L10n.SettingsBackupRestoreErrorPrefix + ex.Message;
        }
        finally
        {
            _backupBusy = false;
            UpdateDraftIndicators();
            BackupRunBtn.IsEnabled = true;
        }
    }

    // MARK: - Translation Glossary

    private void RefreshGlossaryUi()
    {
        if (GlossaryChipsPanel is null) return;
        try
        {
            _glossaryEntries = _core.ListGlossary();
        }
        catch
        {
            _glossaryEntries = [];
        }
        GlossaryChipsPanel.Children.Clear();
        GlossaryEmptyText.Visibility = _glossaryEntries.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (var entry in _glossaryEntries)
        {
            var captured = entry;
            var chip = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(8, 4, 6, 4),
                Margin = new Thickness(0, 0, 6, 6),
            };
            chip.SetResourceReference(Border.BackgroundProperty, "PinKeycapBrush");
            chip.SetResourceReference(Border.BorderBrushProperty, "PinBorderBrush");

            var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var srcText = new TextBlock
            {
                Text = captured.Source,
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            };
            srcText.SetResourceReference(TextBlock.ForegroundProperty, "PinTextPrimaryBrush");
            row.Children.Add(srcText);

            var arrow = new TextBlock
            {
                Text = " → ",
                FontSize = 11,
                VerticalAlignment = VerticalAlignment.Center,
            };
            arrow.SetResourceReference(TextBlock.ForegroundProperty, "PinTextTertiaryBrush");
            row.Children.Add(arrow);

            bool keepOriginal = string.IsNullOrWhiteSpace(captured.Target);
            var tgtText = new TextBlock
            {
                Text = keepOriginal ? L10n.SettingsGlossaryKeepOriginal : captured.Target,
                FontSize = 11.5,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 6, 0),
            };
            tgtText.SetResourceReference(TextBlock.ForegroundProperty, keepOriginal ? "PinTextSecondaryBrush" : "PinAccentBrush");
            row.Children.Add(tgtText);

            var removeBtn = new System.Windows.Controls.Button
            {
                Style = (Style)FindResource("GhostIconButtonStyle"),
                Width = 18,
                Height = 18,
                Padding = new Thickness(0),
                Content = new TextBlock
                {
                    Text = "\uE711",
                    FontFamily = (System.Windows.Media.FontFamily)FindResource("PinIconFont"),
                    FontSize = 9.5,
                }
            };
            removeBtn.Click += (_, _) => RemoveGlossaryEntry(captured);
            row.Children.Add(removeBtn);

            chip.Child = row;
            GlossaryChipsPanel.Children.Add(chip);
        }
    }

    private void GlossaryAddBtn_Click(object sender, RoutedEventArgs e) => AddGlossaryEntryFromInput();

    private void GlossaryInput_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            AddGlossaryEntryFromInput();
        }
    }

    private void AddGlossaryEntryFromInput()
    {
        string src = (GlossarySourceBox.Text ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(src)) return;
        string tgt = (GlossaryTargetBox.Text ?? string.Empty).Trim();
        var next = _glossaryEntries
            .Where(g => !string.Equals(g.Source, src, StringComparison.OrdinalIgnoreCase))
            .ToList();
        next.Insert(0, new GlossaryEntry { Source = src, Target = tgt });
        try
        {
            _glossaryEntries = _core.SaveGlossary(next);
            GlossarySourceBox.Text = string.Empty;
            GlossaryTargetBox.Text = string.Empty;
            RefreshGlossaryUi();
            ShowStatus(L10n.SettingsGlossarySaved);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void RemoveGlossaryEntry(GlossaryEntry entry)
    {
        var next = _glossaryEntries.Where(g => g.Source != entry.Source).ToList();
        try
        {
            _glossaryEntries = _core.SaveGlossary(next);
            RefreshGlossaryUi();
            ShowStatus(L10n.SettingsGlossarySaved);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    // MARK: - Translation History

    private void OnTranslationHistoryChanged()
    {
        if (TabHistory is null || TabHistory.Visibility != Visibility.Visible) return;
        RefreshHistory();
    }

    private void RefreshHistory()
    {
        if (HistorySearchBox is null) return;
        try
        {
            _historySearchDebounce?.Stop();
            string query = HistorySearchBox.Text.Trim();
            bool starredOnly = _historyFilter == "starred";
            _historyAppliedQuery = query;
            var items = _core.ListTranslateHistory(starredOnly ? 1000u : (uint)HistoryListLimit, query, starredOnly);
            bool hasAny = items.Count > 0
                || ((query.Length > 0 || starredOnly) && _core.ListTranslateHistory(1).Count > 0);
            RenderHistory(items, hasAny);
            if (_previewHistoryItem is { } preview
                && !_core.ListTranslateHistory(1000).Any(i => i.Id == preview.Id))
            {
                CloseHistoryPreview();
            }
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ApplyHistoryQuery()
    {
        if (HistorySearchBox is null) return;
        string query = (HistorySearchBox.Text ?? string.Empty).Trim();
        if (query == _historyAppliedQuery) return;
        RefreshHistory();
    }

    private void HistorySearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_suppressHistorySearchEvents || HistorySearchBox is null) return;
        bool hasText = !string.IsNullOrEmpty(HistorySearchBox.Text);
        if (HistorySearchPlaceholder is not null)
        {
            HistorySearchPlaceholder.Visibility = hasText ? Visibility.Collapsed : Visibility.Visible;
        }
        if (HistorySearchClearBtn is not null)
        {
            HistorySearchClearBtn.Visibility = hasText ? Visibility.Visible : Visibility.Collapsed;
        }
        if (_historySearchDebounce is null) return;
        _historySearchDebounce.Stop();
        _historySearchDebounce.Start();
    }

    private void HistorySearchClearBtn_Click(object sender, RoutedEventArgs e)
    {
        ResetHistorySearch();
        RefreshHistory();
    }

    private void ResetHistorySearch()
    {
        if (HistorySearchBox is null) return;
        _suppressHistorySearchEvents = true;
        HistorySearchBox.Text = string.Empty;
        _suppressHistorySearchEvents = false;
        HistorySearchPlaceholder.Visibility = Visibility.Visible;
        HistorySearchClearBtn.Visibility = Visibility.Collapsed;
        _historySearchDebounce?.Stop();
    }

    private void ExportHistoryMdBtn_Click(object sender, RoutedEventArgs e) => ExportHistory("markdown");
    private void ExportHistoryCsvBtn_Click(object sender, RoutedEventArgs e) => ExportHistory("csv");

    private void ExportHistory(string format)
    {
        bool starredOnly = _historyFilter == "starred";
        try
        {
            if (_core.ListTranslateHistory(1, null, starredOnly).Count == 0)
            {
                ShowError(L10n.SettingsHistoryExportEmpty);
                return;
            }
            string content = _core.ExportTranslateHistory(format, starredOnly);
            bool isCsv = string.Equals(format, "csv", StringComparison.OrdinalIgnoreCase);
            var dlg = new Microsoft.Win32.SaveFileDialog
            {
                Filter = isCsv ? "CSV (*.csv)|*.csv" : "Markdown (*.md)|*.md",
                DefaultExt = isCsv ? ".csv" : ".md",
                FileName = starredOnly
                    ? $"PinClip_Vocabulary.{(isCsv ? "csv" : "md")}"
                    : $"PinClip_Translate_History.{(isCsv ? "csv" : "md")}"
            };
            if (dlg.ShowDialog(this) == true && !string.IsNullOrWhiteSpace(dlg.FileName))
            {
                File.WriteAllText(dlg.FileName, content, System.Text.Encoding.UTF8);
                ShowStatus($"{L10n.SettingsHistoryExported}: {Path.GetFileName(dlg.FileName)}");
            }
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ClearHistoryBtn_Click(object sender, RoutedEventArgs e)
    {
        var items = _core.ListTranslateHistory(HistoryListLimit);
        if (items.Count == 0) return;

        var result = System.Windows.MessageBox.Show(
            this,
            L10n.SettingsHistoryConfirmKeepStarred,
            L10n.SettingsHistoryConfirmTitle,
            MessageBoxButton.YesNo,
            MessageBoxImage.Question);
        if (result != MessageBoxResult.Yes) return;

        try
        {
            _core.ClearTranslateHistory(keepStarred: true);
            CloseHistoryPreview();
            ResetHistorySearch();
            RefreshHistory();
            ShowStatus(L10n.SettingsHistoryCleared);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void RenderHistory(List<TranslateHistoryItem> items, bool hasAnyHistory)
    {
        HistoryListPanel.Children.Clear();
        HistoryEmptyText.Visibility = items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        HistoryEmptyText.Text = string.IsNullOrWhiteSpace(_historyAppliedQuery)
            ? L10n.SettingsHistoryEmpty
            : L10n.SettingsHistoryNoResult;
        ClearHistoryBtn.IsEnabled = hasAnyHistory;
        ExportHistoryMdBtn.IsEnabled = hasAnyHistory;
        ExportHistoryCsvBtn.IsEnabled = hasAnyHistory;
        foreach (var item in items)
        {
            HistoryListPanel.Children.Add(BuildHistoryCard(item));
        }
    }

    private Border BuildHistoryCard(TranslateHistoryItem item)
    {
        var card = new Border
        {
            Style = (Style)FindResource("SettingsCardStyle")
        };

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var starBtn = new System.Windows.Controls.Button
        {
            Style = (Style)FindResource("GhostIconButtonStyle"),
            Width = 26,
            Height = 26,
            Margin = new Thickness(0, 0, 8, 0),
            VerticalAlignment = VerticalAlignment.Top,
            ToolTip = L10n.SettingsHistoryStarTooltip,
            Content = new TextBlock
            {
                Text = item.Starred ? PinClipIcons.StarFilled : PinClipIcons.Star,
                FontFamily = (System.Windows.Media.FontFamily)FindResource("PinIconFont"),
                FontSize = 13,
            }
        };
        ((TextBlock)starBtn.Content).SetResourceReference(
            TextBlock.ForegroundProperty,
            item.Starred ? "PinWarningBrush" : "PinTextTertiaryBrush");
        starBtn.Click += (_, _) =>
        {
            try
            {
                bool nowStarred = _core.ToggleTranslateHistoryStar(item.Id);
                RefreshHistory();
                ShowStatus(nowStarred ? L10n.TranslateStarredToast : L10n.TranslateUnstarredToast);
            }
            catch (Exception ex) { ShowError(ex.Message); }
        };
        Grid.SetColumn(starBtn, 0);
        grid.Children.Add(starBtn);

        var textStack = new StackPanel();
        textStack.Children.Add(new TextBlock
        {
            Text = TruncatePreview(item.SourceText, 220),
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap,
            Foreground = (System.Windows.Media.Brush)FindResource("PinTextPrimaryBrush")
        });
        textStack.Children.Add(new TextBlock
        {
            Text = TruncatePreview(item.TranslatedText, 220),
            FontSize = 12.5,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 4, 0, 0),
            Foreground = (System.Windows.Media.Brush)FindResource("PinTextSecondaryBrush")
        });

        var sourceName = string.IsNullOrWhiteSpace(item.SourceLang)
            ? L10n.TranslateSourceAuto
            : LocalizedLangName(item.SourceLang!);
        var targetName = LocalizedLangName(item.TargetLang);
        var time = DateTimeOffset.FromUnixTimeMilliseconds(item.CreatedAt).ToLocalTime().ToString("MM/dd HH:mm");
        textStack.Children.Add(new TextBlock
        {
            Text = $"{sourceName} → {targetName} · {item.ProviderId} · {time}",
            FontSize = 11,
            Margin = new Thickness(0, 6, 0, 0),
            Foreground = (System.Windows.Media.Brush)FindResource("PinTextTertiaryBrush")
        });
        textStack.Cursor = Cursors.Hand;
        textStack.Background = System.Windows.Media.Brushes.Transparent;
        textStack.MouseLeftButtonUp += (_, _) => OpenHistoryPreview(item);
        Grid.SetColumn(textStack, 1);
        grid.Children.Add(textStack);

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(10, 0, 0, 0)
        };
        actions.Children.Add(MakeVectorIconBtn(PinVectorIcons.Preview, L10n.SettingsHistoryPreview, () =>
            OpenHistoryPreview(item)));
        actions.Children.Add(MakeVectorIconBtn(PinVectorIcons.Copy, L10n.SettingsHistoryCopyTrans, () =>
            CopyHistoryText(item.TranslatedText, translated: true), checkMorphOnClick: true));
        actions.Children.Add(MakeVectorIconBtn(PinVectorIcons.CopySource, L10n.SettingsHistoryCopyOrig, () =>
            CopyHistoryText(item.SourceText, translated: false), checkMorphOnClick: true));
        actions.Children.Add(MakeVectorIconBtn(PinVectorIcons.Translate, L10n.SettingsHistoryOpenTranslate, () =>
        {
            try { App.CurrentApp.OpenTranslateWithText(item.SourceText); }
            catch (Exception ex) { ShowError(ex.Message); }
        }));
        actions.Children.Add(MakeVectorIconBtn(PinVectorIcons.Trash, L10n.CommonDelete, () =>
        {
            try
            {
                _core.DeleteTranslateHistoryItem(item.Id);
                if (_previewHistoryItem?.Id == item.Id) CloseHistoryPreview();
                RefreshHistory();
                ShowStatus(L10n.SettingsHistoryDeleted);
            }
            catch (Exception ex) { ShowError(ex.Message); }
        }, isDanger: true));
        Grid.SetColumn(actions, 2);
        grid.Children.Add(actions);

        card.Child = grid;
        return card;
    }

    private void OpenHistoryPreview(TranslateHistoryItem item)
    {
        _previewHistoryItem = item;
        string sourceName = string.IsNullOrWhiteSpace(item.SourceLang)
            ? L10n.TranslateSourceAuto
            : LocalizedLangName(item.SourceLang!);
        string targetName = LocalizedLangName(item.TargetLang);
        HistoryPreviewOrigHeader.Text = $"{L10n.SettingsHistoryPreviewOrig} · {sourceName}";
        HistoryPreviewTransHeader.Text = $"{L10n.SettingsHistoryPreviewTrans} · {targetName}";
        var time = DateTimeOffset.FromUnixTimeMilliseconds(item.CreatedAt).ToLocalTime().ToString("yyyy/MM/dd HH:mm");
        HistoryPreviewMeta.Text = $"{sourceName} → {targetName} · {item.ProviderId} · {time}";
        HistoryPreviewOrigText.Text = item.SourceText;
        HistoryPreviewTransText.Text = item.TranslatedText;
        HistoryPreviewOrigText.ScrollToHome();
        HistoryPreviewTransText.ScrollToHome();
        HistoryPreviewOverlay.Visibility = Visibility.Visible;
    }

    private void CloseHistoryPreview()
    {
        _previewHistoryItem = null;
        HistoryPreviewOverlay.Visibility = Visibility.Collapsed;
        HistoryPreviewOrigText.Text = string.Empty;
        HistoryPreviewTransText.Text = string.Empty;
    }

    private void HistoryPreviewOverlay_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        CloseHistoryPreview();
    }

    private void HistoryPreviewCard_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
    }

    private void HistoryPreviewCloseBtn_Click(object sender, RoutedEventArgs e)
    {
        CloseHistoryPreview();
    }

    private void HistoryPreviewCopyOrigBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_previewHistoryItem is { } item) CopyHistoryText(item.SourceText, translated: false);
    }

    private void HistoryPreviewCopyTransBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_previewHistoryItem is { } item) CopyHistoryText(item.TranslatedText, translated: true);
    }

    private void SettingsWindow_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape && HistoryPreviewOverlay.Visibility == Visibility.Visible)
        {
            CloseHistoryPreview();
            e.Handled = true;
        }
    }

    private void CopyHistoryText(string text, bool translated)
    {
        if (string.IsNullOrEmpty(text)) return;
        try
        {
            System.Windows.Clipboard.SetText(text);
            ShowStatus(translated ? L10n.SettingsHistoryCopiedTrans : L10n.SettingsHistoryCopiedOrig);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private static string TruncatePreview(string text, int maxChars)
    {
        var normalized = text.Replace("\r\n", " ").Replace('\n', ' ').Trim();
        return normalized.Length <= maxChars ? normalized : normalized[..maxChars] + "…";
    }

    private static string LocalizedLangName(string code)
    {
        var lower = code.Trim().ToLowerInvariant();
        return lower switch
        {
            "zh" or "zh-cn" or "zh-hans" => L10n.TranslateLangZhCn,
            "zh-tw" or "zh-hk" or "zh-hant" => L10n.TranslateLangZhTw,
            _ when lower.StartsWith("en", StringComparison.Ordinal) => L10n.TranslateLangEn,
            _ when lower.StartsWith("ja", StringComparison.Ordinal) => L10n.TranslateLangJa,
            _ when lower.StartsWith("ko", StringComparison.Ordinal) => L10n.TranslateLangKo,
            _ when lower.StartsWith("fr", StringComparison.Ordinal) => L10n.TranslateLangFr,
            _ when lower.StartsWith("de", StringComparison.Ordinal) => L10n.TranslateLangDe,
            _ when lower.StartsWith("es", StringComparison.Ordinal) => L10n.TranslateLangEs,
            _ when lower.StartsWith("ru", StringComparison.Ordinal) => L10n.TranslateLangRu,
            _ => code
        };
    }

    private void InstallPluginBtn_Click(object sender, RoutedEventArgs e)
    {
        var json = CustomPluginJsonBox.Text.Trim();
        if (string.IsNullOrEmpty(json)) return;
        try
        {
            RenderPlugins(_core.InstallCustomPlugin(json));
            ShowStatus(L10n.SettingsPluginInstalled);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ReloadPluginsBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            RenderPlugins(_core.ReloadPlugins());
            ShowStatus(L10n.SettingsPluginReloaded);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private bool _pluginDebugLogEnabled;
    private string _formattedPluginDebugLogs = string.Empty;

    private void OnPluginDebugLogChanged() => RefreshPluginDebugLogs();

    private void RefreshPluginDebugLogs()
    {
        try
        {
            ApplyPluginDebugLogState(_core.GetPluginDebugLogState());
        }
        catch { }
    }

    private void ApplyPluginDebugLogState(PluginDebugLogState state)
    {
        _pluginDebugLogEnabled = state.Enabled;
        PluginDebugLogToggleBtn.Style = (Style)FindResource(
            state.Enabled ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
        PluginDebugLogCard.Visibility = (state.Enabled || state.Logs.Count > 0)
            ? Visibility.Visible
            : Visibility.Collapsed;

        if (state.Logs.Count == 0)
        {
            _formattedPluginDebugLogs = string.Empty;
            PluginDebugLogBox.Text = L10n.SettingsPluginDebugLogEmpty;
            PluginDebugLogCopyBtn.IsEnabled = false;
            PluginDebugLogClearBtn.IsEnabled = false;
            return;
        }

        var blocks = new List<string>(state.Logs.Count);
        foreach (var entry in state.Logs)
        {
            var ts = DateTimeOffset.FromUnixTimeMilliseconds(entry.TimestampMs).LocalDateTime.ToString("HH:mm:ss.fff");
            var statusStr = entry.Status.HasValue ? entry.Status.Value.ToString() : "ERR";
            var lines = new List<string>
            {
                $"[{ts}] [{entry.Stage}] {entry.PluginId} {entry.Method} {entry.Url}",
                $"  Status: {statusStr} ({entry.DurationMs}ms)"
            };
            if (entry.Headers.Count > 0)
            {
                var hdr = string.Join(" | ", entry.Headers.OrderBy(k => k.Key).Select(kv => $"{kv.Key}: {kv.Value}"));
                lines.Add($"  Headers: {hdr}");
            }
            if (!string.IsNullOrEmpty(entry.RequestBody))
                lines.Add($"  Request: {entry.RequestBody}");
            if (!string.IsNullOrEmpty(entry.ResponseBody))
                lines.Add($"  Response: {entry.ResponseBody}");
            if (!string.IsNullOrEmpty(entry.Error))
                lines.Add($"  Error: {entry.Error}");
            blocks.Add(string.Join("\n", lines));
        }
        _formattedPluginDebugLogs = string.Join("\n\n", blocks);
        PluginDebugLogBox.Text = _formattedPluginDebugLogs;
        PluginDebugLogBox.ScrollToEnd();
        PluginDebugLogCopyBtn.IsEnabled = true;
        PluginDebugLogClearBtn.IsEnabled = true;
    }

    private void PluginDebugLogToggleBtn_Click(object sender, RoutedEventArgs e)
    {
        try { ApplyPluginDebugLogState(_core.SetPluginDebugLogging(!_pluginDebugLogEnabled)); }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void PluginDebugLogCopyBtn_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_formattedPluginDebugLogs)) return;
        System.Windows.Clipboard.SetText(_formattedPluginDebugLogs);
        ShowStatus(L10n.SettingsPluginDebugLogCopied);
    }

    private void PluginDebugLogClearBtn_Click(object sender, RoutedEventArgs e)
    {
        try { ApplyPluginDebugLogState(_core.ClearPluginDebugLogs()); }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void OpenPluginsDirBtn_Click(object sender, RoutedEventArgs e) => Win32Interop.OpenFolderInExplorer(_core.GetPluginsDir());
    private void OpenDataDirBtn_Click(object sender, RoutedEventArgs e) => Win32Interop.OpenFolderInExplorer(_core.Invoke<string>("get_data_dir"));

    private void CopyVersionBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            System.Windows.Clipboard.SetText($"PinClip {GetDisplayVersion()} · {GetPlatformSummary()}");
            CheckMorph.Play(CopyVersionBtn, CopyVersionIcon, PinClipIcons.Copy, CopyVersionLabel, L10n.AboutCopyVersion, L10n.AboutVersionCopied);
            ShowStatus(L10n.AboutVersionCopied);
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void OpenRepoBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo(AppInfo.RepoUrl) { UseShellExecute = true });
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private static (string Glyph, string Title, string Description) DescribePack(string packId)
        => packId switch
        {
            "ocr-ppocr" => (PinClipIcons.OcrTranslate, L10n.SettingsPackOcrPpocrTitle, L10n.SettingsPackOcrPpocrDesc),
            "privacy-ner" => (PinClipIcons.PrivacyShield, L10n.SettingsPackPrivacyNerTitle, L10n.SettingsPackPrivacyNerDesc),
            _ => ("\uE74C", packId, string.Empty),
        };

    private void RefreshPacks()
    {
        try { RenderPacks(_core.ListPacks()); }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void RenderPacks(List<PackStatus> packs)
    {
        _packs = packs;
        PacksListPanel.Children.Clear();
        for (int i = 0; i < packs.Count; i++)
        {
            if (i > 0)
            {
                PacksListPanel.Children.Add(new Border
                {
                    Height = 1,
                    Margin = new Thickness(0, 12, 0, 12),
                    Background = (Brush)FindResource("PinDividerBrush")
                });
            }
            PacksListPanel.Children.Add(BuildPackRow(packs[i]));
        }
    }

    private UIElement BuildPackRow(PackStatus pack)
    {
        var (glyph, title, desc) = DescribePack(pack.Id);
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var iconBorder = new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(8),
            Background = (Brush)FindResource("PinAccentSoftBrush"),
            Margin = new Thickness(0, 0, 12, 0),
            VerticalAlignment = VerticalAlignment.Top,
            Child = new TextBlock
            {
                Text = glyph,
                FontFamily = (FontFamily)FindResource("PinIconFont"),
                FontSize = 15,
                Foreground = (Brush)FindResource("PinAccentBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        Grid.SetColumn(iconBorder, 0);
        grid.Children.Add(iconBorder);

        var infoPanel = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        infoPanel.Children.Add(new TextBlock
        {
            Text = title,
            FontWeight = FontWeights.SemiBold,
            FontSize = 13.5,
            Foreground = (Brush)FindResource("PinTextPrimaryBrush")
        });
        if (!string.IsNullOrEmpty(desc))
        {
            infoPanel.Children.Add(new TextBlock
            {
                Text = desc,
                FontSize = 12,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 2, 0, 0),
                Foreground = (Brush)FindResource("PinTextSecondaryBrush")
            });
        }

        string statusText;
        Brush statusBrush;
        if (!string.IsNullOrEmpty(pack.Error))
        {
            statusText = $"{L10n.SettingsPacksStatusErrorPrefix}{pack.Error}";
            statusBrush = (Brush)FindResource("PinDangerBrush");
        }
        else if (pack.Installed)
        {
            var prefix = pack.Source == "bundled"
                ? L10n.SettingsPacksStatusBundledPrefix
                : L10n.SettingsPacksStatusUserPrefix;
            statusText = $"{prefix}{pack.Version ?? "?"}";
            statusBrush = (Brush)FindResource("PinSuccessBrush");
        }
        else
        {
            statusText = L10n.SettingsPacksStatusNone;
            statusBrush = (Brush)FindResource("PinTextSecondaryBrush");
        }

        infoPanel.Children.Add(new TextBlock
        {
            Text = statusText,
            FontSize = 11.5,
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 5, 0, 0),
            Foreground = statusBrush
        });
        Grid.SetColumn(infoPanel, 1);
        grid.Children.Add(infoPanel);

        if (pack.CanRemove)
        {
            var removeBtn = new Button
            {
                Style = (Style)FindResource("SecondaryButtonStyle"),
                Content = L10n.SettingsPacksRemove,
                Margin = new Thickness(12, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                IsEnabled = !_packsBusy
            };
            var packId = pack.Id;
            removeBtn.Click += async (_, _) => await RemovePackByIdAsync(packId);
            Grid.SetColumn(removeBtn, 2);
            grid.Children.Add(removeBtn);
        }

        return grid;
    }

    private void SetPacksBusy(bool busy)
    {
        _packsBusy = busy;
        PacksImportBtn.IsEnabled = !busy;
        PacksOpenReleasesBtn.IsEnabled = !busy;
        RenderPacks(_packs);
    }

    private async void PacksImportBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_packsBusy) return;
        var dialog = new OpenFileDialog
        {
            Filter = $"{L10n.SettingsPacksFilter}|*.zip",
            CheckFileExists = true,
            Multiselect = false
        };
        if (dialog.ShowDialog(this) != true) return;
        SetPacksBusy(true);
        try
        {
            var result = await _core.InstallPackAsync(dialog.FileName);
            _packs = result.Packs;
            ShowStatus(L10n.SettingsPacksImported);
        }
        catch (Exception ex)
        {
            ShowError($"{L10n.SettingsPacksImportFailedPrefix}{ex.Message}");
            RefreshPacks();
        }
        finally { SetPacksBusy(false); }
    }

    private async Task RemovePackByIdAsync(string packId)
    {
        if (_packsBusy) return;
        SetPacksBusy(true);
        try
        {
            _packs = await _core.RemovePackAsync(packId);
            ShowStatus(L10n.SettingsPacksRemoved);
        }
        catch (Exception ex)
        {
            ShowError(ex.Message);
            RefreshPacks();
        }
        finally { SetPacksBusy(false); }
    }

    private void PacksReleasesBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            Process.Start(new ProcessStartInfo($"{AppInfo.RepoUrl}/releases") { UseShellExecute = true });
        }
        catch (Exception ex) { ShowError(ex.Message); }
    }

    private void ShowStatus(string message)
    {
        FeedbackPill.Visibility = Visibility.Visible;
        FeedbackPill.Background = (System.Windows.Media.Brush)FindResource("PinSuccessSoftBrush");
        FeedbackBanner.Foreground = (System.Windows.Media.Brush)FindResource("PinSuccessBrush");
        FeedbackBanner.Text = message;
        PinMotion.FadeTo(FeedbackPill, 1.0, PinMotion.Fast, PinMotion.Gentle(), from: 0.0);
    }

    private void ShowError(string message)
    {
        FeedbackPill.Visibility = Visibility.Visible;
        FeedbackPill.Background = (System.Windows.Media.Brush)FindResource("PinDangerSoftBrush");
        FeedbackBanner.Foreground = (System.Windows.Media.Brush)FindResource("PinDangerBrush");
        FeedbackBanner.Text = message;
        PinMotion.FadeTo(FeedbackPill, 1.0, PinMotion.Fast, PinMotion.Gentle(), from: 0.0);
        PinMotion.Shake(FeedbackPill, 4.0);
    }
}
