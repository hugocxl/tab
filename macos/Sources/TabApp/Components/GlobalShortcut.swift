import AppKit
import Carbon
import TabCore

/// A system-wide shortcut registered with Carbon's hot key API, which needs
/// no privacy permission.
@MainActor
public final class GlobalShortcut {
    private static let signature: OSType = 0x5153_4854 // "QSHT"
    private static var handlers: [UInt32: @MainActor () -> Void] = [:]
    private static var eventHandler: EventHandlerRef?
    private static var nextId: UInt32 = 1

    private var hotKey: EventHotKeyRef?
    private var id: UInt32 = 0

    /// Registers `chord`; returns why it can't be used, or `nil`.
    public init() {}

    public func register(_ chord: KeyChord, onPress: @escaping @MainActor () -> Void) -> String? {
        unregister()
        guard let keyCode = KeyCodes.virtualKeyCode(for: chord.key) else {
            return "\(chord.display) uses a key Tab can't listen for."
        }
        guard !chord.modifiers.contains(.function) else {
            return "Shortcuts with fn can't be used system-wide."
        }
        guard Self.installHandler() else { return "macOS refused the shortcut listener." }
        let id = Self.nextId
        Self.nextId += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(keyCode),
            Self.carbonModifiers(chord.modifiers),
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            return "\(chord.display) is already taken by another shortcut."
        }
        hotKey = ref
        self.id = id
        Self.handlers[id] = onPress
        return nil
    }

    public func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        Self.handlers[id] = nil
        id = 0
    }

    private static func carbonModifiers(_ modifiers: ChordModifiers) -> UInt32 {
        var result: UInt32 = 0
        if modifiers.contains(.command) { result |= UInt32(cmdKey) }
        if modifiers.contains(.control) { result |= UInt32(controlKey) }
        if modifiers.contains(.option) { result |= UInt32(optionKey) }
        if modifiers.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    private static func installHandler() -> Bool {
        if eventHandler != nil { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyId = EventHotKeyID()
            let read = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyId
            )
            guard read == noErr, hotKeyId.signature == GlobalShortcut.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let id = hotKeyId.id
            // Carbon delivers application events on the main thread.
            MainActor.assumeIsolated { GlobalShortcut.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, &eventHandler)
        return status == noErr
    }
}

/// Maps a `KeyChord` key name to the virtual key code that types it on the
/// current keyboard layout.
public enum KeyCodes {
    static let named: [String: UInt16] = [
        "enter": 36, "tab": 48, "space": 49, "backspace": 51, "escape": 53, "delete": 117,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126, "insert": 114,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
        "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64,
        "f18": 79, "f19": 80, "f20": 90,
    ]

    /// The US ANSI positions, used when the current layout can't be read.
    static let ansi: [String: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
        "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
        "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    public static func virtualKeyCode(for key: String) -> UInt16? {
        if let code = named[key] { return code }
        return layoutKeyCode(for: key) ?? ansi[key]
    }

    private static func layoutKeyCode(for key: String) -> UInt16? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer -> UInt16? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in UInt16(0)..<128 where named.values.contains(code) == false {
                var deadKeys: UInt32 = 0
                var length = 0
                var characters = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, characters.count, &length, &characters
                )
                guard status == noErr, length > 0 else { continue }
                if String(utf16CodeUnits: characters, count: length).lowercased() == key { return code }
            }
            return nil
        }
    }
}
