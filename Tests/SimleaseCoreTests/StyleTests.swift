import XCTest
@testable import SimleaseCore

final class StyleTests: XCTestCase {
    func on(_ flag: ColorMode? = nil, _ env: [String: String] = [:], tty: Bool) -> Bool {
        Style.resolve(flag: flag, environment: env, isTTY: tty).enabled
    }

    func on(_ env: [String: String], tty: Bool) -> Bool { on(nil, env, tty: tty) }

    func testAutoColorsOnlyTerminals() {
        XCTAssertTrue(on(tty: true))
        XCTAssertFalse(on(tty: false), "pipes and files get no escape codes")
    }

    func testNoColorAndDumbTerminal() {
        XCTAssertFalse(on(["NO_COLOR": "1"], tty: true))
        XCTAssertTrue(on(["NO_COLOR": ""], tty: true), "empty NO_COLOR is ignored per no-color.org")
        XCTAssertFalse(on(["TERM": "dumb"], tty: true))
    }

    func testFlagBeatsEnvironment() {
        XCTAssertTrue(on(.always, ["NO_COLOR": "1"], tty: false))
        XCTAssertFalse(on(.never, tty: true))
        XCTAssertFalse(on(["SIMLEASE_COLOR": "never"], tty: true))
        XCTAssertTrue(on(["SIMLEASE_COLOR": "always"], tty: false))
        XCTAssertFalse(on(.never, ["SIMLEASE_COLOR": "always"], tty: true))
        XCTAssertTrue(on(["SIMLEASE_COLOR": "bogus"], tty: true), "unknown value falls back to auto")
    }

    func testDisabledStyleIsIdentity() {
        let s = Style.plain
        for f in [s.bold, s.dim, s.red, s.green, s.yellow, s.cyan, s.magenta, s.boldYellow] {
            XCTAssertEqual(f("abc"), "abc")
        }
        let help = "simlease x\n\nUSAGE: simlease x\n  --flag  thing"
        XCTAssertEqual(s.help(help), help)
        XCTAssertFalse(renderTable([[Cell("a", s.bold), Cell("b", s.dim)]]).contains("\u{1B}"))
    }

    func testEnabledStyleWrapsAndTablesStayAligned() {
        let s = Style(enabled: true)
        XCTAssertEqual(s.red("x"), "\u{1B}[31mx\u{1B}[0m")
        XCTAssertEqual(s.bold(""), "", "nothing to style")
        let table = renderTable([
            [Cell("NAME", s.bold), Cell("STATE", s.bold)],
            [Cell("longer name", s.dim), Cell("Booted", s.green)],
        ])
        let stripped = table.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
        XCTAssertEqual(stripped, "NAME         STATE\nlonger name  Booted")
        XCTAssertTrue(table.hasPrefix("\u{1B}[1mNAME\u{1B}[0m         "), "padding stays outside the escape codes")
    }

    func testHelpHighlighting() {
        let s = Style(enabled: true)
        let out = s.help("simlease 1.0 — title\n\nUSAGE: simlease run\n  --wait  Max time\nplain line")
        let lines = out.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], s.bold("simlease 1.0 — title"))
        XCTAssertEqual(lines[2], s.bold("USAGE:") + " simlease run")
        XCTAssertEqual(lines[3], "  " + s.cyan("--wait") + "  Max time")
        XCTAssertEqual(lines[4], "plain line")
    }
}
