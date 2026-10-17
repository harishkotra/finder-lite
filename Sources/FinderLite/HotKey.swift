import AppKit
import Carbon.HIToolbox
import Foundation

/// A global keyboard shortcut, parsed from and printed back as text like `cmd+shift+space`.
///
/// Registration uses Carbon's `RegisterEventHotKey` rather than an `NSEvent` global monitor. A
/// global monitor for key events requires the user to grant Accessibility permission, which for a
/// small search app is a heavy ask; the Carbon path needs no permission at all and is what most
/// menu bar apps use. It is old, but it is not deprecated in any way that matters here.
public struct HotKeySpec: Equatable, Sendable {
    public let keyCode: UInt32
    public let modifiers: UInt32
    public let display: String

    public init(keyCode: UInt32, modifiers: UInt32, display: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.display = display
    }

    /// Names accepted for keys, mapped to their virtual key codes.
    private static let keys: [String: (UInt32, String)] = [
        "space": (49, "space"), "return": (36, "return"), "enter": (36, "return"),
        "tab": (48, "tab"), "escape": (53, "esc"), "esc": (53, "esc"),
        "a": (0, "a"), "s": (1, "s"), "d": (2, "d"), "f": (3, "f"), "h": (4, "h"),
        "g": (5, "g"), "z": (6, "z"), "x": (7, "x"), "c": (8, "c"), "v": (9, "v"),
        "b": (11, "b"), "q": (12, "q"), "w": (13, "w"), "e": (14, "e"), "r": (15, "r"),
        "y": (16, "y"), "t": (17, "t"), "o": (31, "o"), "u": (32, "u"), "i": (34, "i"),
        "p": (35, "p"), "l": (37, "l"), "j": (38, "j"), "k": (40, "k"), "n": (45, "n"),
        "m": (46, "m"),
        "1": (18, "1"), "2": (19, "2"), "3": (20, "3"), "4": (21, "4"), "5": (23, "5"),
        "6": (22, "6"), "7": (26, "7"), "8": (28, "8"), "9": (25, "9"), "0": (29, "0"),
        ",": (43, ","), ".": (47, "."), "/": (44, "/"), ";": (41, ";"),
        "-": (27, "-"), "=": (24, "="), "`": (50, "`"),
    ]

    /// Parses text in any order and with common spellings, e.g. "Shift+Cmd+Space", "cmd space",
    /// "⌘⇧space". Returns nil when there is no key or no modifier, since a bare letter would
    /// swallow that key system wide.
    public static func parse(_ text: String) -> HotKeySpec? {
        let cleaned = text
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: "⌥", with: "opt+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .lowercased()
        let parts = cleaned
            .split(whereSeparator: { $0 == "+" || $0 == " " || $0 == "-" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }

        var modifiers: UInt32 = 0
        var keyName: String?
        for part in parts {
            switch part {
            case "cmd", "command", "⌘":        modifiers |= UInt32(cmdKey)
            case "shift":                       modifiers |= UInt32(shiftKey)
            case "opt", "option", "alt":        modifiers |= UInt32(optionKey)
            case "ctrl", "control":             modifiers |= UInt32(controlKey)
            default:
                // Last bare key wins, so "cmd+shift+space" and "space+cmd+shift" both work.
                if keys[part] != nil { keyName = part }
            }
        }
        guard let name = keyName, let (code, shown) = keys[name], modifiers != 0 else { return nil }
        return HotKeySpec(keyCode: code, modifiers: modifiers, display: display(modifiers, shown))
    }

    private static func display(_ modifiers: UInt32, _ key: String) -> String {
        var out = ""
        if modifiers & UInt32(controlKey) != 0 { out += "ctrl+" }
        if modifiers & UInt32(optionKey) != 0 { out += "opt+" }
        if modifiers & UInt32(shiftKey) != 0 { out += "shift+" }
        if modifiers & UInt32(cmdKey) != 0 { out += "cmd+" }
        return out + key
    }

    /// Turns a captured keypress into a spec, for the recorder in AppSettings.
    public static func from(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotKeySpec? {
        var modifiers: UInt32 = 0
        if modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if modifierFlags.contains(.shift)   { modifiers |= UInt32(shiftKey) }
        if modifierFlags.contains(.option)  { modifiers |= UInt32(optionKey) }
        if modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        guard modifiers != 0,
              let match = keys.first(where: { $0.value.0 == UInt32(keyCode) }) else { return nil }
        return HotKeySpec(keyCode: UInt32(keyCode),
                          modifiers: modifiers,
                          display: display(modifiers, match.value.1))
    }

    /// The four modifier glyphs, for the button that records a new shortcut.
    public var symbols: String {
        var out = ""
        if modifiers & UInt32(controlKey) != 0 { out += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { out += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { out += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { out += "⌘" }
        let key = display.split(separator: "+").last.map(String.init) ?? display
        return out + key.uppercased()
    }
}

/// Registers one system-wide shortcut and calls back on the main thread when it fires.
public final class HotKeyManager {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    /// Carbon's C callback cannot capture, so the live action lives in one static slot. One
    /// shortcut is all this app has, which is why a single slot is enough.
    private static var current: (() -> Void)?

    private static let signature: OSType = 0x464C4954   // 'FLIT'

    public init(action: @escaping () -> Void) {
        self.action = action
    }

    /// Returns nil on success, or a description of why registration failed.
    @discardableResult
    public func register(_ spec: HotKeySpec) -> String? {
        unregister()
        // GetApplicationEventTarget is an implicitly unwrapped optional, so a null target would be
        // handed straight to InstallEventHandler, and that is a crash rather than an error. On a
        // macOS newer than the one this was built against, checking is the difference between a
        // reported failure and a process that dies without saying anything.
        guard let target = GetApplicationEventTarget() else {
            return "this process has no application event target, so a global shortcut cannot be registered here"
        }
        HotKeyManager.current = action

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let installStatus = InstallEventHandler(target,
                                               { _, _, _ in
                                                   HotKeyManager.current?()
                                                   return noErr
                                               },
                                               1, &eventType, nil, &handler)
        guard installStatus == noErr else {
            return "could not install the key handler (status \(installStatus))"
        }

        var hotKeyID = EventHotKeyID(signature: HotKeyManager.signature, id: 1)
        let status = RegisterEventHotKey(spec.keyCode, spec.modifiers, hotKeyID,
                                         target, 0, &ref)
        guard status == noErr else {
            // -9868 is eventHotKeyExistsErr, which is what the window server returns when the
            // combination is already owned. The raw status is included because a failure can also
            // come from a process with no window server connection, and guessing which would be
            // worse than saying both.
            return "could not register \(spec.display) (status \(status)). Another app may already own that combination, so try a different one."
        }
        return nil
    }

    public func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        ref = nil
        handler = nil
    }

    deinit { unregister() }
}
