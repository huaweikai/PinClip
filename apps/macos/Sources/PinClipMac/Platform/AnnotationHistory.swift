import AppKit

/// Keeps text edits and additions in the same history without snapshotting the canvas.
final class AnnotationHistory: RandomAccessCollection {
    private final class Entry {
        let id: Int
        var item: AnnotationItem

        init(id: Int, item: AnnotationItem) {
            self.id = id
            self.item = item
        }
    }

    private enum Change {
        case add(Entry)
        case remove(Entry)
        case editText(Entry, before: String, beforeColor: NSColor, after: String, afterColor: NSColor)
        case replace(Entry, before: AnnotationItem, after: AnnotationItem)

        var entry: Entry {
            switch self {
            case .add(let entry), .remove(let entry), .editText(let entry, _, _, _, _), .replace(let entry, _, _):
                return entry
            }
        }
    }

    private var entries: [Entry] = []
    private var cachedItems: [AnnotationItem]?
    private var nextID = 0
    private var undoStack: [Change] = []
    private var redoStack: [Change] = []

    var startIndex: Int { entries.startIndex }
    var endIndex: Int { entries.endIndex }
    subscript(index: Int) -> AnnotationItem {
        get { entries[index].item }
        set {
            entries[index].item = newValue
            cachedItems = nil
        }
    }

    var items: [AnnotationItem] {
        if let cachedItems { return cachedItems }
        let items = entries.map(\.item)
        cachedItems = items
        return items
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var redoItems: [AnnotationItem] { redoStack.map { $0.entry.item } }

    func clear() {
        entries.removeAll()
        cachedItems = nil
        undoStack.removeAll()
        redoStack.removeAll()
    }

    func id(at index: Int) -> Int { entries[index].id }
    func index(forID id: Int) -> Int? { entries.firstIndex { $0.id == id } }

    func append(_ item: AnnotationItem) {
        let entry = Entry(id: nextID, item: item)
        nextID += 1
        entries.append(entry)
        record(.add(entry))
    }

    func editText(at index: Int, text: String, color: NSColor) {
        let entry = entries[index]
        guard case .text(let origin, let before, let beforeColor, let size) = entry.item else { return }
        if text.isEmpty {
            remove(at: index)
        } else if text != before || color != beforeColor {
            entry.item = .text(origin, text, color, size)
            record(.editText(entry, before: before, beforeColor: beforeColor, after: text, afterColor: color))
        }
    }

    func remove(at index: Int) {
        record(.remove(entries.remove(at: index)))
    }

    func replace(at index: Int, with item: AnnotationItem) {
        let entry = entries[index]
        let before = entry.item
        entry.item = item
        record(.replace(entry, before: before, after: item))
    }

    func undo() -> Bool {
        guard let change = undoStack.popLast() else { return false }
        apply(change, undoing: true)
        redoStack.append(change)
        return true
    }

    func redo() -> Bool {
        guard let change = redoStack.popLast() else { return false }
        apply(change, undoing: false)
        undoStack.append(change)
        return true
    }

    func forget(at index: Int) {
        let entry = entries.remove(at: index)
        cachedItems = nil
        undoStack.removeAll { $0.entry === entry }
        redoStack.removeAll { $0.entry === entry }
    }

    func forgetAll(where predicate: (AnnotationItem) -> Bool) {
        let ids = Set(entries.filter { predicate($0.item) }.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        cachedItems = nil
        undoStack.removeAll { ids.contains($0.entry.id) }
        redoStack.removeAll { ids.contains($0.entry.id) }
    }

    func restyleItems(_ transform: (AnnotationItem) -> AnnotationItem) {
        for entry in entries { entry.item = transform(entry.item) }
        cachedItems = nil
        for change in redoStack {
            if case .add(let entry) = change {
                entry.item = transform(entry.item)
            }
        }
    }

    private func record(_ change: Change) {
        cachedItems = nil
        undoStack.append(change)
        redoStack.removeAll()
    }

    private func apply(_ change: Change, undoing: Bool) {
        cachedItems = nil
        switch change {
        case .add(let entry) where undoing, .remove(let entry) where !undoing:
            if let index = index(forID: entry.id) { entries.remove(at: index) }
        case .add(let entry), .remove(let entry):
            let index = entries.firstIndex { $0.id > entry.id } ?? entries.endIndex
            entries.insert(entry, at: index)
        case .editText(let entry, let before, let beforeColor, let after, let afterColor):
            if case .text(let origin, _, _, let size) = entry.item {
                entry.item = .text(origin, undoing ? before : after, undoing ? beforeColor : afterColor, size)
            }
        case .replace(let entry, let before, let after):
            entry.item = undoing ? before : after
        }
    }
}
