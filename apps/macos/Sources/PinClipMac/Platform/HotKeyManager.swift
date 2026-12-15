import Carbon
import Foundation

enum MacHotKeyAction: UInt32 {
    case clipboard = 1
    case translate = 2
    case screenshotTranslate = 3
    case screenshotAnnotate = 4
}

final class HotKeyManager {
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var eventHandler: EventHandlerRef?
    private let onTrigger: (MacHotKeyAction) -> Void

    init(onTrigger: @escaping (MacHotKeyAction) -> Void) {
        self.onTrigger = onTrigger
        installHandler()
    }

    deinit {
        unregisterAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }

    func registerDefaults() {
        unregisterAll()
        // Option+V (clipboard), Option+T (translate), Option+S (screenshot translate), Option+A (screenshot)
        register(action: .clipboard, keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(optionKey))
        register(action: .translate, keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(optionKey))
        register(action: .screenshotTranslate, keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(optionKey))
        register(action: .screenshotAnnotate, keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey))
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            if let ref { UnregisterEventHotKey(ref) }
        }
        hotKeyRefs.removeAll()
    }

    private func register(action: MacHotKeyAction, keyCode: UInt32, modifiers: UInt32) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x50434C50), id: action.rawValue) // 'PCLP'
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetEventDispatcherTarget(), 0, &ref)
        if status == noErr {
            hotKeyRefs.append(ref)
        }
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
                    DispatchQueue.main.async { mgr.onTrigger(action) }
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandler
        )
    }
}
