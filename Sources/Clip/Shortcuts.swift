import AppKit
import Carbon.HIToolbox

struct Shortcut: Codable, Equatable {
    var key: UInt32
    var modifiers: UInt32
    var label: String

    static let history = Shortcut(key: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey), label: "⇧⌘V")
    static let radial = Shortcut(key: UInt32(kVK_ANSI_V), modifiers: UInt32(optionKey | shiftKey), label: "⇧⌥V")

    static let radialAlternate = Shortcut(key: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | optionKey | shiftKey), label: "⌃⌥⇧V")

    init(key: UInt32, modifiers: UInt32, label: String) {
        self.key = key
        self.modifiers = modifiers
        self.label = label
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        let modifiers = (flags.contains(.command) ? cmdKey : 0)
            | (flags.contains(.shift) ? shiftKey : 0)
            | (flags.contains(.option) ? optionKey : 0)
            | (flags.contains(.control) ? controlKey : 0)
        guard modifiers & (cmdKey | optionKey | controlKey) != 0,
              let characters = event.charactersIgnoringModifiers, characters.count == 1,
              let character = characters.first, character.isLetter || character.isNumber else { return nil }
        let prefix = (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "")
        self.init(key: UInt32(event.keyCode), modifiers: UInt32(modifiers), label: prefix + characters.uppercased())
    }

    static func load(_ key: String, fallback: Self) -> Self {
        guard let data = Preferences.defaults.data(forKey: key),
              let shortcut = try? JSONDecoder().decode(Self.self, from: data) else { return fallback }
        return shortcut
    }
}

@MainActor
final class HotKeys {
    private var handler: EventHandlerRef?
    private var handlerStatus: OSStatus = OSStatus(eventInternalErr)
    private var keys: [UInt32: (shortcut: Shortcut, reference: EventHotKeyRef)] = [:]
    private let action: (UInt32) -> Void

    init(action: @escaping (UInt32) -> Void) {
        self.action = action
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard status == noErr, key.signature == 0x434C4950 else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<HotKeys>.fromOpaque(context).takeUnretainedValue()
            let id = key.id
            MainActor.assumeIsolated { owner.action(id) }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func register(_ shortcut: Shortcut, id: UInt32) -> OSStatus {
        guard handlerStatus == noErr else { return handlerStatus }
        if let current = keys[id], current.shortcut.key == shortcut.key,
           current.shortcut.modifiers == shortcut.modifiers { return noErr }
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.key, shortcut.modifiers,
                                         EventHotKeyID(signature: 0x434C4950, id: id),
                                         GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference)
        guard status == noErr else { return status }
        guard let reference else { return OSStatus(eventInternalErr) }
        if let old = keys.updateValue((shortcut, reference), forKey: id) {
            UnregisterEventHotKey(old.reference)
        }
        return noErr
    }

    deinit {
        for key in keys.values { UnregisterEventHotKey(key.reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}
