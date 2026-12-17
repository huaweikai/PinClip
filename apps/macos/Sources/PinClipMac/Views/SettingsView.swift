import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var locale: ThemeLocaleService

    private var sidebarSelection: Binding<SettingsSection?> {
        Binding(
            get: { vm.selectedSection },
            set: { next in
                if let next {
                    vm.selectedSection = next
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 192, ideal: 212, max: 244)
        } detail: {
            detailContent
                .navigationTitle(sectionTitle(for: vm.selectedSection))
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 780, minHeight: 540)
    }

    // MARK: - Genuine Native macOS Sidebar (Liquid Glass / Vibrancy)

    private var sidebarContent: some View {
        List(selection: sidebarSelection) {
            Section {
                sidebarRow(.general, title: locale.str(L10n.Settings.tabGeneral), icon: PinClipIcons.navGeneral)
                sidebarRow(.clipboard, title: locale.str(L10n.Settings.tabClipboard), icon: PinClipIcons.navClipboard)
                sidebarRow(.shortcuts, title: locale.str(L10n.Settings.tabShortcuts), icon: PinClipIcons.navShortcuts)
                sidebarRow(.plugins, title: locale.str(L10n.Settings.tabPlugins), icon: PinClipIcons.navPlugins)
            } header: {
                HStack(spacing: 9) {
                    PinClipBrandMark(size: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(locale.str(L10n.App.name))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text(locale.str(L10n.Status.menuBarActive))
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .textCase(nil)
                .padding(.top, 2)
                .padding(.bottom, 8)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Divider()

                Button {
                    vm.openDataFolder()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: PinClipIcons.folder)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text(locale.str(L10n.Common.dataFolder))
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    private func sidebarRow(_ section: SettingsSection, title: String, icon: String) -> some View {
        let selected = vm.selectedSection == section
        return HStack(spacing: 9) {
            Image(systemName: icon)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? .primary : .secondary)
                .frame(width: 18, alignment: .center)
            Text(title)
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .foregroundStyle(.primary)
        }
        .padding(.vertical, 4)
        .tag(section)
    }

    private func sectionTitle(for section: SettingsSection) -> String {
        switch section {
        case .general: return locale.str(L10n.Settings.tabGeneral)
        case .clipboard: return locale.str(L10n.Settings.tabClipboard)
        case .shortcuts: return locale.str(L10n.Settings.tabShortcuts)
        case .plugins: return locale.str(L10n.Settings.tabPlugins)
        }
    }

    // MARK: - Detail Pane

    private var detailContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch vm.selectedSection {
                case .general:
                    generalSection
                case .clipboard:
                    clipboardSection
                case .shortcuts:
                    shortcutsSection
                case .plugins:
                    pluginsSection
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.55))
        .overlay(alignment: .bottom) {
            if let err = vm.errorBanner {
                SidebarToast(text: err, isError: true)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .allowsHitTesting(false)
            } else if let status = vm.statusBanner {
                SidebarToast(text: status, isError: false)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Section 1: General

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Quick Launch Strip
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.quickLaunch))
                HStack(spacing: 10) {
                    QuickLaunchTile(
                        icon: PinClipIcons.clipboard,
                        title: locale.str(L10n.Settings.quickClipboard),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.clipboard),
                        tint: .blue,
                        action: vm.actions.openClipboard
                    )
                    QuickLaunchTile(
                        icon: PinClipIcons.translate,
                        title: locale.str(L10n.Settings.quickTranslate),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.translate),
                        tint: .green,
                        action: vm.actions.openTranslate
                    )
                    QuickLaunchTile(
                        icon: PinClipIcons.ocrTranslate,
                        title: locale.str(L10n.Settings.quickOcrTranslate),
                        shortcut: "OCR",
                        tint: .orange,
                        action: vm.actions.startScreenshotTranslate
                    )
                    QuickLaunchTile(
                        icon: PinClipIcons.screenshot,
                        title: locale.str(L10n.Settings.quickScreenshot),
                        shortcut: HotKeyManager.formatDisplay(vm.shortcuts.screenshot),
                        tint: .purple,
                        action: vm.actions.startScreenshotPin
                    )
                }
            }

            // Preferences Card
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.sectionPreferences))
                SettingsCard {
                    IconSettingsRow(
                        icon: PinClipIcons.theme,
                        iconTint: .orange,
                        title: locale.str(L10n.Settings.themeTitle),
                        subtitle: locale.str(L10n.Settings.themeDesc)
                    ) {
                        Picker("", selection: $vm.theme) {
                            Text(locale.str(L10n.Settings.themeAuto)).tag("auto")
                            Text(locale.str(L10n.Settings.themeLight)).tag("light")
                            Text(locale.str(L10n.Settings.themeDark)).tag("dark")
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 174)
                        .onChange(of: vm.theme) { val in
                            vm.updateTheme(val)
                        }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.language,
                        iconTint: .blue,
                        title: locale.str(L10n.Settings.langTitle),
                        subtitle: locale.str(L10n.Settings.langDesc)
                    ) {
                        Picker("", selection: $vm.language) {
                            Text(locale.str(L10n.Settings.langAuto)).tag("auto")
                            Text("简体中文").tag("zh-CN")
                            Text("English").tag("en")
                        }
                        .labelsHidden()
                        .frame(width: 132)
                        .onChange(of: vm.language) { val in
                            vm.updateLanguage(val)
                        }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.autostart,
                        iconTint: .green,
                        title: locale.str(L10n.Settings.autostartTitle),
                        subtitle: locale.str(L10n.Settings.autostartDesc)
                    ) {
                        Toggle("", isOn: $vm.launchAtLogin)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: vm.launchAtLogin) { val in
                                vm.updateLaunchAtLogin(val)
                            }
                    }
                }
            }

            // Permissions Card
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.t("macOS 系统权限", "SYSTEM PERMISSIONS"))
                SettingsCard {
                    IconSettingsRow(
                        icon: "hand.raised.fill",
                        iconTint: .indigo,
                        title: locale.t("辅助功能", "Accessibility"),
                        subtitle: locale.t("用于划词取词（模拟 ⌘C）与剪贴板自动粘贴（模拟 ⌘V）", "Required for selection capture and auto-paste")
                    ) {
                        HStack(spacing: 8) {
                            PermissionBadge(granted: vm.permissions.accessibility, locale: locale)
                            Button(locale.t("前往设置", "Open")) {
                                vm.openAccessibilityPrivacySettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: "rectangle.dashed.badge.record",
                        iconTint: .pink,
                        title: locale.t("录屏与系统录音", "Screen Recording"),
                        subtitle: locale.t("用于区域截图、贴图与本地 Apple Vision OCR", "Required for screenshot capture and local OCR")
                    ) {
                        HStack(spacing: 8) {
                            PermissionBadge(granted: vm.permissions.screen_recording, locale: locale)
                            Button(locale.t("前往设置", "Open")) {
                                vm.openScreenRecordingPrivacySettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().padding(.leading, 14)

                    HStack {
                        Text(locale.t("授权后如状态未刷新，点击右侧重新检测", "Recheck status after granting permissions in System Settings"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(locale.t("重新检查权限", "Recheck")) {
                            vm.checkPermissions(prompt: true)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: - Section 2: Clipboard

    private var clipboardSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.t("隐私与存储上限", "PRIVACY & RETENTION"))
                SettingsCard {
                    IconSettingsRow(
                        icon: "lock.shield.fill",
                        iconTint: .green,
                        title: locale.t("自动忽略密码管理器内容", "Ignore Password Managers"),
                        subtitle: locale.t("跳过 1Password、Bitwarden、钥匙串等 Concealed / Transient 剪贴板标记", "Skip concealed clipboard items written by password managers")
                    ) {
                        Toggle("", isOn: $vm.ignoreConcealed)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: "cylinder.split.1x2.fill",
                        iconTint: .blue,
                        title: locale.t("最大未置顶条数（0 = 不限）", "Max Unpinned Items (0 = Unlimited)"),
                        subtitle: locale.t("超出上限自动清理最旧未置顶记录，置顶记录始终豁免", "Oldest unpinned items are pruned automatically; pinned items stay")
                    ) {
                        HStack(spacing: 8) {
                            Text("\(vm.maxItems)")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .frame(minWidth: 42, alignment: .trailing)
                            Stepper("", value: $vm.maxItems, in: 0...5000, step: 50)
                                .labelsHidden()
                        }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: "clock.fill",
                        iconTint: .orange,
                        title: locale.t("保留天数（0 = 永久）", "Retention Days (0 = Forever)"),
                        subtitle: locale.t("超过指定天数的未置顶文本与图片将自动清理", "Expire unpinned items older than N days")
                    ) {
                        HStack(spacing: 8) {
                            Text(vm.retentionDays == 0 ? locale.t("永久", "∞") : "\(vm.retentionDays)d")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .frame(minWidth: 42, alignment: .trailing)
                            Stepper("", value: $vm.retentionDays, in: 0...365, step: 5)
                                .labelsHidden()
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Button(locale.t("保存策略", "Save Policy")) {
                    vm.saveClipboardPolicy()
                }
                .buttonStyle(.borderedProminent)

                Button(locale.t("立即清空未置顶记录", "Clear Unpinned Now"), role: .destructive) {
                    vm.clearUnpinnedClipboard()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Section 3: Shortcuts

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.t("点击键帽框录制组合键（Esc 取消）", "CLICK ANY KEYCAP TO RECORD (ESC TO CANCEL)"))
                SettingsCard {
                    shortcutRecorderRow(
                        field: .clipboard,
                        icon: "clipboard",
                        tint: .blue,
                        title: locale.t("剪贴板历史", "Clipboard History"),
                        subtitle: locale.t("唤起或隐藏悬浮剪贴板面板", "Toggle floating clipboard history panel")
                    )
                    Divider().padding(.leading, 56)

                    shortcutRecorderRow(
                        field: .translate,
                        icon: "character.bubble",
                        tint: .green,
                        title: locale.t("划词 / 文本翻译", "Selection Translate"),
                        subtitle: locale.t("无污染抓取选中文本并立即翻译", "Capture selected text cleanly and translate")
                    )
                    Divider().padding(.leading, 56)

                    shortcutRecorderRow(
                        field: .screenshot,
                        icon: "viewfinder",
                        tint: .purple,
                        title: locale.t("截图 & 贴图", "Screenshot & Pin"),
                        subtitle: locale.t("框选区域进行标注、贴图、OCR 或翻译", "Select region to annotate, pin, OCR, or translate")
                    )
                }
            }

            HStack(spacing: 10) {
                Button(locale.t("保存快捷键", "Save Shortcuts")) {
                    vm.saveShortcuts()
                }
                .buttonStyle(.borderedProminent)

                Button(locale.t("恢复默认", "Reset Defaults")) {
                    vm.resetShortcuts()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func shortcutRecorderRow(
        field: ShortcutField,
        icon: String,
        tint: Color,
        title: String,
        subtitle: String
    ) -> some View {
        let isRecording = vm.recordingField == field
        let raw = vm.shortcutValue(for: field)
        let display = HotKeyManager.formatDisplay(raw)

        return IconSettingsRow(icon: icon, iconTint: tint, title: title, subtitle: subtitle) {
            Button {
                vm.toggleRecording(for: field)
            } label: {
                HStack(spacing: 6) {
                    if isRecording {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                        Text(locale.t("按下组合键...", "Press keys..."))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.accentColor)
                    } else {
                        Text(display)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    }
                }
                .frame(minWidth: 112)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    isRecording ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(isRecording ? Color.accentColor : Color.primary.opacity(0.11), lineWidth: isRecording ? 1.5 : 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Section 4: Plugins

    private var pluginsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                SectionCaption(locale.t("已安装翻译引擎", "INSTALLED ENGINES"))
                Spacer()
                HStack(spacing: 8) {
                    Button {
                        vm.reloadPlugins()
                    } label: {
                        Label(locale.t("重载", "Reload"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)

                    Button {
                        vm.openPluginsFolder()
                    } label: {
                        Label(locale.t("插件目录", "Folder"), systemImage: "folder")
                    }
                    .controlSize(.small)
                }
            }

            VStack(spacing: 10) {
                ForEach(vm.plugins) { plugin in
                    pluginCard(plugin)
                }
            }

            // Custom Plugin Installer Card
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.t("安装自定义 HTTP / LLM 翻译插件", "INSTALL CUSTOM HTTP / LLM PLUGIN"))
                SettingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text(locale.t("预设模板：", "Templates:"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(PluginTemplates.presets) { preset in
                                Button(preset.name) {
                                    vm.applyPresetTemplate(preset)
                                }
                                .controlSize(.small)
                            }
                        }

                        TextEditor(text: $vm.customPluginJson)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(height: 150)
                            .padding(6)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                            )

                        HStack {
                            Spacer()
                            Button(locale.t("安装 / 更新插件", "Install / Update Plugin")) {
                                vm.installCustomPlugin()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private func pluginCard(_ plugin: TranslatorPluginView) -> some View {
        let isExpanded = vm.expandedPluginId == plugin.id
        let isTesting = vm.testingPluginId == plugin.id

        return SettingsCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(plugin.name)
                                .font(.system(size: 13.5, weight: .semibold))
                            if plugin.is_default {
                                BadgePill(text: locale.t("默认", "Default"), tint: .accentColor)
                            }
                            BadgePill(
                                text: plugin.builtin ? locale.t("内置", "Built-in") : locale.t("自定义", "Custom"),
                                tint: .secondary
                            )
                            if !plugin.configured {
                                BadgePill(text: locale.t("待配置", "Setup Required"), tint: .orange)
                            }
                        }
                        Text(plugin.description)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Button { vm.movePlugin(plugin, direction: "up") } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.borderless)
                        .help(locale.t("提高优先级", "Move Up"))

                        Button { vm.movePlugin(plugin, direction: "down") } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless)
                        .help(locale.t("降低优先级", "Move Down"))

                        if plugin.enabled && !plugin.is_default {
                            Button(locale.t("设为默认", "Default")) {
                                vm.setDefaultPlugin(plugin)
                            }
                            .controlSize(.small)
                        }

                        if !plugin.config_schema.isEmpty {
                            Button(isExpanded ? locale.t("收起", "Hide") : locale.t("配置", "Config")) {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    vm.expandedPluginId = isExpanded ? nil : plugin.id
                                }
                            }
                            .controlSize(.small)
                        }

                        Button {
                            vm.testPlugin(plugin)
                        } label: {
                            if isTesting {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(locale.t("测试", "Test"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTesting)

                        Toggle("", isOn: Binding(
                            get: { plugin.enabled },
                            set: { _ in vm.togglePlugin(plugin) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if isExpanded && !plugin.config_schema.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(plugin.config_schema) { field in
                            pluginConfigFieldView(plugin: plugin, field: field)
                        }

                        HStack {
                            if !plugin.builtin {
                                Button(locale.t("删除插件", "Delete"), role: .destructive) {
                                    vm.deleteCustomPlugin(plugin)
                                }
                                .controlSize(.small)
                            }
                            Spacer()
                            Button(locale.t("保存配置", "Save Config")) {
                                vm.savePluginConfig(plugin)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                    .padding(14)
                    .background(Color.primary.opacity(0.025))
                } else if !plugin.builtin && plugin.config_schema.isEmpty {
                    Divider()
                    HStack {
                        Spacer()
                        Button(locale.t("删除插件", "Delete"), role: .destructive) {
                            vm.deleteCustomPlugin(plugin)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func pluginConfigFieldView(plugin: TranslatorPluginView, field: PluginFieldSpec) -> some View {
        let binding = Binding<String>(
            get: { vm.configValue(pluginId: plugin.id, key: field.key) },
            set: { vm.setConfigValue($0, pluginId: plugin.id, key: field.key) }
        )

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(field.label)
                    .font(.system(size: 12, weight: .medium))
                if field.required {
                    Text("*").foregroundStyle(.red).font(.caption)
                }
            }

            switch field.field_type {
            case "secret":
                SecureField(field.placeholder ?? "", text: binding)
                    .textFieldStyle(.roundedBorder)
            case "textarea":
                TextEditor(text: binding)
                    .font(.system(size: 12))
                    .frame(height: 62)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            case "select":
                Picker("", selection: binding) {
                    ForEach(field.options ?? [], id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
                .labelsHidden()
            case "boolean":
                Toggle("", isOn: Binding(
                    get: { binding.wrappedValue.lowercased() == "true" },
                    set: { binding.wrappedValue = $0 ? "true" : "false" }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            default:
                TextField(field.placeholder ?? "", text: binding)
                    .textFieldStyle(.roundedBorder)
            }

            if let desc = field.description, !desc.isEmpty {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Refined macOS Native UI Components

/// Crisp vector recreation of PinClip's official squircle clipboard + pin app icon.
private struct PinClipBrandMark: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            DesignTokens.brandGradientStart,
                            DesignTokens.brandGradientEnd
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.45), Color.white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                )
                .shadow(color: Color.blue.opacity(0.26), radius: 3, y: 1)

            // Minimal clipboard frame + centered pin dot/stem matching app-icon.png
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.11, style: .continuous)
                    .stroke(Color.white, lineWidth: size * 0.085)
                    .frame(width: size * 0.46, height: size * 0.54)
                    .offset(y: size * 0.04)

                Capsule()
                    .fill(Color.white)
                    .frame(width: size * 0.24, height: size * 0.10)
                    .offset(y: -size * 0.23)

                VStack(spacing: -size * 0.02) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: size * 0.16, height: size * 0.16)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: size * 0.065, height: size * 0.15)
                }
                .offset(y: size * 0.04)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct SidebarToast: View {
    let text: String
    let isError: Bool

    var body: some View {
        let tint: Color = isError ? .red : .green
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(tint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(tint.opacity(0.22), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)
    }
}

private struct SectionCaption: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: DesignTokens.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.cardRadius, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.03), radius: 2, y: 1)
    }
}

private struct IconSettingsRow<Control: View>: View {
    let icon: String
    let iconTint: Color
    let title: String
    let subtitle: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconTint.opacity(0.13))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(iconTint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

private struct QuickLaunchTile: View {
    let icon: String
    let title: String
    let shortcut: String
    let tint: Color
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(tint.opacity(0.12))
                        .frame(width: 32, height: 32)
                    Image(systemName: icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(shortcut)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(hovered ? tint.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: hovered ? 1 : 0.75)
            )
            .shadow(color: Color.black.opacity(hovered ? 0.06 : 0.025), radius: hovered ? 4 : 2, y: 1)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct PermissionBadge: View {
    let granted: Bool
    @ObservedObject var locale: ThemeLocaleService

    var body: some View {
        Text(granted ? locale.t("已授权", "Granted") : locale.t("未授权", "Required"))
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(granted ? .green : .orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (granted ? Color.green : Color.orange).opacity(0.14),
                in: Capsule()
            )
    }
}

private struct BadgePill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}
