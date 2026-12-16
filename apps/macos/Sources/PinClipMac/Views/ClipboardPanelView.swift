import AppKit
import SwiftUI

struct ClipboardPanelView: View {
    @ObservedObject var vm: ClipboardViewModel
    @ObservedObject var locale: ThemeLocaleService
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack {
            VisualEffectView(material: .popover, blendingMode: .behindWindow)

            VStack(spacing: 0) {
                searchHeader
                filterBar
                Divider().opacity(0.6)
                contentList
                Divider().opacity(0.6)
                footerBar
            }

            if let preview = vm.previewRow {
                quickPreviewOverlay(row: preview)
            }
        }
        .frame(width: 460, height: 580)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.32), Color.primary.opacity(0.10)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .onAppear {
            searchFocused = true
        }
        .onChange(of: vm.focusSearchTrigger) { _ in
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }

    // MARK: - Top Search Bar

    private var searchHeader: some View {
        HStack(spacing: 9) {
            Image(systemName: PinClipIcons.search)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(locale.str(L10n.Clipboard.searchPlaceholder), text: $vm.query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($searchFocused)
                .onSubmit { vm.pasteSelected() }

            if !vm.query.isEmpty {
                Button { vm.query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                KeycapHint("Esc")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.primary.opacity(0.025))
    }

    // MARK: - Filter Segmented Capsule Bar

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(filterPills, id: \.0) { tag, title in
                    let active = vm.filter == tag
                    Button {
                        vm.filter = tag
                    } label: {
                        Text(title)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                            .foregroundColor(active ? .primary : .secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                active ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2.5)
            .background(Color.primary.opacity(0.06), in: Capsule())

            Spacer()

            Text("\(vm.rows.count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.055), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Pure AppKit NSTableView (Physical Cell Pool, 120fps)

    @ViewBuilder
    private var contentList: some View {
        if vm.rows.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: PinClipIcons.clipboard)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(locale.str(L10n.Clipboard.empty))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ClipboardTableRepresentable(
                rows: vm.rows,
                selectedId: vm.selectedId,
                isChinese: locale.isChinese,
                actions: ClipboardTableActions(
                    onSelect: { id in vm.selectedId = id },
                    onPaste: { item in vm.paste(item: item) },
                    onPreview: { row in vm.openPreview(for: row) },
                    onOpenURL: { url in vm.openURL(url) },
                    onPin: { item in vm.togglePin(item: item) },
                    onTranslate: { item in vm.translate(item: item) },
                    onDelete: { item in vm.delete(item: item) }
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Minimal Keyboard Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                FooterShortcutItem(key: "↵", label: locale.str(L10n.Clipboard.footerPaste))
                FooterShortcutItem(key: "⌘1-9", label: locale.str(L10n.Clipboard.footerQuick))
                FooterShortcutItem(key: "⌘Y", label: locale.str(L10n.Clipboard.footerLook))
                FooterShortcutItem(key: "Tab", label: locale.str(L10n.Clipboard.footerFilter))
            }
            Spacer()
            Button {
                vm.clearUnpinned()
            } label: {
                Text(locale.str(L10n.Clipboard.clearUnpinned))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(locale.str(L10n.Settings.clipClear))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.02))
    }

    // MARK: - Quick Look Preview Overlay

    private func quickPreviewOverlay(row: ClipRowPresentation) -> some View {
        ZStack {
            Color.black.opacity(0.28)
                .onTapGesture { vm.closePreview() }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(locale.str(L10n.Clipboard.previewTitle))
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Text(locale.isChinese ? row.relativeTimeZh : row.relativeTimeEn)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button { vm.closePreview() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider()

                if row.item.isImage {
                    Group {
                        if let img = vm.previewFullImage {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFit()
                                .padding(12)
                        } else {
                            ProgressView()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(vm.previewFullText ?? row.item.content)
                            .font(row.visualKind == .code ? .system(size: 12, design: .monospaced) : .system(size: 13))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    if !row.item.isImage {
                        Text("\(row.charCount) \(locale.str(L10n.Clipboard.unitChars))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else if let w = row.item.image_width, let h = row.item.image_height {
                        Text("\(w) × \(h) px")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !row.item.isImage {
                        Button(locale.str(L10n.Translate.action)) {
                            vm.translate(item: row.item)
                        }
                        .controlSize(.small)
                    }
                    Button(locale.str(L10n.Clipboard.pasteEnter)) {
                        vm.paste(item: row.item)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.22), radius: 14, y: 5)
            .padding(16)
        }
    }

    private var filterPills: [(String, String)] {
        [
            ("all", locale.str(L10n.Clipboard.filterAll)),
            ("text", locale.str(L10n.Clipboard.filterText)),
            ("image", locale.str(L10n.Clipboard.filterImage)),
            ("pinned", locale.str(L10n.Clipboard.filterPinned))
        ]
    }
}

// MARK: - Micro UI Primitives

private struct KeycapHint: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

private struct FooterShortcutItem: View {
    let key: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            KeycapHint(key)
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }
}
