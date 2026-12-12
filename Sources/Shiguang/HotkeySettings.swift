import AppKit
import Carbon

struct HotkeySettings: Codable, Equatable {
    var key: String
    var option = true
    var shift = true
    var control = false
    var command = false

    var isValid: Bool {
        Self.keyCodes[key.uppercased()] != nil && (option || shift || control || command)
    }

    var keyCode: UInt32 {
        Self.keyCodes[key.uppercased()] ?? Self.keyCodes["S"]!
    }

    var carbonModifiers: UInt32 {
        var value = 0
        if option { value |= optionKey }
        if shift { value |= shiftKey }
        if control { value |= controlKey }
        if command { value |= cmdKey }
        return UInt32(value)
    }

    var symbol: String {
        var parts: [String] = []
        if control { parts.append("⌃") }
        if option { parts.append("⌥") }
        if shift { parts.append("⇧") }
        if command { parts.append("⌘") }
        return parts.joined() + key.uppercased()
    }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if option { flags.insert(.option) }
        if shift { flags.insert(.shift) }
        if control { flags.insert(.control) }
        if command { flags.insert(.command) }
        return flags
    }

    /// The key equivalent AppKit needs to draw this shortcut natively in a
    /// menu. Named keys use the control characters or function-key code points
    /// that NSMenuItem expects instead of their display names.
    var menuKeyEquivalent: String {
        func functionKey(_ value: Int) -> String {
            UnicodeScalar(UInt32(value)).map { String(Character($0)) } ?? ""
        }
        switch key.uppercased() {
        case "SPACE": return " "
        case "↩": return "\r"
        case "⇥": return "\t"
        case "⌫": return "\u{8}"
        case "ESC": return "\u{1b}"
        case "⌦": return functionKey(NSDeleteFunctionKey)
        case "←": return functionKey(NSLeftArrowFunctionKey)
        case "→": return functionKey(NSRightArrowFunctionKey)
        case "↓": return functionKey(NSDownArrowFunctionKey)
        case "↑": return functionKey(NSUpArrowFunctionKey)
        case "↖": return functionKey(NSHomeFunctionKey)
        case "↘": return functionKey(NSEndFunctionKey)
        case "⇞": return functionKey(NSPageUpFunctionKey)
        case "⇟": return functionKey(NSPageDownFunctionKey)
        case let name where name.count > 1 && name.hasPrefix("F"):
            guard let number = Int(name.dropFirst()), (1...35).contains(number) else { return "" }
            return functionKey(NSF1FunctionKey + number - 1)
        default:
            return key.count == 1 ? key.lowercased() : ""
        }
    }

    private static let keyNames: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
        8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
        23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
        30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "↩",
        37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
        44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space",
        50: "`", 51: "⌫", 53: "Esc", 79: "F18", 80: "F19",
        96: "F5", 97: "F6", 98: "F7", 99: "F3",
        100: "F8", 101: "F9", 103: "F11", 105: "F13", 106: "F16",
        107: "F14", 109: "F10", 111: "F12", 113: "F15", 115: "↖",
        116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2",
        121: "⇟", 122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
    ]
    private static let keyCodes: [String: UInt32] = Dictionary(
        uniqueKeysWithValues: keyNames.map { (String($0.value).uppercased(), UInt32($0.key)) }
    )
    /// Non-typing keys that are safe to capture with Shift alone while a
    /// shortcut text field is focused (unlike Shift+letter or Shift+=, which
    /// are needed to type manual notation such as "Option+Shift+S").
    private static let shiftOnlyCapturableKeyCodes: Set<UInt16> = [
        49, // Space
        53, // Esc
        79, 80, 96, 97, 98, 99, 100, 101, 103, 105, 106, 107, 109, 111, 113, 118, 120, 122 // F1-F19
    ]
    private static let inputKeyAliases: [String: String] = [
        "空格": "SPACE",
        "空格键": "SPACE",
        "spacebar": "SPACE",
        "␣": "SPACE",
        "回车": "↩",
        "enter": "↩",
        "return": "↩",
        "tab": "⇥",
        "制表符": "⇥",
        "escape": "ESC",
        "退格": "⌫",
        "backspace": "⌫",
        "delete": "⌫"
    ]

    /// Returns whether a live keyDown inside a shortcut recorder field should
    /// be captured as a hotkey rather than passed through for manual typing.
    static func shouldCaptureLiveKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let flags = modifiers.intersection([.command, .option, .control, .shift])
        if flags.contains(.option) || flags.contains(.control) || flags.contains(.command) {
            return true
        }
        return flags == .shift && shiftOnlyCapturableKeyCodes.contains(keyCode)
    }

    static func fromKeyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> HotkeySettings? {
        let flags = modifiers.intersection([.command, .option, .control, .shift])
        guard !flags.isEmpty, let key = keyNames[keyCode] else { return nil }
        return HotkeySettings(
            key: key,
            option: flags.contains(.option),
            shift: flags.contains(.shift),
            control: flags.contains(.control),
            command: flags.contains(.command)
        )
    }

    static func parseInput(_ input: String) -> HotkeySettings? {
        let normalized = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return nil }

        let tokens = Set(normalized
            .split(whereSeparator: { "+＋-—– \u{3000}".contains($0) })
            .map(String.init))
        let control = normalized.contains("⌃") || normalized.contains("control") ||
            tokens.contains("ctrl")
        let option = normalized.contains("⌥") || normalized.contains("option") ||
            normalized.contains("alt") || tokens.contains("opt")
        let shift = normalized.contains("⇧") || normalized.contains("shift")
        let command = normalized.contains("⌘") || normalized.contains("command") ||
            tokens.contains("cmd")
        guard control || option || shift || command else { return nil }

        var remaining = normalized
        for removable in ["control", "ctrl", "option", "opt", "alt", "shift",
                          "command", "cmd", "⌃", "⌥", "⇧", "⌘", "+", "＋", "-", "—", "–", " ", "\u{3000}"] {
            remaining = remaining.replacingOccurrences(of: removable, with: "")
        }
        let key = inputKeyAliases[remaining] ?? remaining.uppercased()
        guard let code = keyCodes[key], let canonicalKey = keyNames[UInt16(code)] else { return nil }
        return HotkeySettings(key: canonicalKey, option: option, shift: shift, control: control, command: command)
    }
}
