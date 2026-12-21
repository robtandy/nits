import AppKit
import Carbon

/// System-wide keyboard shortcuts (Carbon hot keys) supporting multiple slots
/// (e.g., Lasso mode and Coarse Highlighter mode).
final class HotkeyCenter {

    enum Slot: UInt32, CaseIterable {
        case lasso = 1
        case highlight = 2
    }

    static let defaultLassoKeyCode: UInt32 = 18        // kVK_ANSI_1 ('1')
    static let defaultLassoModifiers: UInt32 = UInt32(controlKey | cmdKey)

    static let defaultHighlightKeyCode: UInt32 = 19    // kVK_ANSI_2 ('2')
    static let defaultHighlightModifiers: UInt32 = UInt32(controlKey | cmdKey)

    fileprivate static let signature: OSType = 0x4E495453 // 'NITS'

    var onTrigger: ((Slot) -> Void)?

    private var hotKeyRefs: [Slot: EventHotKeyRef] = [:]
    private var handlerInstalled = false

    @discardableResult
    func register(slot: Slot, keyCode: UInt32, carbonModifiers: UInt32) -> Bool {
        unregister(slot: slot)
        installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: slot.rawValue)
        let err = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if err == noErr, let ref {
            hotKeyRefs[slot] = ref
            return true
        }
        return false
    }

    func unregister(slot: Slot) {
        if let ref = hotKeyRefs.removeValue(forKey: slot) {
            UnregisterEventHotKey(ref)
        }
    }

    func unregisterAll() {
        for slot in Slot.allCases {
            unregister(slot: slot)
        }
    }

    private func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            hotkeyEventHandler,
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            nil
        )
        handlerInstalled = true
    }
}

private let hotkeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let err = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard err == noErr,
          hotKeyID.signature == HotkeyCenter.signature,
          let slot = HotkeyCenter.Slot(rawValue: hotKeyID.id) else {
        return OSStatus(eventNotHandledErr)
    }
    let center = Unmanaged<HotkeyCenter>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async { center.onTrigger?(slot) }
    return noErr
}

extension HotkeyCenter {

    static func carbonFlags(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }

    /// Valid global hotkeys: a function key, or any key with at least one modifier.
    static func isValidHotkey(keyCode: UInt32, carbonModifiers: UInt32) -> Bool {
        if keyCode == 53 { return false } // reserve Esc for canceling
        if functionKeyNames[keyCode] != nil { return true }
        return carbonModifiers != 0
    }

    static func displayName(keyCode: UInt32, carbonModifiers: UInt32) -> String {
        var name = ""
        if carbonModifiers & UInt32(controlKey) != 0 { name += "⌃" }
        if carbonModifiers & UInt32(optionKey) != 0 { name += "⌥" }
        if carbonModifiers & UInt32(shiftKey) != 0 { name += "⇧" }
        if carbonModifiers & UInt32(cmdKey) != 0 { name += "⌘" }
        return name + keyName(keyCode)
    }

    static func keyName(_ keyCode: UInt32) -> String {
        if let fn = functionKeyNames[keyCode] { return fn }
        if let named = specialKeyNames[keyCode] { return named }
        if let char = characterKeyNames[keyCode] { return char.uppercased() }
        return "key \(keyCode)"
    }

    private static let functionKeyNames: [UInt32: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
        100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13",
        107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
    ]

    private static let specialKeyNames: [UInt32: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "Esc",
        123: "←", 124: "→", 125: "↓", 126: "↑",
    ]

    private static let characterKeyNames: [UInt32: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c",
        9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[",
        34: "i", 35: "p", 37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "n", 46: "m", 47: ".", 50: "`",
    ]
}
