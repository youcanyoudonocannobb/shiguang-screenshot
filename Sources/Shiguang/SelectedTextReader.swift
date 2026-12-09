import AppKit
import ApplicationServices
import Carbon

struct SelectedTextSelection {
    let text: String
    let bounds: CGRect?
}

enum SelectedTextReader {
    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestAccess() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    enum Result {
        case selected(SelectedTextSelection), tryCopy, unavailable
    }

    // Web text-marker attributes, spelled out because SDKs before macOS 26
    // don't declare the constants.
    private static let selectedTextMarkerRange = "AXSelectedTextMarkerRange"
    private static let stringForTextMarkerRange = "AXStringForTextMarkerRange"
    private static let boundsForTextMarkerRange = "AXBoundsForTextMarkerRange"

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func read(applicationPID: pid_t) -> Result {
        guard isTrusted, !IsSecureEventInputEnabled() else { return .unavailable }
        let app = AXUIElementCreateApplication(applicationPID)
        AXUIElementSetMessagingTimeout(app, 0.4)
        var focused = element(attribute(app, kAXFocusedUIElementAttribute))
        if focused == nil, let systemFocus = element(attribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute)) {
            var owner: pid_t = 0
            if AXUIElementGetPid(systemFocus, &owner) == .success, owner == applicationPID { focused = systemFocus }
        }
        var emptyInsertionPoint = false
        // Web selections can belong to the web area above the focused link or paragraph.
        for _ in 0..<12 {
            guard let current = focused else { break }
            if attribute(current, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole ||
                attribute(current, "AXProtectedContent") as? Bool == true { return .unavailable }
            let role = attribute(current, kAXRoleAttribute) as? String
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            let range = attribute(current, kAXSelectedTextRangeAttribute)
            let nativeText = string(attribute(current, kAXSelectedTextAttribute))
            if let text = nativeText {
                return .selected(.init(text: text, bounds: bounds(current, range, kAXBoundsForRangeParameterizedAttribute)))
            }
            if let range, CFGetTypeID(range) == AXValueGetTypeID() {
                var span = CFRange()
                if AXValueGetValue(range as! AXValue, .cfRange, &span) {
                    if span.length > 0 {
                        let text = string(parameter(current, kAXStringForRangeParameterizedAttribute, range))
                            ?? selectedSubstring(attribute(current, kAXValueAttribute) as? String, range: span)
                        if let text {
                            return .selected(.init(text: text, bounds: bounds(current, range, kAXBoundsForRangeParameterizedAttribute)))
                        }
                    }
                    if span.length == 0 && (role == kAXTextAreaRole || role == kAXTextFieldRole) {
                        emptyInsertionPoint = true
                    }
                }
            }
            if let markers = attribute(current, selectedTextMarkerRange),
               let text = string(parameter(current, stringForTextMarkerRange, markers)) {
                return .selected(.init(text: text, bounds: bounds(current, markers, boundsForTextMarkerRange)))
            }
            focused = element(attribute(current, kAXParentAttribute))
        }
        return emptyInsertionPoint ? .unavailable : .tryCopy
    }

    private static func string(_ value: CFTypeRef?) -> String? {
        normalized(value as? String ?? (value as? NSAttributedString)?.string)
    }

    static func selectedSubstring(_ text: String?, range: CFRange) -> String? {
        guard let text, range.location >= 0, range.length > 0 else { return nil }
        let value = text as NSString
        guard range.location <= value.length, range.length <= value.length - range.location else { return nil }
        return normalized(value.substring(with: NSRange(location: range.location, length: range.length)))
    }

    private static func parameter(_ element: AXUIElement, _ name: String, _ argument: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, argument, &value) == .success else { return nil }
        return value
    }

    private static func bounds(_ element: AXUIElement, _ range: CFTypeRef?, _ name: String) -> CGRect? {
        guard let range, let boundsValue = parameter(element, name, range), CFGetTypeID(boundsValue) == AXValueGetTypeID() else {
            return nil
        }
        let value = boundsValue as! AXValue
        guard AXValueGetType(value) == .cgRect else { return nil }
        var bounds = CGRect.zero
        guard AXValueGetValue(value, .cgRect, &bounds),
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { return nil }
        return bounds
    }

    static func requestCopy(in pid: pid_t) -> Bool {
        guard !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.postToPid(pid)
        }
        return true
    }

    static func normalized(_ text: String?) -> String? {
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}
