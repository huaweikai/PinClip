import Carbon
import Foundation

enum MacHotKeyAction: UInt32, CaseIterable {
    case clipboard = 1
    case translate = 2
    case screenshotAnnotate = 4
    case pinClipboard = 8
    case cancelDelayCapture = 16
    case pasteStackNext = 32
}

struct ParsedMacShortcut {
    let keyCode: UInt32
    let modifiers: UInt32
    let displayString: String
}

/// Dynamic Carbon global hotkey registrar synced with `pinclip-core`'s `ShortcutConfig`.
final class HotKeyManager {
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var delayCancelRef: EventHotKeyRef?
    private var pasteStackNextRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var currentConfig: ShortcutConfig?
    private var suspended: Bool = false
    private let onTrigger: (MacHotKeyAction) -> Void

    init(onTrigger: @escaping (MacHotKeyAction) -> Void) {
        self.onTrigger = onTrigger
        installHandler()
    }

    deinit {
        unregisterDelayCancel()
        unregisterPasteStackNext()
        unregisterAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }

    @discardableResult
    func apply(config: ShortcutConfig) -> [String] {
        currentConfig = config
        guard !suspended else { return [] }
        return registerCurrentConfig()
    }

    func suspend() {
        suspended = true
        unregisterAll()
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        _ = registerCurrentConfig()
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRefs.removeAll()
    }

    func registerDelayCancel() -> Bool {
        guard delayCancelRef == nil else { return true }
        return Self.register(.cancelDelayCapture, keyCode: UInt32(kVK_Escape), modifiers: 0, ref: &delayCancelRef) == noErr
    }

    func unregisterDelayCancel() {
        guard let delayCancelRef else { return }
        UnregisterEventHotKey(delayCancelRef)
        self.delayCancelRef = nil
    }

    func registerPasteStackNext() -> Bool {
        guard pasteStackNextRef == nil else { return true }
        return Self.register(
            .pasteStackNext,
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: UInt32(optionKey | shiftKey),
            ref: &pasteStackNextRef
        ) == noErr
    }

    func unregisterPasteStackNext() {
        guard let pasteStackNextRef else { return }
        UnregisterEventHotKey(pasteStackNextRef)
        self.pasteStackNextRef = nil
    }

    private static func register(
        _ action: MacHotKeyAction, keyCode: UInt32, modifiers: UInt32, ref: inout EventHotKeyRef?
    ) -> OSStatus {
        #if DEBUG
        let signature = OSType(0x50434C44) // 'PCLD'
        #else
        let signature = OSType(0x50434C50) // 'PCLP'
        #endif
        return RegisterEventHotKey(
            keyCode, modifiers, EventHotKeyID(signature: signature, id: action.rawValue),
            GetEventDispatcherTarget(), 0, &ref
        )
    }

    @discardableResult
    private func registerCurrentConfig() -> [String] {
        unregisterAll()
        guard let config = currentConfig else { return [] }

        let entries: [(MacHotKeyAction, String, String)] = [
            (.clipboard, "Clipboard", config.clipboard),
            (.translate, "Translate", config.translate),
            (.screenshotAnnotate, "Screenshot & Pin", config.screenshot),
            (.pinClipboard, "Pin Clipboard", config.pin_clipboard)
        ]

        var errors: [String] = []
        for (action, label, raw) in entries {
            guard let parsed = Self.parseShortcut(raw) else {
                errors.append("\(label): unsupported shortcut '\(raw)'")
                continue
            }
            var ref: EventHotKeyRef?
            let status = Self.register(action, keyCode: parsed.keyCode, modifiers: parsed.modifiers, ref: &ref)
            if status == noErr {
                hotKeyRefs.append(ref)
            } else {
                errors.append("\(label) (\(parsed.displayString)): OSStatus \(status)")
            }
        }
        return errors
    }

    private func installHandler() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return noErr }
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if status == noErr, let action = MacHotKeyAction(rawValue: hkID.id) {
                    let mgr = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                    DispatchQueue.main.async { [weak mgr] in
                        mgr?.onTrigger(action)
                    }
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandler
        )
    }

    static func formatDisplay(_ raw: String) -> String {
        parseShortcut(raw)?.displayString ?? raw
    }

    static func parseShortcut(_ raw: String) -> ParsedMacShortcut? {
        let parts = raw
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }

        var modifiers: UInt32 = 0
        var keyToken: String?
        var modSymbols: [String] = []

        var hasCtrl = false
        var hasAlt = false
        var hasShift = false
        var hasCmd = false

        for part in parts {
            switch part.lowercased() {
            case "ctrl", "control":
                hasCtrl = true
                modifiers |= UInt32(controlKey)
            case "alt", "option", "opt":
                hasAlt = true
                modifiers |= UInt32(optionKey)
            case "shift":
                hasShift = true
                modifiers |= UInt32(shiftKey)
            case "cmd", "command", "super", "meta", "win", "cmdorctrl", "commandorcontrol":
                hasCmd = true
                modifiers |= UInt32(cmdKey)
            default:
                keyToken = part
            }
        }

        guard modifiers != 0, let token = keyToken, let (keyCode, keyLabel) = mapKeyCode(token) else {
            return nil
        }

        if hasCtrl { modSymbols.append("⌃") }
        if hasAlt { modSymbols.append("⌥") }
        if hasShift { modSymbols.append("⇧") }
        if hasCmd { modSymbols.append("⌘") }

        return ParsedMacShortcut(
            keyCode: keyCode,
            modifiers: modifiers,
            displayString: modSymbols.joined() + keyLabel
        )
    }

    private static func mapKeyCode(_ rawToken: String) -> (UInt32, String)? {
        let upper = rawToken.uppercased()
        let table: [String: (Int, String)] = [
            "A": (kVK_ANSI_A, "A"), "B": (kVK_ANSI_B, "B"), "C": (kVK_ANSI_C, "C"),
            "D": (kVK_ANSI_D, "D"), "E": (kVK_ANSI_E, "E"), "F": (kVK_ANSI_F, "F"),
            "G": (kVK_ANSI_G, "G"), "H": (kVK_ANSI_H, "H"), "I": (kVK_ANSI_I, "I"),
            "J": (kVK_ANSI_J, "J"), "K": (kVK_ANSI_K, "K"), "L": (kVK_ANSI_L, "L"),
            "M": (kVK_ANSI_M, "M"), "N": (kVK_ANSI_N, "N"), "O": (kVK_ANSI_O, "O"),
            "P": (kVK_ANSI_P, "P"), "Q": (kVK_ANSI_Q, "Q"), "R": (kVK_ANSI_R, "R"),
            "S": (kVK_ANSI_S, "S"), "T": (kVK_ANSI_T, "T"), "U": (kVK_ANSI_U, "U"),
            "V": (kVK_ANSI_V, "V"), "W": (kVK_ANSI_W, "W"), "X": (kVK_ANSI_X, "X"),
            "Y": (kVK_ANSI_Y, "Y"), "Z": (kVK_ANSI_Z, "Z"),
            "0": (kVK_ANSI_0, "0"), "1": (kVK_ANSI_1, "1"), "2": (kVK_ANSI_2, "2"),
            "3": (kVK_ANSI_3, "3"), "4": (kVK_ANSI_4, "4"), "5": (kVK_ANSI_5, "5"),
            "6": (kVK_ANSI_6, "6"), "7": (kVK_ANSI_7, "7"), "8": (kVK_ANSI_8, "8"),
            "9": (kVK_ANSI_9, "9"),
            "F1": (kVK_F1, "F1"), "F2": (kVK_F2, "F2"), "F3": (kVK_F3, "F3"),
            "F4": (kVK_F4, "F4"), "F5": (kVK_F5, "F5"), "F6": (kVK_F6, "F6"),
            "F7": (kVK_F7, "F7"), "F8": (kVK_F8, "F8"), "F9": (kVK_F9, "F9"),
            "F10": (kVK_F10, "F10"), "F11": (kVK_F11, "F11"), "F12": (kVK_F12, "F12"),
            "F13": (kVK_F13, "F13"), "F14": (kVK_F14, "F14"), "F15": (kVK_F15, "F15"),
            "F16": (kVK_F16, "F16"), "F17": (kVK_F17, "F17"), "F18": (kVK_F18, "F18"),
            "F19": (kVK_F19, "F19"), "F20": (kVK_F20, "F20"),
            "SPACE": (kVK_Space, "Space"),
            "TAB": (kVK_Tab, "⇥"),
            "ENTER": (kVK_Return, "↩"),
            "RETURN": (kVK_Return, "↩"),
            "BACKSPACE": (kVK_Delete, "⌫"),
            "DELETE": (kVK_ForwardDelete, "⌦"),
            "HOME": (kVK_Home, "↖"),
            "END": (kVK_End, "↘"),
            "PAGEUP": (kVK_PageUp, "⇞"),
            "PAGEDOWN": (kVK_PageDown, "⇟"),
            "UP": (kVK_UpArrow, "↑"),
            "DOWN": (kVK_DownArrow, "↓"),
            "LEFT": (kVK_LeftArrow, "←"),
            "RIGHT": (kVK_RightArrow, "→"),
            "-": (kVK_ANSI_Minus, "-"),
            "=": (kVK_ANSI_Equal, "="),
            "[": (kVK_ANSI_LeftBracket, "["),
            "]": (kVK_ANSI_RightBracket, "]"),
            ";": (kVK_ANSI_Semicolon, ";"),
            "'": (kVK_ANSI_Quote, "'"),
            ",": (kVK_ANSI_Comma, ","),
            ".": (kVK_ANSI_Period, "."),
            "/": (kVK_ANSI_Slash, "/"),
            "\\": (kVK_ANSI_Backslash, "\\"),
            "`": (kVK_ANSI_Grave, "`")
        ]
        guard let hit = table[upper] else { return nil }
        return (UInt32(hit.0), hit.1)
    }
}
