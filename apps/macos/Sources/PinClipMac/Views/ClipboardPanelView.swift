import AppKit
import SwiftUI

struct ClipboardPanelView: View {
    @ObservedObject var vm: ClipboardViewModel
    @ObservedObject var locale: ThemeLocaleService
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                // Search Bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField(locale.t("搜索剪贴板历史...", "Search clipboard history..."), text: $vm.query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .focused($searchFocused)
                        .onSubmit { vm.pasteSelected() }
                    if !vm.query.isEmpty {
                        Button { vm.query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 12)

                // Filter Pills
                HStack(spacing: 6) {
                    ForEach(filterPills, id: \.0) { tag, title in
                        Button(title) {
                            vm.filter = tag
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: vm.filter == tag ? .semibold : .regular))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            vm.filter == tag ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06),
                            in: Capsule()
                        )
                    }
                    Spacer()
                    Text("\(vm.items.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)

                // List
                if vm.items.isEmpty {
                    Spacer()
                    Text(locale.t("暂无剪贴板记录", "No clipboard history yet"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(vm.items) { item in
                                    ClipboardRowView(
                                        item: item,
                                        isSelected: item.id == vm.selectedId,
                                        imageTitle: locale.t("图片", "Image"),
                                        onSelect: { vm.selectedId = item.id },
                                        onPaste: { vm.paste(item: item) },
                                        onPin: { vm.togglePin(item: item) },
                                        onTranslate: { vm.translate(item: item) },
                                        onDelete: { vm.delete(item: item) }
                                    )
                                    .id(item.id)
                                }
                            }
                            .padding(.horizontal, 10)
                        }
                        .onChange(of: vm.selectedId) { newId in
                            if let newId {
                                withAnimation(.easeOut(duration: 0.12)) {
                                    proxy.scrollTo(newId, anchor: .center)
                                }
                            }
                        }
                    }
                }

                Divider()
                HStack {
                    Text(locale.t("↵ 粘贴 · ↑↓ 选择 · Tab 分类 · ⌘P 置顶 · Esc 关闭", "↵ Paste · ↑↓ Select · Tab Filter · ⌘P Pin · Esc Hide"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(locale.t("清空未置顶", "Clear")) {
                        vm.clearUnpinned()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 450, height: 560)
        .onAppear {
            searchFocused = true
        }
        .onChange(of: vm.focusSearchTrigger) { _ in
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }

    private var filterPills: [(String, String)] {
        [
            ("all", locale.t("全部", "All")),
            ("text", locale.t("文本", "Text")),
            ("image", locale.t("图片", "Image")),
            ("pinned", locale.t("置顶", "Pinned"))
        ]
    }
}

private struct ClipboardRowView: View {
    let item: ClipItem
    let isSelected: Bool
    let imageTitle: String
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onPin: () -> Void
    let onTranslate: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if item.isImage, let path = item.thumbnail_path ?? item.image_path {
                AsyncThumbnailView(path: path)
                    .frame(width: 96, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(imageTitle).font(.system(size: 13, weight: .medium))
                    Text("\(item.image_width ?? 0) × \(item.image_height ?? 0) px")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(item.content)
                    .font(.system(size: 13))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                if !item.isImage {
                    Button(action: onTranslate) { Image(systemName: "character.book.closed") }
                        .buttonStyle(.borderless)
                }
                Button(action: onPin) {
                    Image(systemName: item.pinned ? "pin.fill" : "pin")
                        .foregroundStyle(item.pinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                Button(action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isSelected ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onPaste() }
        .onTapGesture { onSelect() }
    }
}

private struct AsyncThumbnailView: View {
    let path: String
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color.primary.opacity(0.06)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { load() }
        .onChange(of: path) { _ in load() }
    }

    private func load() {
        if let cached = ThumbnailCache.shared.cachedImage(for: path) {
            image = cached
            return
        }
        let targetPath = path
        ThumbnailCache.shared.loadThumbnail(path: targetPath) { loaded in
            if targetPath == path {
                image = loaded
            }
        }
    }
}
