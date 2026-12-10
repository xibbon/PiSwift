import Foundation
import PiSwiftAI

/// The tag replaces each invalid Unicode code point with one underscore.
func identifier(_ name: String) -> String {
    var result = ""
    for scalar in name.unicodeScalars {
        switch scalar.value {
        case 36, 65...90, 95, 97...122:
            result.unicodeScalars.append(scalar)
        case 48...57 where !result.isEmpty:
            result.unicodeScalars.append(scalar)
        default:
            result.append("_")
        }
    }
    return result.isEmpty ? "_" : result
}

private func isJSWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x9...0xD, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
        return true
    default:
        return false
    }
}

package func jsTrim(_ text: String) -> String {
    let scalars = text.unicodeScalars
    guard let first = scalars.firstIndex(where: { !isJSWhitespace($0) }),
          let last = scalars.lastIndex(where: { !isJSWhitespace($0) }) else { return "" }
    return String(scalars[first...last])
}

func collapseWhitespace(_ text: String) -> String {
    text.unicodeScalars.split(whereSeparator: isJSWhitespace).map(String.init).joined(separator: " ")
}

/// JSON.stringify quotes scalar values directly, including slashes and U+2028.
func jsQuote(_ text: String) -> String {
    var result = "\""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 34: result += "\\\""
        case 92: result += "\\\\"
        case 8: result += "\\b"
        case 12: result += "\\f"
        case 10: result += "\\n"
        case 13: result += "\\r"
        case 9: result += "\\t"
        case 0..<32: result += String(format: "\\u%04x", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}

/// Put the shortest digits of a binary64 number in ECMAScript decimal or exponent form.
func jsNumberText(_ lexical: String) -> String {
    guard let number = Double(lexical), !number.isNaN else { return "NaN" }
    guard number.isFinite else { return number < 0 ? "-Infinity" : "Infinity" }
    guard number != 0 else { return "0" }

    let parts = String(abs(number)).split(separator: "e")
    let decimal = parts[0].split(separator: ".")
    let exponent = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
    var point = decimal[0].count + exponent
    var digits = decimal.joined()[...]
    while digits.first == "0" {
        digits = digits.dropFirst()
        point -= 1
    }
    while digits.last == "0" { digits = digits.dropLast() }

    let sign = number < 0 ? "-" : ""
    if point > 21 || point <= -6 {
        let tail = digits.dropFirst()
        let fraction = tail.isEmpty ? "" : "." + tail
        let power = point - 1
        return sign + digits.prefix(1) + fraction + "e" + (power >= 0 ? "+" : "") + String(power)
    }
    if point <= 0 {
        return sign + "0." + String(repeating: "0", count: -point) + digits
    }
    if point >= digits.count {
        return sign + digits + String(repeating: "0", count: point - digits.count)
    }
    return sign + digits.prefix(point) + "." + digits.dropFirst(point)
}

func jsStringify(_ value: OrderedJSON) -> String {
    // JSON.stringify enumerates array-index keys first, including in a const or default object.
    if case .object = value, let ordered = toolArgumentsSource(value) {
        return literal(ordered)
    }
    if case .array(let items) = value {
        return "[" + items.map(jsStringify).joined(separator: ",") + "]"
    }
    return literal(value)
}

private func literal(_ value: OrderedJSON) -> String {
    switch value {
    case .null: return "null"
    case .bool(let flag): return flag ? "true" : "false"
    case .string(let text): return jsQuote(text)
    case .number(let lexical):
        return Double(lexical)?.isFinite == true ? jsNumberText(lexical) : "null"
    case .array(let items):
        return "[" + items.map(literal).joined(separator: ",") + "]"
    case .object(let pairs):
        return "{" + pairs.map { jsQuote($0.0) + ":" + literal($0.1) }.joined(separator: ",") + "}"
    }
}
