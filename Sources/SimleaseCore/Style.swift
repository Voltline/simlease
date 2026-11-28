import Foundation

/// `--color` / `$SIMLEASE_COLOR`.
public enum ColorMode: String, Sendable, CaseIterable {
    case auto, always, never
}

/// ANSI styling for human-readable output. Disabled styles return text unchanged.
///
/// Machine-readable output (acquire's UDID, `--json`) must never go through a Style.
public struct Style: Sendable {
    public let enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    public static let plain = Style(enabled: false)

    /// Decides whether to color one stream.
    /// Precedence: `--color` flag, then `$SIMLEASE_COLOR`, then `NO_COLOR` (any non-empty value disables),
    /// then `TERM=dumb` (disables), then whether the stream is a terminal.
    public static func resolve(flag: ColorMode?, environment env: [String: String], isTTY: Bool) -> Style {
        let mode = flag ?? env["SIMLEASE_COLOR"].flatMap { ColorMode(rawValue: $0.lowercased()) } ?? .auto
        switch mode {
        case .always: return Style(enabled: true)
        case .never: return Style(enabled: false)
        case .auto:
            if let v = env["NO_COLOR"], !v.isEmpty { return Style(enabled: false) }
            if env["TERM"] == "dumb" { return Style(enabled: false) }
            return Style(enabled: isTTY)
        }
    }

    func wrap(_ s: String, _ code: String) -> String {
        enabled && !s.isEmpty ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s
    }

    public func bold(_ s: String) -> String { wrap(s, "1") }
    public func dim(_ s: String) -> String { wrap(s, "2") }
    public func red(_ s: String) -> String { wrap(s, "31") }
    public func green(_ s: String) -> String { wrap(s, "32") }
    public func yellow(_ s: String) -> String { wrap(s, "33") }
    public func magenta(_ s: String) -> String { wrap(s, "35") }
    public func cyan(_ s: String) -> String { wrap(s, "36") }
    public func boldRed(_ s: String) -> String { wrap(s, "1;31") }
    public func boldYellow(_ s: String) -> String { wrap(s, "1;33") }

    /// Help text: the first line and ALL-CAPS section headings ("USAGE:", "OPTIONS:") bold,
    /// option names at the start of a line cyan.
    public func help(_ text: String) -> String {
        guard enabled else { return text }
        var out: [String] = []
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if i == 0 {
                out.append(bold(line))
            } else if let colon = trimmed.firstIndex(of: ":"), colon != trimmed.startIndex,
                      trimmed[..<colon].allSatisfy({ $0.isUppercase || $0 == " " }) {
                let indent = line.prefix { $0 == " " }
                out.append(indent + bold(String(trimmed[...colon])) + trimmed[trimmed.index(after: colon)...])
            } else if trimmed.hasPrefix("--") {
                let indent = line.prefix { $0 == " " }
                let name = trimmed.prefix { $0 != " " }
                out.append(indent + cyan(String(name)) + trimmed.dropFirst(name.count))
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }
}

/// A table cell: plain text (for width) plus how to style it.
public struct Cell {
    public var text: String
    public var style: (String) -> String

    public init(_ text: String, _ style: @escaping (String) -> String = { $0 }) {
        self.text = text
        self.style = style
    }
}

/// Aligns columns by the plain text, then applies each cell's style (escape codes don't break alignment).
public func renderTable(_ rows: [[Cell]]) -> String {
    guard let first = rows.first else { return "" }
    var widths = Array(repeating: 0, count: first.count)
    for r in rows { for (i, c) in r.enumerated() where i < widths.count { widths[i] = max(widths[i], c.text.count) } }
    return rows.map { r in
        r.enumerated().map { i, c in
            let padded = i == r.count - 1 ? c.text : c.text.padding(toLength: widths[i], withPad: " ", startingAt: 0)
            // Style only the text, not the padding.
            return c.style(c.text) + padded.dropFirst(c.text.count)
        }.joined(separator: "  ")
    }.joined(separator: "\n")
}
