import Foundation

// Terminal text helpers for the TUI: key decoding and display-width aware fitting.

public enum Key: Equatable, Sendable {
    case char(Character)
    case up, down, left, right, pageUp, pageDown, home, end
    case enter, escape, tab, backTab, backspace, ctrlC, ctrlL
}

enum KeyParser {
    /// Decodes `bytes`. Returns the keys and an incomplete tail to retry once more bytes arrive.
    /// With `final`, a lone ESC is the Escape key and an incomplete sequence is dropped.
    static func parse(_ bytes: [UInt8], final: Bool) -> ([Key], [UInt8]) {
        var keys: [Key] = []
        var i = 0
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            switch b {
            case 0x1B:
                guard i + 1 < n else {
                    if final { keys.append(.escape); i += 1; continue }
                    return (keys, Array(bytes[i...]))
                }
                let next = bytes[i + 1]
                guard next == UInt8(ascii: "[") || next == UInt8(ascii: "O") else {
                    keys.append(.escape)  // Esc, or Alt+key: drop the Alt
                    i += 1
                    continue
                }
                var j = i + 2
                while j < n, !(0x40...0x7E).contains(bytes[j]) { j += 1 }
                guard j < n else {
                    if final { keys.append(.escape); i = n; continue }
                    return (keys, Array(bytes[i...]))
                }
                let params = String(decoding: bytes[(i + 2)..<j], as: UTF8.self)
                switch bytes[j] {
                case UInt8(ascii: "A"): keys.append(.up)
                case UInt8(ascii: "B"): keys.append(.down)
                case UInt8(ascii: "C"): keys.append(.right)
                case UInt8(ascii: "D"): keys.append(.left)
                case UInt8(ascii: "H"): keys.append(.home)
                case UInt8(ascii: "F"): keys.append(.end)
                case UInt8(ascii: "Z"): keys.append(.backTab)
                case UInt8(ascii: "~"):
                    switch params {
                    case "5": keys.append(.pageUp)
                    case "6": keys.append(.pageDown)
                    case "1", "7": keys.append(.home)
                    case "4", "8": keys.append(.end)
                    default: break
                    }
                default: break
                }
                i = j + 1
            case 0x0D, 0x0A: keys.append(.enter); i += 1
            case 0x09: keys.append(.tab); i += 1
            case 0x7F, 0x08: keys.append(.backspace); i += 1
            case 0x03: keys.append(.ctrlC); i += 1
            case 0x0C: keys.append(.ctrlL); i += 1
            case 0x00..<0x20: i += 1
            default:
                let len: Int
                switch b {
                case 0xC0...0xDF: len = 2
                case 0xE0...0xEF: len = 3
                case 0xF0...0xF7: len = 4
                case 0x80...0xBF, 0xF8...0xFF: i += 1; continue  // stray continuation / invalid
                default: len = 1
                }
                guard i + len <= n else {
                    if final { i = n; continue }
                    return (keys, Array(bytes[i...]))
                }
                if let s = String(bytes: bytes[i..<(i + len)], encoding: .utf8), let c = s.first {
                    keys.append(.char(c))
                }
                i += len
            }
        }
        return (keys, [])
    }
}

/// Columns a scalar takes in a terminal (0, 1 or 2). East Asian wide and emoji ranges are 2.
func scalarWidth(_ s: Unicode.Scalar) -> Int {
    let v = s.value
    if v < 0x20 || (0x7F..<0xA0).contains(v) { return 0 }
    if (0x0300...0x036F).contains(v) || (0x200B...0x200F).contains(v) || (0x20D0...0x20FF).contains(v)
        || (0xFE00...0xFE0F).contains(v) || v == 0x200D { return 0 }
    if (0x1100...0x115F).contains(v) || ((0x2E80...0xA4CF).contains(v) && v != 0x303F)
        || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFE30...0xFE4F).contains(v)
        || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v)
        || (0x1F300...0x1F64F).contains(v) || (0x1F900...0x1F9FF).contains(v) || (0x20000...0x3FFFD).contains(v) {
        return 2
    }
    return 1
}

func displayWidth(_ s: String) -> Int {
    s.unicodeScalars.reduce(0) { $0 + scalarWidth($1) }
}

/// Cuts `s` to at most `width` columns, ending with "…" when cut.
func truncate(_ s: String, _ width: Int) -> String {
    guard width > 0 else { return "" }
    if displayWidth(s) <= width { return s }
    var out = String.UnicodeScalarView()
    var used = 0
    for sc in s.unicodeScalars {
        let w = scalarWidth(sc)
        if used + w > width - 1 { break }
        out.append(sc)
        used += w
    }
    return String(out) + "…"
}

/// `s` cut or padded with spaces to exactly `width` columns.
func fit(_ s: String, _ width: Int) -> String {
    let t = truncate(s, width)
    return t + String(repeating: " ", count: max(0, width - displayWidth(t)))
}
