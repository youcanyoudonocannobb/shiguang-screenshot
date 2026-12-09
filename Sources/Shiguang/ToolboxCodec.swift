import Foundation

// MARK: - JSON

enum JSONToolError: LocalizedError {
    case invalid(String?)

    var errorDescription: String? {
        switch self {
        case .invalid(let detail): return [L("不是有效的 JSON"), detail].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

enum JSONTool {
    static func format(_ text: String) throws -> String {
        try render(parse(text), pretty: true, ascending: nil)
    }

    static func minify(_ text: String) throws -> String {
        try render(parse(text), pretty: false, ascending: nil)
    }

    static func reorder(_ text: String, ascending: Bool) throws -> String {
        try render(parse(text), pretty: true, ascending: ascending)
    }

    static func parse(_ text: String) throws -> Any {
        let data = Data(text.utf8)
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw JSONToolError.invalid((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String)
        }
    }

    static func render(_ value: Any, pretty: Bool, ascending: Bool?) -> String {
        var output = ""
        write(value, into: &output, level: 0, pretty: pretty, ascending: ascending)
        return output
    }

    private static func write(_ value: Any, into output: inout String,
                              level: Int, pretty: Bool, ascending: Bool?) {
        let indent = pretty ? String(repeating: "  ", count: level) : ""
        let newline = pretty ? "\n" : ""
        let nextIndent = pretty ? String(repeating: "  ", count: level + 1) : ""

        if let dictionary = value as? [String: Any] {
            if dictionary.isEmpty {
                output += "{}"
                return
            }
            var keys = Array(dictionary.keys)
            if let ascending {
                keys.sort { ascending ? $0 < $1 : $0 > $1 }
            } else {
                keys.sort()
            }
            output += "{" + newline
            for (index, key) in keys.enumerated() {
                output += nextIndent + quote(key) + (pretty ? ": " : ":")
                write(dictionary[key] as Any, into: &output, level: level + 1, pretty: pretty, ascending: ascending)
                if index < keys.count - 1 { output += "," }
                output += newline
            }
            output += indent + "}"
        } else if let array = value as? [Any] {
            if array.isEmpty {
                output += "[]"
                return
            }
            output += "[" + newline
            for (index, item) in array.enumerated() {
                output += nextIndent
                write(item, into: &output, level: level + 1, pretty: pretty, ascending: ascending)
                if index < array.count - 1 { output += "," }
                output += newline
            }
            output += indent + "]"
        } else if let string = value as? String {
            output += quote(string)
        } else if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                output += number.boolValue ? "true" : "false"
            } else {
                output += number.stringValue
            }
        } else if value is NSNull {
            output += "null"
        } else {
            output += quote(String(describing: value))
        }
    }

    private static func quote(_ value: String) -> String {
        var result = "\""
        for character in value.unicodeScalars {
            switch character {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if character.value < 0x20 {
                    result += String(format: "\\u%04x", character.value)
                } else {
                    result.unicodeScalars.append(character)
                }
            }
        }
        return result + "\""
    }

    static func escape(_ text: String) -> String {
        quote(text)
    }

    static func unescape(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""),
           let data = trimmed.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String {
            return value
        }
        return trimmed
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\r", with: "\r")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Removes // and /* */ comments while leaving string literals untouched.
    static func stripComments(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        var inString = false
        var escaped = false
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if inString {
                result.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                index = next
                continue
            }
            if character == "\"" {
                inString = true
                result.append(character)
                index = next
                continue
            }
            if character == "/", next < text.endIndex, text[next] == "/" {
                var cursor = next
                while cursor < text.endIndex, text[cursor] != "\n" {
                    cursor = text.index(after: cursor)
                }
                index = cursor
                continue
            }
            if character == "/", next < text.endIndex, text[next] == "*" {
                var cursor = text.index(after: next)
                while cursor < text.endIndex {
                    let after = text.index(after: cursor)
                    if text[cursor] == "*", after < text.endIndex, text[after] == "/" {
                        cursor = text.index(after: after)
                        break
                    }
                    cursor = after
                }
                index = cursor
                continue
            }
            result.append(character)
            index = next
        }
        return result
    }
}

// MARK: - Encoding

enum EncodingMode: String, CaseIterable, Identifiable {
    case base64
    case url
    case unicode
    case hex

    var id: String { rawValue }

    var title: String {
        switch self {
        case .base64: return "Base64"
        case .url: return "URL"
        case .unicode: return "Unicode"
        case .hex: return "Hex"
        }
    }
}

enum EncodingToolError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return L(message)
        }
    }
}

struct LauncherCodecRequest: Equatable {
    let mode: EncodingMode
    let input: String

    init?(_ query: String) {
        let text = query.drop(while: { $0.isWhitespace })
        let word = text.prefix(while: { !$0.isWhitespace })
        switch word.lowercased() {
        case "base64", "b64": mode = .base64
        case "url": mode = .url
        default: return nil
        }
        // Only the first space separates the command. Later spaces belong to the input.
        input = String(text[word.endIndex...].dropFirst())
    }

    func preview() -> (encoded: String, decoded: Result<String, Error>) {
        // The two supported encoders accept any Swift string.
        let encoded = (try? EncodingTool.convert(input, mode: mode, decoding: false)) ?? ""
        return (encoded, Result { try EncodingTool.convert(input, mode: mode, decoding: true) })
    }
}

enum EncodingTool {
    static func convert(_ input: String, mode: EncodingMode, decoding: Bool) throws -> String {
        switch (mode, decoding) {
        case (.base64, false):
            return Data(input.utf8).base64EncodedString()
        case (.base64, true):
            return try decodeBase64(input)
        case (.url, false):
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            return input.addingPercentEncoding(withAllowedCharacters: allowed) ?? input
        case (.url, true):
            guard let text = input.removingPercentEncoding else {
                throw EncodingToolError.invalid("不是有效的 URL 编码")
            }
            return text
        case (.unicode, false):
            return input.unicodeScalars.map { scalar in
                scalar.value > 0xFFFF
                    ? String(format: "\\u%04x\\u%04x",
                             (scalar.value - 0x10000) / 0x400 + 0xD800,
                             (scalar.value - 0x10000) % 0x400 + 0xDC00)
                    : String(format: "\\u%04x", scalar.value)
            }.joined()
        case (.unicode, true):
            return try decodeUnicode(input)
        case (.hex, false):
            return Data(input.utf8).map { String(format: "%02x", $0) }.joined()
        case (.hex, true):
            return try decodeHex(input)
        }
    }

    private static func decodeBase64(_ input: String) throws -> String {
        if input.isEmpty { return "" }
        let compact = input.filter { !$0.isWhitespace }
        guard !compact.isEmpty else {
            throw EncodingToolError.invalid("不是有效的 Base64")
        }
        // Accept both standard and URL-safe Base64, plus unpadded payloads like JWT segments.
        var normalized = compact
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        var sawPadding = false
        var paddingCount = 0
        for scalar in normalized.unicodeScalars {
            let value = scalar.value
            let isBase64Digit = (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
                || (value >= 0x30 && value <= 0x39)
                || value == 0x2B
                || value == 0x2F
            if isBase64Digit {
                if sawPadding {
                    throw EncodingToolError.invalid("不是有效的 Base64")
                }
            } else if value == 0x3D {
                sawPadding = true
                paddingCount += 1
                if paddingCount > 2 {
                    throw EncodingToolError.invalid("不是有效的 Base64")
                }
            } else {
                throw EncodingToolError.invalid("不是有效的 Base64")
            }
        }

        if !sawPadding {
            switch normalized.count % 4 {
            case 0: break
            case 2: normalized += "=="
            case 3: normalized += "="
            default: throw EncodingToolError.invalid("不是有效的 Base64")
            }
        } else if normalized.count % 4 != 0 {
            throw EncodingToolError.invalid("不是有效的 Base64")
        }

        guard let data = Data(base64Encoded: normalized) else {
            throw EncodingToolError.invalid("不是有效的 Base64")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw EncodingToolError.invalid("解码结果不是有效的 UTF-8")
        }
        return text
    }

    private static func decodeHex(_ input: String) throws -> String {
        if input.isEmpty { return "" }
        let tokens = input.split(whereSeparator: { $0.isWhitespace })
        guard !tokens.isEmpty else {
            throw EncodingToolError.invalid("包含非十六进制字符")
        }
        var digits = ""
        for token in tokens {
            if token.hasPrefix("0x") || token.hasPrefix("0X") {
                let stripped = token.dropFirst(2)
                if stripped.isEmpty {
                    throw EncodingToolError.invalid("包含非十六进制字符")
                }
                digits += stripped
            } else {
                digits += token
            }
        }
        guard digits.count % 2 == 0 else {
            throw EncodingToolError.invalid("十六进制长度必须是偶数")
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else {
                throw EncodingToolError.invalid("包含非十六进制字符")
            }
            bytes.append(byte)
            index = next
        }
        guard let text = String(bytes: bytes, encoding: .utf8) else {
            throw EncodingToolError.invalid("解码结果不是有效的 UTF-8")
        }
        return text
    }

    private static func decodeUnicode(_ input: String) throws -> String {
        var result = ""
        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            let next = input.index(after: index)
            guard character == "\\", next < input.endIndex, input[next] == "u" else {
                result.append(character)
                index = next
                continue
            }
            let afterU = input.index(after: next)
            if afterU < input.endIndex, input[afterU] == "{" {
                let hexStart = input.index(after: afterU)
                guard let closeBrace = input[hexStart...].firstIndex(of: "}"),
                      closeBrace > hexStart,
                      let value = UInt32(input[hexStart..<closeBrace], radix: 16),
                      let scalar = Unicode.Scalar(value) else {
                    throw EncodingToolError.invalid("Unicode 转义格式不正确")
                }
                result.unicodeScalars.append(scalar)
                index = input.index(after: closeBrace)
                continue
            }
            guard let end = input.index(afterU, offsetBy: 4, limitedBy: input.endIndex),
                  let value = UInt32(input[afterU..<end], radix: 16) else {
                throw EncodingToolError.invalid("Unicode 转义格式不正确")
            }
            if value >= 0xD800 && value <= 0xDBFF {
                guard end < input.endIndex, input[end] == "\\" else {
                    throw EncodingToolError.invalid("Unicode 转义格式不正确")
                }
                let lowU = input.index(after: end)
                guard lowU < input.endIndex, input[lowU] == "u" else {
                    throw EncodingToolError.invalid("Unicode 转义格式不正确")
                }
                let lowStart = input.index(after: lowU)
                guard let lowEnd = input.index(lowStart, offsetBy: 4, limitedBy: input.endIndex),
                      let low = UInt32(input[lowStart..<lowEnd], radix: 16),
                      low >= 0xDC00 && low <= 0xDFFF else {
                    throw EncodingToolError.invalid("Unicode 转义格式不正确")
                }
                let scalarValue = 0x10000 + (value - 0xD800) * 0x400 + (low - 0xDC00)
                guard let scalar = Unicode.Scalar(scalarValue) else {
                    throw EncodingToolError.invalid("Unicode 转义格式不正确")
                }
                result.unicodeScalars.append(scalar)
                index = lowEnd
                continue
            }
            guard let scalar = Unicode.Scalar(value) else {
                throw EncodingToolError.invalid("Unicode 转义格式不正确")
            }
            result.unicodeScalars.append(scalar)
            index = end
        }
        return result
    }
}
