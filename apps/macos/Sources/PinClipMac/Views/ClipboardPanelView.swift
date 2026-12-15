import AppKit
import SwiftUI

struct ClipboardPanelView: View {
    @ObservedObject var client: PinClipClient
    var onDismiss: () -> Void
    var onTranslateText: (String) -> Void

    @State private var query: String = ""
    @State private var filter: String = "all"
    @State private var items: [ClipItem] = []
    @State private var selectedId: Int64?

    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                // Search Bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索剪贴板历史...", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .onChange(of: query) { _, _ in reload() }
                        .onSubmit { pasteSelected() }
                    if !query.isEmpty {
                        Button { query = "" } label: {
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
                    ForEach([("all", "全部"), ("text", "文本"), ("image", "图片"), ("pinned", "置顶")], id: \.0) { tag, title in
                        Button(title) {
                            filter = tag
                            reload()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: filter == tag ? .semibold : .regular))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            filter == tag ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06),
                            in: Capsule()
                        )
                    }
                    Spacer()
                    Text("\(items.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)

                // List
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(items) { item in
                            ClipboardRowView(
                                item: item,
                                isSelected: item.id == selectedId,
                                onSelect: { selectedId = item.id },
                                onPaste: { paste(item: item) },
                                onPin: {
                                    _ = try? client.togglePin(id: item.id)
                                    reload()
                                },
                                onTranslate: {
                                    onDismiss()
                                    onTranslateText(item.content)
                                },
                                onDelete: {
                                    try? client.deleteItem(id: item.id)
                                    reload()
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                }

                Divider()
                HStack {
                    Text("↵ 粘贴 · ⌘P 置顶 · Esc 关闭")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清空未置顶") {
                        try? client.clearUnpinned()
                        reload()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 440, height: 560)
        .onAppear { reload() }
        .onChange(of: client.clipboardVersion) { _, _ in reload() }
    }

    private func reload() {
        items = (try? client.listClipboard(query: query, filter: filter)) ?? []
        if selectedId == nil || !items.contains(where: { $0.id == selectedId }) {
            selectedId = items.first?.id
        }
    }

    private func pasteSelected() {
        guard let item = items.first(where: { $0.id == selectedId }) ?? items.first else { return }
        paste(item: item)
    }

    private func paste(item: ClipItem) {
        onDismiss()
        _ = try? client.copyClipboardItem(id: item.id, autoPaste: true)
    }
}

private struct ClipboardRowView: View {
    let item: ClipItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onPin: () -> Void
    let onTranslate: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if item.isImage, let path = item.thumbnail_path ?? item.image_path, let nsImg = NSImage(contentsOfFile: path) {
                Image(nsImage: nsImg)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 110, maxHeight: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text("图片").font(.system(size: 13, weight: .medium))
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
                    Button(action: onTranslate) { Image(systemName: "translate") }.buttonStyle(.borderless)
                }
                Button(action: onPin) {
                    Image(systemName: item.pinned ? "pin.fill" : "pin")
                        .foregroundStyle(item.pinned ? Color.accentColor : Color.secondary)
                }.buttonStyle(.borderless)
                Button(action: onDelete) { Image(systemName: "trash") }.buttonStyle(.borderless)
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
