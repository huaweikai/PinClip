import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var locale: ThemeLocaleService
    @StateObject private var versionCopyMorph = PinCheckMorphState()
    @State private var confirmClearHistory = false
    @State private var confirmRestoreBackup = false
    @State private var pendingRestoreVersion: String?
    @State private var previewHistoryItem: TranslateHistoryItem?

    private var motionOptions: [PinSegmentedOption<String>] {
        [
            PinSegmentedOption(value: "full", title: locale.str(L10n.Settings.motionFull)),
            PinSegmentedOption(value: "simplified", title: locale.str(L10n.Settings.motionSimplified)),
            PinSegmentedOption(value: "off", title: locale.str(L10n.Settings.motionOff))
        ]
    }

    private var sidebarSelection: Binding<SettingsSection?> {
        Binding(
            get: { vm.selectedSection },
            set: { next in
                if let next {
                    if PinMotion.isOff {
                        vm.selectedSection = next
                    } else {
                        withAnimation(PinMotion.resolved(DesignTokens.Motion.Spring.gentle)) {
                            vm.selectedSection = next
                        }
                    }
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
                sidebarRow(.history, title: locale.str(L10n.Settings.tabHistory), icon: PinClipIcons.navHistory)
                sidebarRow(.backup, title: locale.str(L10n.Settings.tabBackup), icon: "icloud")
                sidebarRow(.about, title: locale.str(L10n.Settings.tabAbout), icon: PinClipIcons.navAbout)
            } header: {
                HStack(spacing: 9) {
                    PinClipBrandMark(size: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(locale.str(L10n.App.name))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(vm.displayVersion)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    DesignTokens.Theme.Control.keycap.color,
                                    in: Capsule()
                                )
                        }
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
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(sidebarBadgeFill(for: section))
                    .frame(width: 22, height: 22)
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white)
            }
            Text(title)
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .foregroundStyle(.primary)
        }
        .padding(.vertical, 3)
        .tag(section)
    }

    private func sidebarBadgeFill(for section: SettingsSection) -> AnyShapeStyle {
        switch section {
        case .general:
            return AnyShapeStyle(DesignTokens.Aurora.swiftUIDiagonalGradient)
        case .clipboard:
            return AnyShapeStyle(Color(nsColor: DesignTokens.ContentType.image))
        case .shortcuts:
            return AnyShapeStyle(Color(nsColor: DesignTokens.ContentType.code))
        case .plugins:
            return AnyShapeStyle(Color(nsColor: DesignTokens.ContentType.file))
        case .history:
            return AnyShapeStyle(Color(nsColor: DesignTokens.ContentType.text))
        case .backup:
            return AnyShapeStyle(DesignTokens.Aurora.mid.color)
        case .about:
            return AnyShapeStyle(Color(nsColor: DesignTokens.ContentType.link))
        }
    }

    private func sectionTitle(for section: SettingsSection) -> String {
        switch section {
        case .general: return locale.str(L10n.Settings.tabGeneral)
        case .clipboard: return locale.str(L10n.Settings.tabClipboard)
        case .shortcuts: return locale.str(L10n.Settings.tabShortcuts)
        case .plugins: return locale.str(L10n.Settings.tabPlugins)
        case .history: return locale.str(L10n.Settings.tabHistory)
        case .backup: return locale.str(L10n.Settings.tabBackup)
        case .about: return locale.str(L10n.Settings.tabAbout)
        }
    }

    // MARK: - Detail Pane

    private var detailContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
                switch vm.selectedSection {
                case .general:
                    generalSection
                case .clipboard:
                    clipboardSection
                case .shortcuts:
                    shortcutsSection
                case .plugins:
                    pluginsSection
                case .history:
                    historySection
                case .backup:
                    backupSection
                case .about:
                    aboutSection
                }
            }
            .id(vm.selectedSection)
            .transition(
                PinMotion.allowsTransform
                    ? .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 8)),
                        removal: .opacity
                    )
                    : .opacity
            )
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.vertical, DesignTokens.Space.s5)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .animation(PinMotion.resolved(DesignTokens.Motion.Spring.gentle), value: vm.selectedSection)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.55))
        .overlay(alignment: .bottom) {
            if let err = vm.errorBanner {
                SidebarToast(text: err, isError: true)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let status = vm.statusBanner {
                SidebarToast(text: status, isError: false)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: vm.statusBanner)
        .animation(PinMotion.resolved(DesignTokens.Motion.Spring.bouncy), value: vm.errorBanner)
    }

    // MARK: - Section 1: General

    private func packMeta(_ id: String) -> (icon: String, tint: Color, title: String, subtitle: String) {
        switch id {
        case "ocr-ppocr":
            return (
                PinClipIcons.ocrTranslate,
                .blue,
                locale.str(L10n.Settings.packOcrPpocrTitle),
                locale.str(L10n.Settings.packOcrPpocrDesc)
            )
        case "privacy-ner":
            return (
                PinClipIcons.privacyShield,
                .green,
                locale.str(L10n.Settings.packPrivacyNerTitle),
                locale.str(L10n.Settings.packPrivacyNerDesc)
            )
        default:
            return (PinClipIcons.navPlugins, .blue, id, "")
        }
    }

    private func packStatusText(_ pack: PackStatus) -> String {
        if let error = pack.error, !error.isEmpty {
            return locale.str(L10n.Settings.packsStatusErrorPrefix) + error
        }
        if pack.installed {
            let prefix = pack.source == "bundled"
                ? locale.str(L10n.Settings.packsStatusBundledPrefix)
                : locale.str(L10n.Settings.packsStatusUserPrefix)
            return prefix + (pack.version ?? "?")
        }
        return locale.str(L10n.Settings.packsStatusNone)
    }

    private func packStatusTint(_ pack: PackStatus) -> Color {
        if let error = pack.error, !error.isEmpty {
            return DesignTokens.Theme.Status.danger.color
        }
        if pack.installed {
            return DesignTokens.Theme.Status.success.color
        }
        return Color(nsColor: .secondaryLabelColor)
    }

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

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: "sparkles",
                        iconTint: Color(nsColor: DesignTokens.ContentType.code),
                        title: locale.str(L10n.Settings.motionTitle),
                        subtitle: locale.str(L10n.Settings.motionDesc)
                    ) {
                        PinSegmentedControl(
                            options: motionOptions,
                            selection: $vm.motionLevel,
                            compact: true,
                            onSelect: { val in
                                vm.updateMotionLevel(val)
                            }
                        )
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.pinFilled,
                        iconTint: DesignTokens.Aurora.mid.color,
                        title: locale.str(L10n.Settings.pinGlowTitle),
                        subtitle: locale.str(L10n.Settings.pinGlowDesc)
                    ) {
                        Toggle("", isOn: $vm.pinFocusGlow)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: vm.pinFocusGlow) { val in
                                vm.updatePinFocusGlow(val)
                            }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.redact,
                        iconTint: DesignTokens.Theme.Status.warning.color,
                        title: locale.str(L10n.Settings.privacyAvatarsTitle),
                        subtitle: locale.str(L10n.Settings.privacyAvatarsDesc)
                    ) {
                        Toggle("", isOn: $vm.privacyRedactAvatars)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: vm.privacyRedactAvatars) { val in
                                vm.updatePrivacyRedactAvatars(val)
                            }
                    }
                }
            }

            // Capability Packs (generic module registry: privacy-ner and future optional packs)
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.packsCaption))
                SettingsCard {
                    ForEach(Array(vm.packs.enumerated()), id: \.element.id) { index, pack in
                        if index > 0 {
                            Divider().padding(.leading, 56)
                        }
                        let meta = packMeta(pack.id)
                        IconSettingsRow(
                            icon: meta.icon,
                            iconTint: meta.tint,
                            title: meta.title,
                            subtitle: meta.subtitle
                        ) {
                            HStack(spacing: 8) {
                                Text(packStatusText(pack))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(packStatusTint(pack))
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 190, alignment: .trailing)
                                if pack.can_remove {
                                    Button(role: .destructive) {
                                        vm.removePack(id: pack.id)
                                    } label: {
                                        Text(locale.str(L10n.Settings.packsRemove))
                                    }
                                    .controlSize(.small)
                                    .disabled(vm.packsBusy)
                                }
                            }
                        }
                    }

                    if !vm.packs.isEmpty {
                        Divider().padding(.leading, 56)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(locale.str(L10n.Settings.packsHint))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Button(locale.str(L10n.Settings.packsImport)) {
                                vm.choosePackToImport()
                            }
                            .controlSize(.small)
                            .disabled(vm.packsBusy)
                            Button(locale.str(L10n.Settings.packsReleases)) {
                                vm.openPackReleases()
                            }
                            .controlSize(.small)
                            .disabled(vm.packsBusy)
                            if vm.packsBusy {
                                ProgressView().controlSize(.small)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }

            // Permissions Card
            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.sectionPermissions))
                SettingsCard {
                    IconSettingsRow(
                        icon: PinClipIcons.accessibility,
                        iconTint: .indigo,
                        title: locale.str(L10n.Settings.permAccessibilityTitle),
                        subtitle: locale.str(L10n.Settings.permAccessibilityDesc)
                    ) {
                        HStack(spacing: 8) {
                            PermissionBadge(granted: vm.permissions.accessibility, locale: locale)
                            Button(locale.str(L10n.Common.open)) {
                                vm.openAccessibilityPrivacySettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.screenRecording,
                        iconTint: .pink,
                        title: locale.str(L10n.Settings.permScreenTitle),
                        subtitle: locale.str(L10n.Settings.permScreenDesc)
                    ) {
                        HStack(spacing: 8) {
                            PermissionBadge(granted: vm.permissions.screen_recording, locale: locale)
                            Button(locale.str(L10n.Common.open)) {
                                vm.openScreenRecordingPrivacySettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.privacyShield,
                        iconTint: .indigo,
                        title: locale.str(L10n.Settings.permFullDiskTitle),
                        subtitle: locale.str(L10n.Settings.permFullDiskDesc)
                    ) {
                        Button(locale.str(L10n.Settings.permFullDiskOpen)) {
                            FullDiskAccess.openSystemSettings()
                        }
                        .controlSize(.small)
                    }

                    Divider().padding(.leading, 14)

                    HStack {
                        Text(locale.str(L10n.Settings.permRecheckHint))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(locale.str(L10n.Settings.permRecheckBtn)) {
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
                        title: locale.str(L10n.Settings.clipConcealedTitle),
                        subtitle: locale.str(L10n.Settings.clipConcealedDesc)
                    ) {
                        Toggle("", isOn: $vm.ignoreConcealed)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: "key.slash.fill",
                        iconTint: .purple,
                        title: locale.str(L10n.Settings.clipSecretsTitle),
                        subtitle: locale.str(L10n.Settings.clipSecretsDesc)
                    ) {
                        Toggle("", isOn: $vm.ignoreSecrets)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    Divider().padding(.leading, 56)

                    IconSettingsRow(
                        icon: PinClipIcons.ocrTranslate,
                        iconTint: .teal,
                        title: locale.str(L10n.Settings.clipImageOcrTitle),
                        subtitle: locale.str(L10n.Settings.clipImageOcrDesc)
                    ) {
                        Toggle("", isOn: $vm.indexImageOcr)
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

            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.clipIgnoredAppsSection))
                SettingsCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .center, spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.red.opacity(0.14))
                                    .frame(width: 30, height: 30)
                                Image(systemName: "app.badge.checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.red)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(locale.str(L10n.Settings.clipIgnoredAppsTitle))
                                    .font(.system(size: 13.5, weight: .medium))
                                Text(locale.str(L10n.Settings.clipIgnoredAppsDesc))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 8) {
                            TextField(
                                locale.str(L10n.Settings.clipIgnoredAppsPlaceholder),
                                text: $vm.ignoredAppDraft
                            )
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                vm.addIgnoredAppFromDraft()
                            }

                            Button(locale.str(L10n.Settings.clipIgnoredAppsAdd)) {
                                vm.addIgnoredAppFromDraft()
                            }
                            .buttonStyle(.bordered)
                            .disabled(vm.ignoredAppDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if vm.ignoredApps.isEmpty {
                            Text(locale.str(L10n.Settings.clipIgnoredAppsEmpty))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 2)
                        } else {
                            SettingsFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                ForEach(vm.ignoredApps, id: \.self) { entry in
                                    HStack(spacing: 5) {
                                        Text(vm.displayLabel(forIgnoredApp: entry))
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(entry)
                                        Button {
                                            vm.removeIgnoredApp(entry)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 12))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule()
                                            .fill(DesignTokens.Theme.Status.dangerSoft.color)
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(DesignTokens.Theme.Status.danger.color.opacity(0.28), lineWidth: 1)
                                    )
                                }
                            }
                        }

                        if !vm.knownApps.isEmpty {
                            Divider()
                            VStack(alignment: .leading, spacing: 8) {
                                Text(locale.str(L10n.Settings.clipIgnoredAppsRecent))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)

                                SettingsFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                                    ForEach(vm.knownApps, id: \.id) { app in
                                        knownAppChip(app)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                }
            }

            HStack(spacing: 10) {
                Button(locale.str(L10n.Settings.clipSave)) {
                    vm.saveClipboardPolicy()
                }
                .buttonStyle(.borderedProminent)

                Button(locale.str(L10n.Settings.clipClear), role: .destructive) {
                    vm.clearUnpinnedClipboard()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private func knownAppChip(_ app: KnownAppItem) -> some View {
        let selected = vm.isKnownAppIgnored(app)
        Button {
            vm.toggleKnownAppIgnored(app)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: selected ? "checkmark.circle.fill" : "plus.circle")
                    .font(.system(size: 11))
                Text(app.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(selected ? DesignTokens.Theme.Status.danger.color : DesignTokens.Theme.Text.secondary.color)
            .background(
                Capsule()
                    .fill(selected ? DesignTokens.Theme.Status.dangerSoft.color : DesignTokens.Theme.Card.rest.color)
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        selected ? DesignTokens.Theme.Status.danger.color.opacity(0.35) : DesignTokens.Theme.Border.hairline.color,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(app.id)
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
                    Divider().padding(.leading, 56)

                    shortcutRecorderRow(
                        field: .pinClipboard,
                        icon: PinClipIcons.pin,
                        tint: .orange,
                        title: locale.str(L10n.Settings.scPinClipboardTitle),
                        subtitle: locale.str(L10n.Settings.scPinClipboardDesc)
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
        let isConflict = vm.conflictField == field
        let raw = vm.shortcutValue(for: field)
        let display = HotKeyManager.formatDisplay(raw)

        return IconSettingsRow(icon: icon, iconTint: tint, title: title, subtitle: subtitle) {
            ShortcutKeycapButton(
                display: display,
                recordingPlaceholder: locale.str(L10n.Settings.scRecording),
                isRecording: isRecording,
                isConflict: isConflict,
                captureCounter: vm.lastCapturedField == field ? vm.capturePopCounter : 0,
                conflictCounter: isConflict ? vm.conflictShakeCounter : 0,
                action: { vm.toggleRecording(for: field) }
            )
        }
    }

    // MARK: - Section: Translation History

    private var isHistoryQueryEmpty: Bool {
        vm.historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var historyFilterOptions: [PinSegmentedOption<String>] {
        [
            PinSegmentedOption(value: "all", title: locale.str(L10n.Settings.historyFilterAll)),
            PinSegmentedOption(
                value: "starred",
                title: locale.str(L10n.Settings.historyFilterStarred),
                icon: PinClipIcons.starFilled
            )
        ]
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.historySubtitle))
                Spacer()
                Menu {
                    Button(locale.str(L10n.Settings.historyExportMd)) {
                        vm.exportTranslateHistory(format: "markdown")
                    }
                    Button(locale.str(L10n.Settings.historyExportCsv)) {
                        vm.exportTranslateHistory(format: "csv")
                    }
                } label: {
                    Label(locale.str(L10n.Settings.historyExportMd), systemImage: PinClipIcons.export)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .disabled(!vm.hasAnyTranslateHistory)

                Button(role: .destructive) {
                    confirmClearHistory = true
                } label: {
                    Label(locale.str(L10n.Settings.historyClearUnstarred), systemImage: PinClipIcons.trash)
                }
                .controlSize(.small)
                .disabled(!vm.hasAnyTranslateHistory)
            }

            HStack(spacing: 10) {
                PinSegmentedControl(
                    options: historyFilterOptions,
                    selection: $vm.historyFilter,
                    compact: true
                )
                .fixedSize()

                HStack(spacing: 8) {
                    Image(systemName: PinClipIcons.search)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                    TextField(locale.str(L10n.Settings.historySearchPlaceholder), text: $vm.historyQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !vm.historyQuery.isEmpty {
                        Button {
                            vm.historyQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(
                    Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 0.75)
                )
            }

            if vm.translateHistory.isEmpty {
                SettingsCard {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: DesignTokens.ContentType.text).opacity(0.13))
                                .frame(width: 30, height: 30)
                            Image(systemName: PinClipIcons.navHistory)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(Color(nsColor: DesignTokens.ContentType.text))
                        }
                        Text(locale.str(isHistoryQueryEmpty ? L10n.Settings.historyEmpty : L10n.Settings.historyNoResult))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                }
            } else {
                SettingsCard {
                    VStack(spacing: 0) {
                        ForEach(Array(vm.translateHistory.enumerated()), id: \.element.id) { index, item in
                            TranslateHistoryRow(
                                item: item,
                                locale: locale,
                                onToggleStar: { vm.toggleHistoryStar(item) },
                                onCopyTranslated: { vm.copyHistoryText(item.translated_text, translated: true) },
                                onCopyOriginal: { vm.copyHistoryText(item.source_text, translated: false) },
                                onOpenTranslate: { vm.openHistoryInTranslate(item) },
                                onDelete: { vm.deleteTranslateHistoryItem(item) },
                                onPreview: { previewHistoryItem = item }
                            )
                            if index < vm.translateHistory.count - 1 {
                                Divider().padding(.leading, 14)
                            }
                        }
                    }
                }
            }
        }
        .confirmationDialog(
            locale.str(L10n.Settings.historyConfirmTitle),
            isPresented: $confirmClearHistory,
            titleVisibility: .visible
        ) {
            Button(locale.str(L10n.Settings.historyClearUnstarred), role: .destructive) {
                vm.clearTranslateHistory()
            }
            Button(locale.str(L10n.Common.cancel), role: .cancel) {}
        } message: {
            Text(locale.str(L10n.Settings.historyConfirmKeepStarred))
        }
        .sheet(item: $previewHistoryItem) { item in
            HistoryPreviewSheet(
                item: item,
                locale: locale,
                onCopyOriginal: { vm.copyHistoryText(item.source_text, translated: false) },
                onCopyTranslated: { vm.copyHistoryText(item.translated_text, translated: true) },
                onClose: { previewHistoryItem = nil }
            )
        }
        .onChange(of: vm.translateHistory) { items in
            if let preview = previewHistoryItem, !items.contains(where: { $0.id == preview.id }) {
                previewHistoryItem = nil
            }
        }
    }

    // MARK: - Section: Backup (WebDAV / iCloud Drive)

    private var backupProviderOptions: [PinSegmentedOption<String>] {
        [
            PinSegmentedOption(value: "webdav", title: locale.str(L10n.Settings.backupProviderWebdav)),
            PinSegmentedOption(
                value: "icloud",
                title: locale.str(L10n.Settings.backupProviderIcloud),
                icon: "icloud"
            )
        ]
    }

    private var backupSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionCaption(locale.str(L10n.Settings.backupSubtitle))

            PinSegmentedControl(
                options: backupProviderOptions,
                selection: $vm.backupProvider,
                onSelect: { provider in
                    vm.selectBackupProvider(provider)
                }
            )
            .frame(maxWidth: 260, alignment: .leading)

            if vm.backupProvider == "icloud" {
                icloudBackupLocationCard
            } else {
                webdavBackupServerCard
            }

            autoBackupCard

            VStack(alignment: .leading, spacing: 8) {
                SectionCaption(locale.str(L10n.Settings.backupSectionOptions))
                SettingsCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(isOn: $vm.backupIncludeImages) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(locale.str(L10n.Settings.backupImagesTitle))
                                    .font(.system(size: 13, weight: .medium))
                                Text(locale.str(L10n.Settings.backupImagesDesc))
                                    .font(.system(size: 11))
                                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            }
                        }
                        .toggleStyle(.switch)

                        Divider()

                        backupField(title: locale.str(L10n.Settings.backupPassphraseTitle)) {
                            SecureField(
                                vm.backupHasSavedPassphrase
                                    ? locale.str(L10n.Settings.backupPassphraseSavedPlaceholder)
                                    : locale.str(L10n.Settings.backupPassphrasePlaceholder),
                                text: $vm.backupPassphrase
                            )
                            .textFieldStyle(.roundedBorder)
                        }
                        Text(vm.backupHasSavedPassphrase
                            ? locale.str(L10n.Settings.backupPassphraseSavedDesc)
                            : locale.str(L10n.Settings.backupPassphraseDesc))
                            .font(.system(size: 11))
                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                        Toggle(isOn: Binding(
                            get: { vm.backupSavePassphrase },
                            set: { vm.setBackupSavePassphrase($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(locale.str(L10n.Settings.backupSavePassphrase))
                                    .font(.system(size: 12, weight: .medium))
                                Text(locale.str(L10n.Settings.backupSavePassphraseDesc))
                                    .font(.system(size: 11))
                                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.switch)
                    }
                    .padding(14)
                }
            }

            HStack(spacing: 10) {
                Button {
                    vm.runBackup()
                } label: {
                    Label(locale.str(L10n.Settings.backupRun), systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.backupBusy)

                Button {
                    vm.openRestoreVersionPicker()
                } label: {
                    Label(locale.str(L10n.Settings.backupRestore), systemImage: "arrow.down.circle")
                }
                .disabled(vm.backupBusy)

                if vm.backupBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
            }

            if let status = vm.backupStatus, !status.isEmpty {
                Text(status)
                    .font(.system(size: 12))
                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .confirmationDialog(
            locale.str(L10n.Settings.backupRestoreConfirmTitle),
            isPresented: $confirmRestoreBackup,
            titleVisibility: .visible
        ) {
            Button(locale.str(L10n.Settings.backupRestoreConfirmBtn), role: .destructive) {
                vm.restoreBackup(version: pendingRestoreVersion)
            }
            Button(locale.str(L10n.Settings.backupRestoreCancel), role: .cancel) {}
        } message: {
            Text(locale.str(L10n.Settings.backupRestoreConfirmMessage))
        }
        .sheet(isPresented: $vm.backupVersionPickerOpen) {
            backupVersionPickerSheet
        }
    }

    private var webdavBackupServerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionCaption(locale.str(L10n.Settings.backupSectionServer))
            SettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    backupField(title: locale.str(L10n.Settings.backupUrlTitle)) {
                        TextField(locale.str(L10n.Settings.backupUrlPlaceholder), text: $vm.backupUrl)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack(alignment: .top, spacing: 12) {
                        backupField(title: locale.str(L10n.Settings.backupUserTitle)) {
                            TextField("", text: $vm.backupUsername)
                                .textFieldStyle(.roundedBorder)
                        }
                        backupField(title: locale.str(L10n.Settings.backupPasswordTitle)) {
                            SecureField("", text: $vm.backupPassword)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    backupField(title: locale.str(L10n.Settings.backupRemoteDirTitle)) {
                        TextField(locale.str(L10n.Settings.backupRemoteDirPlaceholder), text: $vm.backupRemoteDir)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                .padding(14)
            }
        }
    }

    private var icloudBackupLocationCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionCaption(locale.str(L10n.Settings.backupSectionIcloud))
            SettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    backupField(title: locale.str(L10n.Settings.backupIcloudLocationTitle)) {
                        Text(icloudBackupDirText)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(icloudBackupDirText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    backupField(title: locale.str(L10n.Settings.backupIcloudFolderTitle)) {
                        TextField(locale.str(L10n.Settings.backupRemoteDirPlaceholder), text: $vm.backupRemoteDir)
                            .textFieldStyle(.roundedBorder)
                    }
                    if vm.icloudStatus?.available != true {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                            Text(locale.str(L10n.Settings.backupIcloudUnavailable))
                                .font(.system(size: 11))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundColor(DesignTokens.Theme.Status.danger.color)
                    }
                }
                .padding(14)
            }
        }
    }

    private var icloudBackupDirText: String {
        guard let dir = vm.icloudStatus?.dir, !dir.isEmpty else { return "—" }
        return dir
    }

    private var autoBackupCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionCaption(locale.str(L10n.Settings.backupSectionAuto))
            SettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: Binding(
                        get: { vm.backupAutoEnabled },
                        set: { vm.setBackupAutoEnabled($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(locale.str(L10n.Settings.backupAutoEnable))
                                .font(.system(size: 13, weight: .medium))
                            Text(locale.str(L10n.Settings.backupAutoDesc))
                                .font(.system(size: 11))
                                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)

                    HStack(alignment: .top, spacing: 16) {
                        if vm.backupAutoEnabled {
                            backupField(title: locale.str(L10n.Settings.backupAutoInterval)) {
                                Picker("", selection: Binding(
                                    get: { vm.backupAutoIntervalMinutes },
                                    set: { vm.setBackupAutoInterval($0) }
                                )) {
                                    Text(locale.str(L10n.Settings.backupAutoIntervalDaily)).tag(1440)
                                    Text(locale.str(L10n.Settings.backupAutoInterval3days)).tag(4320)
                                    Text(locale.str(L10n.Settings.backupAutoIntervalWeekly)).tag(10080)
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                            }
                        }
                        backupField(title: locale.str(L10n.Settings.backupAutoVersions)) {
                            Picker("", selection: Binding(
                                get: { vm.backupVersionCount },
                                set: { vm.setBackupVersionCount($0) }
                            )) {
                                Text(locale.str(L10n.Settings.backupAutoVersionsLatestOnly)).tag(0)
                                Text(locale.str(L10n.Settings.backupAutoVersions3)).tag(3)
                                Text(locale.str(L10n.Settings.backupAutoVersions5)).tag(5)
                                Text(locale.str(L10n.Settings.backupAutoVersions10)).tag(10)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                    }

                    if vm.backupAutoEnabled && !vm.backupHasSavedPassphrase {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                            Text(locale.str(L10n.Settings.backupAutoUnencryptedHint))
                                .font(.system(size: 11))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundColor(DesignTokens.Theme.Status.danger.color)
                    }

                    Text(vm.backupStatusLine)
                        .font(.system(size: 11))
                        .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
            }
        }
    }

    private var backupVersionPickerSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(locale.str(L10n.Settings.backupPickVersionTitle))
                .font(.system(size: 15, weight: .semibold))

            if vm.backupVersionsBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(locale.str(L10n.Settings.backupPickVersionLoading))
                        .font(.system(size: 12))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if let err = vm.backupVersionError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundColor(DesignTokens.Theme.Status.danger.color)
                    .fixedSize(horizontal: false, vertical: true)
            } else if vm.backupVersions.isEmpty {
                Text(locale.str(L10n.Settings.backupPickVersionEmpty))
                    .font(.system(size: 12))
                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(vm.backupVersions) { version in
                            Button {
                                pendingRestoreVersion = version.latest ? nil : version.name
                                vm.backupVersionPickerOpen = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    confirmRestoreBackup = true
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(version.latest
                                        ? locale.str(L10n.Settings.backupPickVersionLatest)
                                        : (version.created_at_ms.map { SettingsViewModel.formatBackupTimestamp($0) } ?? version.name))
                                    if version.latest {
                                        Text(locale.str(L10n.Settings.backupVersionLatestBadge))
                                            .font(.system(size: 10, weight: .semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(DesignTokens.Theme.Accent.soft.color))
                                    }
                                    Spacer()
                                    if let size = version.size {
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                            .font(.system(size: 11))
                                            .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                                    }
                                }
                                .contentShape(Rectangle())
                                .padding(.vertical, 6)
                                .padding(.horizontal, 8)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 280)
            }

            HStack {
                Spacer()
                Button(locale.str(L10n.Settings.backupPickVersionCancel)) {
                    vm.backupVersionPickerOpen = false
                }
            }
        }
        .padding(18)
        .frame(width: 420)
    }

    private func backupField<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Section 4: Plugins

    private var pluginsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                SectionCaption(locale.t("已安装翻译引擎", "INSTALLED ENGINES"))
                Spacer()
                HStack(spacing: 8) {
                    if vm.pluginDebugLogEnabled {
                        Button {
                            vm.togglePluginDebugLogging()
                        } label: {
                            Label(locale.str(L10n.Settings.pluginDebugLogToggle), systemImage: PinClipIcons.terminal)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button {
                            vm.togglePluginDebugLogging()
                        } label: {
                            Label(locale.str(L10n.Settings.pluginDebugLogToggle), systemImage: PinClipIcons.terminal)
                        }
                        .controlSize(.small)
                    }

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

            glossaryCard

            if vm.pluginDebugLogEnabled || !vm.pluginDebugLogs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        SectionCaption(locale.str(L10n.Settings.pluginDebugLogSection))
                        Spacer()
                        HStack(spacing: 6) {
                            Button {
                                vm.copyPluginDebugLogs()
                            } label: {
                                Label(locale.str(L10n.Settings.pluginDebugLogCopy), systemImage: PinClipIcons.copy)
                            }
                            .controlSize(.small)
                            .disabled(vm.pluginDebugLogs.isEmpty)

                            Button {
                                vm.clearPluginDebugLogs()
                            } label: {
                                Label(locale.str(L10n.Settings.pluginDebugLogClear), systemImage: PinClipIcons.trash)
                            }
                            .controlSize(.small)
                            .disabled(vm.pluginDebugLogs.isEmpty)
                        }
                    }

                    SettingsCard {
                        VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                            Text(locale.str(L10n.Settings.pluginDebugLogDesc))
                                .font(.caption)
                                .foregroundColor(DesignTokens.Theme.Text.secondary.color)

                            if vm.pluginDebugLogs.isEmpty {
                                Text(locale.str(L10n.Settings.pluginDebugLogEmpty))
                                    .font(.system(size: 11.5))
                                    .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(DesignTokens.Space.s2)
                                    .background(
                                        DesignTokens.Theme.Control.track.color,
                                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                    )
                            } else {
                                ScrollView {
                                    Text(vm.formattedPluginDebugLogText)
                                        .font(.system(size: 11, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(DesignTokens.Space.s2)
                                }
                                .frame(minHeight: 120, maxHeight: 240)
                                .background(
                                    Color(nsColor: .textBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                                        .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 1)
                                )
                            }
                        }
                        .padding(14)
                    }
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

    private var glossaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionCaption(locale.str(L10n.Settings.glossarySection))
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(locale.str(L10n.Settings.glossaryDesc))
                        .font(.caption)
                        .foregroundColor(DesignTokens.Theme.Text.secondary.color)

                    HStack(spacing: 8) {
                        TextField(locale.str(L10n.Settings.glossarySourcePlaceholder), text: $vm.glossarySourceDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.addGlossaryEntry() }
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                        TextField(locale.str(L10n.Settings.glossaryTargetPlaceholder), text: $vm.glossaryTargetDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { vm.addGlossaryEntry() }
                        Button(locale.str(L10n.Settings.glossaryAdd)) {
                            vm.addGlossaryEntry()
                        }
                        .controlSize(.small)
                        .disabled(vm.glossarySourceDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if vm.glossaryEntries.isEmpty {
                        Text(locale.str(L10n.Settings.glossaryEmpty))
                            .font(.system(size: 12))
                            .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                    } else {
                        SettingsFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                            ForEach(vm.glossaryEntries, id: \.source) { entry in
                                glossaryChip(entry)
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    private func glossaryChip(_ entry: GlossaryEntry) -> some View {
        let targetText = entry.target.isEmpty
            ? locale.str(L10n.Settings.glossaryKeepOriginal)
            : entry.target
        return HStack(spacing: 5) {
            Text(entry.source)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(DesignTokens.Theme.Text.primary.color)
            Text("→")
                .font(.system(size: 10.5))
                .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
            Text(targetText)
                .font(.system(size: 11.5))
                .foregroundColor(
                    entry.target.isEmpty
                        ? DesignTokens.Theme.Text.secondary.color
                        : DesignTokens.Theme.Accent.fg.color
                )
            Button {
                vm.removeGlossaryEntry(entry)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            DesignTokens.Theme.Control.track.color,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
        )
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
                                BadgePill(text: locale.str(L10n.Common.default), tint: DesignTokens.Aurora.mid.color)
                            }
                            BadgePill(
                                text: plugin.builtin ? locale.str(L10n.Common.builtin) : locale.str(L10n.Common.custom),
                                tint: .secondary
                            )
                            if !plugin.configured {
                                BadgePill(text: locale.str(L10n.Common.setupRequired), tint: DesignTokens.Theme.Status.warning.color)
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
                        .help(locale.str(L10n.Settings.pluginMoveUp))

                        Button { vm.movePlugin(plugin, direction: "down") } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless)
                        .help(locale.str(L10n.Settings.pluginMoveDown))

                        if plugin.enabled && !plugin.is_default {
                            Button(locale.str(L10n.Settings.pluginSetDefault)) {
                                vm.setDefaultPlugin(plugin)
                            }
                            .controlSize(.small)
                        }

                        if !plugin.config_schema.isEmpty {
                            Button(isExpanded ? locale.str(L10n.Settings.pluginHide) : locale.str(L10n.Settings.pluginConfig)) {
                                withAnimation(PinMotion.resolvedFade) {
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
                                Text(locale.str(L10n.Settings.pluginTest))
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
                .padding(.leading, 17)
                .padding(.trailing, 14)
                .padding(.vertical, 12)

                if isExpanded && !plugin.config_schema.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(plugin.config_schema) { field in
                            pluginConfigFieldView(plugin: plugin, field: field)
                        }

                        HStack {
                            if !plugin.builtin {
                                Button(locale.str(L10n.Settings.pluginDelete), role: .destructive) {
                                    vm.deleteCustomPlugin(plugin)
                                }
                                .controlSize(.small)

                                if plugin.custom_spec_json != nil {
                                    Button(locale.str(L10n.Settings.pluginEditJson)) {
                                        vm.editCustomPluginJson(
                                            plugin,
                                            notice: locale.str(L10n.Settings.pluginEditJsonLoaded)
                                        )
                                    }
                                    .controlSize(.small)
                                }
                            }
                            Spacer()
                            Button(locale.str(L10n.Settings.pluginSaveConfig)) {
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
                        if plugin.custom_spec_json != nil {
                            Button(locale.str(L10n.Settings.pluginEditJson)) {
                                vm.editCustomPluginJson(
                                    plugin,
                                    notice: locale.str(L10n.Settings.pluginEditJsonLoaded)
                                )
                            }
                            .controlSize(.small)
                        }
                        Spacer()
                        Button(locale.str(L10n.Settings.pluginDelete), role: .destructive) {
                            vm.deleteCustomPlugin(plugin)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .overlay(alignment: .leading) {
                // Left 3pt accent bar fades in when plugin is enabled / default
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(
                        plugin.is_default
                            ? AnyShapeStyle(DesignTokens.Aurora.swiftUIDiagonalGradient)
                            : AnyShapeStyle(DesignTokens.Theme.Status.success.color)
                    )
                    .frame(width: 3)
                    .padding(.vertical, 8)
                    .padding(.leading, 3)
                    .opacity(plugin.enabled ? 1.0 : 0.0)
                    .animation(PinMotion.resolvedFade, value: plugin.enabled)
                    .animation(PinMotion.resolvedFade, value: plugin.is_default)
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

    // MARK: - Section 5: About (§4.6 App icon + slowly flowing Aurora background when visible)

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.s5) {
            // Hero Banner with slowly flowing Aurora gradient (runs only while About is visible)
            ZStack {
                AuroraFlowingBackdropView()
                    .allowsHitTesting(false)

                VStack(spacing: DesignTokens.Space.s3) {
                    PinClipBrandMark(size: 64)
                        .shadow(color: DesignTokens.Aurora.glow.color.opacity(0.42), radius: 14, y: 5)

                    HStack(spacing: DesignTokens.Space.s2) {
                        Text(locale.str(L10n.App.name))
                            .font(DesignTokens.TypeScale.display.swiftUIFont)
                            .foregroundColor(DesignTokens.Theme.Text.primary.color)

                        Text(vm.displayVersion)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(DesignTokens.Theme.Text.onAccent.color)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(DesignTokens.Aurora.swiftUIGradient, in: Capsule())
                    }

                    Text(locale.str(L10n.About.tagline))
                        .font(DesignTokens.TypeScale.body.swiftUIFont)
                        .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)

                    HStack(spacing: DesignTokens.Space.s2) {
                        AboutHighlightChip(
                            icon: PinClipIcons.clipboard,
                            tint: Color(nsColor: DesignTokens.ContentType.image),
                            text: locale.str(L10n.About.hlClipboard)
                        )
                        AboutHighlightChip(
                            icon: PinClipIcons.screenshot,
                            tint: Color(nsColor: DesignTokens.ContentType.code),
                            text: locale.str(L10n.About.hlScreenshot)
                        )
                        AboutHighlightChip(
                            icon: PinClipIcons.ocrTranslate,
                            tint: Color(nsColor: DesignTokens.ContentType.link),
                            text: locale.str(L10n.About.hlTranslate)
                        )
                    }
                    .padding(.top, 2)

                    HStack(spacing: 10) {
                        Button {
                            vm.copyVersionInfo()
                            versionCopyMorph.trigger()
                        } label: {
                            HStack(spacing: 6) {
                                PinCheckMorphIcon(
                                    icon: PinClipIcons.copy,
                                    isChecked: versionCopyMorph.isChecked,
                                    size: 12,
                                    weight: .semibold,
                                    normalColor: DesignTokens.Theme.Text.onAccent.color
                                )
                                Text(locale.str(L10n.About.copyVersion))
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(DesignTokens.Theme.Text.onAccent.color)
                            }
                            .padding(.horizontal, DesignTokens.Space.s3)
                            .frame(height: 28)
                            .background(
                                DesignTokens.Aurora.swiftUIGradient,
                                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)

                        Button {
                            vm.openRepository()
                        } label: {
                            Label(locale.str(L10n.About.openRepo), systemImage: PinClipIcons.openExternal)
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .controlSize(.regular)

                        Button {
                            vm.openDataFolder()
                        } label: {
                            Label(locale.str(L10n.About.openData), systemImage: PinClipIcons.folder)
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .controlSize(.regular)
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, DesignTokens.Space.s5)
                .padding(.vertical, DesignTokens.Space.s6)
            }
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card + 2, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card + 2, style: .continuous)
                    .stroke(DesignTokens.Theme.Border.strong.color, lineWidth: 0.75)
            )
            .onDisappear {
                versionCopyMorph.reset()
            }

            // Application Info Card
            VStack(alignment: .leading, spacing: DesignTokens.Space.s2) {
                SectionCaption(locale.str(L10n.About.sectionInfo))
                SettingsCard {
                    AboutInfoRow(
                        icon: PinClipIcons.navAbout,
                        tint: DesignTokens.Aurora.mid.color,
                        title: locale.str(L10n.About.version),
                        value: vm.displayVersion,
                        mono: true
                    )
                    Divider().padding(.leading, 56)

                    AboutInfoRow(
                        icon: PinClipIcons.code,
                        tint: Color(nsColor: DesignTokens.ContentType.code),
                        title: locale.str(L10n.About.coreEngine),
                        value: locale.str(L10n.About.coreValue),
                        mono: false
                    )
                    Divider().padding(.leading, 56)

                    AboutInfoRow(
                        icon: "desktopcomputer",
                        tint: Color(nsColor: DesignTokens.ContentType.link),
                        title: locale.str(L10n.About.platform),
                        value: vm.runtimePlatformSummary,
                        mono: true
                    )
                    Divider().padding(.leading, 56)

                    AboutInfoRow(
                        icon: "doc.text",
                        tint: Color(nsColor: DesignTokens.ContentType.image),
                        title: locale.str(L10n.About.license),
                        value: locale.str(L10n.About.licenseValue),
                        mono: false
                    )
                }
            }

            Text(locale.str(L10n.About.copyright))
                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 2)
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
                .fill(DesignTokens.Aurora.swiftUIDiagonalGradient)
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

private struct TranslateHistoryRow: View {
    let item: TranslateHistoryItem
    @ObservedObject var locale: ThemeLocaleService
    let onToggleStar: () -> Void
    let onCopyTranslated: () -> Void
    let onCopyOriginal: () -> Void
    let onOpenTranslate: () -> Void
    let onDelete: () -> Void
    let onPreview: () -> Void

    @State private var hovered = false
    @StateObject private var transCopyMorph = PinCheckMorphState()
    @StateObject private var origCopyMorph = PinCheckMorphState()

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggleStar) {
                Image(systemName: item.starred ? PinClipIcons.starFilled : PinClipIcons.star)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(
                        item.starred
                            ? DesignTokens.Theme.Status.warning.color
                            : DesignTokens.Theme.Text.tertiary.color
                    )
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(locale.str(L10n.Settings.historyStarTooltip))
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.source_text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DesignTokens.Theme.Text.primary.color)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Text(item.translated_text)
                    .font(.system(size: 12.5))
                    .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Text(metaText)
                    .font(DesignTokens.TypeScale.caption.swiftUIFont)
                    .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                PinActionIconButton(
                    spec: PinVectorIcons.preview,
                    size: 13.5,
                    hitSize: 25,
                    help: locale.str(L10n.Settings.historyPreview),
                    action: onPreview
                )
                PinActionIconButton(
                    spec: PinVectorIcons.copy,
                    size: 13,
                    hitSize: 25,
                    isChecked: transCopyMorph.isChecked,
                    help: locale.str(L10n.Settings.historyCopyTrans)
                ) {
                    onCopyTranslated()
                    transCopyMorph.trigger()
                }
                PinActionIconButton(
                    spec: PinVectorIcons.copySource,
                    size: 13,
                    hitSize: 25,
                    isChecked: origCopyMorph.isChecked,
                    help: locale.str(L10n.Settings.historyCopyOrig)
                ) {
                    onCopyOriginal()
                    origCopyMorph.trigger()
                }
                PinActionIconButton(
                    spec: PinVectorIcons.translate,
                    size: 13.5,
                    hitSize: 25,
                    help: locale.str(L10n.Settings.historyOpenTranslate),
                    action: onOpenTranslate
                )
                PinActionIconButton(
                    spec: PinVectorIcons.trash,
                    size: 13,
                    hitSize: 25,
                    tone: .danger,
                    help: locale.str(L10n.Common.delete),
                    action: onDelete
                )
            }
            .opacity(hovered ? 1 : 0.72)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            hovered
                ? DesignTokens.Theme.Card.hover.color
                : Color.clear,
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
        )
        .onHover { hovered = $0 }
    }

    private var metaText: String {
        let sourceName = item.source_lang.map {
            TranslateViewModel.localizedLangName($0, locale: locale)
        } ?? locale.str(L10n.Translate.sourceAuto)
        let targetName = TranslateViewModel.localizedLangName(item.target_lang, locale: locale)
        let time = Date(timeIntervalSince1970: Double(item.created_at) / 1000)
            .formatted(date: .numeric, time: .shortened)
        return "\(sourceName) → \(targetName) · \(item.provider_id) · \(time)"
    }
}

private struct HistoryPreviewSheet: View {
    let item: TranslateHistoryItem
    @ObservedObject var locale: ThemeLocaleService
    let onCopyOriginal: () -> Void
    let onCopyTranslated: () -> Void
    let onClose: () -> Void

    @StateObject private var origCopyMorph = PinCheckMorphState()
    @StateObject private var transCopyMorph = PinCheckMorphState()

    private var sourceName: String {
        item.source_lang.map { TranslateViewModel.localizedLangName($0, locale: locale) }
            ?? locale.str(L10n.Translate.sourceAuto)
    }

    private var targetName: String {
        TranslateViewModel.localizedLangName(item.target_lang, locale: locale)
    }

    private var metaText: String {
        let time = Date(timeIntervalSince1970: Double(item.created_at) / 1000)
            .formatted(date: .numeric, time: .shortened)
        return "\(sourceName) → \(targetName) · \(item.provider_id) · \(time)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(locale.str(L10n.Settings.historyPreviewTitle))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                PinActionIconButton(
                    spec: PinVectorIcons.close,
                    size: 12,
                    hitSize: 24,
                    help: locale.str(L10n.Common.close),
                    action: onClose
                )
            }
            Text(metaText)
                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                .foregroundColor(DesignTokens.Theme.Text.tertiary.color)
                .lineLimit(1)

            HStack(alignment: .top, spacing: 12) {
                columnCard(
                    title: "\(locale.str(L10n.Settings.historyPreviewOrig)) · \(sourceName)",
                    text: item.source_text
                )
                columnCard(
                    title: "\(locale.str(L10n.Settings.historyPreviewTrans)) · \(targetName)",
                    text: item.translated_text
                )
            }
            .frame(height: 290)

            HStack(spacing: 8) {
                Spacer()
                previewCopyButton(
                    title: locale.str(L10n.Settings.historyCopyOrig),
                    spec: PinVectorIcons.copySource,
                    morph: origCopyMorph
                ) {
                    onCopyOriginal()
                    origCopyMorph.trigger()
                }
                previewCopyButton(
                    title: locale.str(L10n.Settings.historyCopyTrans),
                    spec: PinVectorIcons.copy,
                    morph: transCopyMorph
                ) {
                    onCopyTranslated()
                    transCopyMorph.trigger()
                }
                Button(locale.str(L10n.Common.close), action: onClose)
                    .controlSize(.regular)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 680)
    }

    private func columnCard(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
            ScrollView {
                Text(text)
                    .font(.system(size: 13))
                    .foregroundColor(DesignTokens.Theme.Text.primary.color)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Color(nsColor: .textBackgroundColor),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func previewCopyButton(
        title: String,
        spec: PinVectorIconSpec,
        morph: PinCheckMorphState,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                PinCheckMorphVectorIcon(
                    spec: spec,
                    isChecked: morph.isChecked,
                    size: 12.5,
                    normalColor: DesignTokens.Theme.Text.secondary.color
                )
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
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

/// Interactive shortcut keycap with recording breathing pulse, capture bouncy pop, and conflict shake.
private struct ShortcutKeycapButton: View {
    let display: String
    let recordingPlaceholder: String
    let isRecording: Bool
    let isConflict: Bool
    let captureCounter: Int
    let conflictCounter: Int
    let action: () -> Void

    @State private var pulseActive: Bool = false
    @State private var popScale: CGFloat = 1.0
    @State private var shakeValue: CGFloat = 0

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isRecording {
                    Circle()
                        .fill(DesignTokens.Aurora.mid.color)
                        .frame(width: 6, height: 6)
                        .opacity(pulseActive ? 0.35 : 1.0)
                    Text(recordingPlaceholder)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DesignTokens.Aurora.mid.color)
                } else {
                    Text(display)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(isConflict ? DesignTokens.Theme.Status.danger.color : DesignTokens.Theme.Text.primary.color)
                }
            }
            .frame(minWidth: 118)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                backgroundFill,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.control - 1, style: .continuous)
                    .stroke(borderStroke, lineWidth: (isRecording || isConflict) ? 1.5 : 1)
            )
            .scaleEffect(popScale)
            .modifier(PinShakeEffect(amplitude: 5, shakesPerUnit: 3, animatableData: shakeValue))
        }
        .buttonStyle(.plain)
        .onChange(of: isRecording) { recording in
            if recording && PinMotion.allowsLoops {
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                    pulseActive = true
                }
            } else {
                withAnimation(.easeOut(duration: DesignTokens.Motion.Duration.instant)) {
                    pulseActive = false
                }
            }
        }
        .onChange(of: captureCounter) { count in
            guard count > 0, PinMotion.allowsTransform else { return }
            popScale = 1.12
            withAnimation(PinMotion.animation(DesignTokens.Motion.Spring.bouncy)) {
                popScale = 1.0
            }
        }
        .onChange(of: conflictCounter) { count in
            guard count > 0, PinMotion.allowsTransform else { return }
            withAnimation(.easeOut(duration: DesignTokens.Motion.Duration.instant * 3)) {
                shakeValue += 1
            }
        }
        .onDisappear {
            pulseActive = false
        }
    }

    private var backgroundFill: Color {
        if isConflict {
            return DesignTokens.Theme.Status.dangerSoft.color
        }
        if isRecording {
            return DesignTokens.Theme.Accent.soft.color
        }
        return DesignTokens.Theme.Control.keycap.color
    }

    private var borderStroke: Color {
        if isConflict {
            return DesignTokens.Theme.Status.danger.color
        }
        if isRecording {
            return DesignTokens.Aurora.mid.color.opacity(pulseActive ? 0.45 : 1.0)
        }
        return DesignTokens.Theme.Border.hairline.color
    }
}

// MARK: - About Section Visual Components

private struct AboutHighlightChip: View {
    let icon: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(tint)
            Text(text)
                .font(DesignTokens.TypeScale.caption.swiftUIFont)
                .foregroundColor(DesignTokens.Theme.Text.primary.color)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(DesignTokens.Theme.Card.rest.color, in: Capsule())
        .overlay(
            Capsule()
                .stroke(DesignTokens.Theme.Border.hairline.color, lineWidth: 0.75)
        )
    }
}

private struct AboutInfoRow: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String
    let mono: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(0.13))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(tint)
            }
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(DesignTokens.Theme.Text.primary.color)
            Spacer()
            Text(value)
                .font(mono ? DesignTokens.TypeScale.mono.swiftUIFont : DesignTokens.TypeScale.body.swiftUIFont)
                .foregroundColor(DesignTokens.Theme.Text.secondary.color)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// GPU-driven slowly flowing Aurora gradient backdrop for the About hero card.
/// Runs ONLY while mounted in a window and `PinMotion.allowsLoops` is true; removes all animations on detach (0% idle CPU).
private struct AuroraFlowingBackdropView: NSViewRepresentable {
    func makeNSView(context: Context) -> AuroraFlowingBackdropNSView {
        AuroraFlowingBackdropNSView()
    }

    func updateNSView(_ nsView: AuroraFlowingBackdropNSView, context: Context) {
        nsView.refreshAnimation()
    }
}

private final class AuroraFlowingBackdropNSView: NSView {
    private let baseLayer = CALayer()
    private let auroraLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        auroraLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        auroraLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        auroraLayer.locations = [0.0, 0.5, 1.0]

        layer?.addSublayer(baseLayer)
        layer?.addSublayer(auroraLayer)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            auroraLayer.removeAllAnimations()
        } else {
            refreshAnimation()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseLayer.frame = bounds
        auroraLayer.frame = bounds
        CATransaction.commit()
    }

    private func applyColors() {
        let isDark = ThemeColor.isDark(effectiveAppearance)
        baseLayer.backgroundColor = DesignTokens.Theme.Card.rest.cgColor(isDark: isDark)
        let alpha: CGFloat = isDark ? 0.22 : 0.14
        auroraLayer.colors = [
            DesignTokens.Aurora.start.resolved(isDark: isDark).withAlphaComponent(alpha).cgColor,
            DesignTokens.Aurora.mid.resolved(isDark: isDark).withAlphaComponent(alpha * 0.85).cgColor,
            DesignTokens.Aurora.end.resolved(isDark: isDark).withAlphaComponent(alpha).cgColor
        ]
    }

    func refreshAnimation() {
        applyColors()
        auroraLayer.removeAllAnimations()
        guard window != nil, PinMotion.allowsLoops else { return }

        let startAnim = CABasicAnimation(keyPath: "startPoint")
        startAnim.fromValue = CGPoint(x: 0.0, y: 0.0)
        startAnim.toValue = CGPoint(x: 0.35, y: 1.0)
        startAnim.duration = 7.5
        startAnim.autoreverses = true
        startAnim.repeatCount = .infinity
        startAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        let endAnim = CABasicAnimation(keyPath: "endPoint")
        endAnim.fromValue = CGPoint(x: 1.0, y: 1.0)
        endAnim.toValue = CGPoint(x: 0.65, y: 0.0)
        endAnim.duration = 7.5
        endAnim.autoreverses = true
        endAnim.repeatCount = .infinity
        endAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

        auroraLayer.add(startAnim, forKey: "aurora.flow.start")
        auroraLayer.add(endAnim, forKey: "aurora.flow.end")
    }
}

private struct SettingsFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 480
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let width = min(size.width, maxWidth)
            if x > 0 && x + width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = CGSize(width: min(ideal.width, bounds.width), height: ideal.height)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
