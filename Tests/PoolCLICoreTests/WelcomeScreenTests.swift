import ArgumentParser
@_spi(PoolCLI) @testable import pool
@testable import PoolTerminalUI
import Testing

/// What bare `pool` prints: the welcome screen on a terminal, the help when piped.
@Suite(.hermetic) struct WelcomeScreenTests {
    /// The screen at 80 columns with colour off, exactly as a terminal shows it.
    private let eightyColumns = """

          ▄▄▄▄▄▄▄▄▄▄▄                        ▐███▌
          ▝▜███▀▀▀▀▜███▖                      ▐██▌
           ▐███     ▝███▖                     ▐██▌
            ███      ███▘▄▄▄▄▄▄▄     ▄▄▄▄▄▄▄  ▐██▌
            ███     ▟█████▘  ▝▜██▖ ▄██▀   ▜██▄▐██▌
            ███▄▄▄▄█▛▀▜██▘     ███▟██▌     ▜██▙██▌
            ███▘      ███      ▐█████      ▐█████▌        __
            ███       ███▖     ▐█████▌     ▐█████▙      <(o )___
           ▐███▖      ▝██▙    ▗██▛ ▜██▖   ▗██▛▐███       ( ._> /
          ██████▛       ▀▜█▙▄██▀▘   ▀▜██▄██▀▘▐█████▖      `---'
          ~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~-~~~

          Pool CLI: search your Mac's photos from the terminal.

          GET STARTED
            $ pool permissions request          once: the macOS Photos prompt
            $ pool index                        read the library; safe to stop
            $ pool search "a dog on a beach"

          v0.2.0 · `pool --help` lists every command · `pool skill` for agents


        """

    private func stripped(_ text: String) -> String {
        text.replacing(/\u{1B}\[[0-9;]*m/, with: "")
    }

    @Test func eightyColumnsShowTheWholeScreen() {
        #expect(WelcomeScreen.text(columns: 80, colour: .none, version: "0.2.0") == eightyColumns)
    }

    @Test func colourTintsOnlyTheForegroundAndMovesNothing() {
        let codes: [WelcomeScreen.Colour: String] = [.full: "38;2;85;159;239", .palette: "38;5;75", .basic: "\u{1B}[94m"]
        for (colour, water) in codes {
            let text = WelcomeScreen.text(columns: 80, colour: colour, version: "0.2.0")
            #expect(stripped(text) == eightyColumns)
            #expect(text.contains(water))
            // No background colour and every line back to plain, so the screen reads on dark and light terminals.
            #expect(!text.contains("48;") && !text.contains("[4") && !text.contains("[10"))
            for line in text.split(separator: "\n") {
                #expect(line.matches(of: /\u{1B}\[[0-9;]*m/).last.map { $0.output == "\u{1B}[0m" } ?? true, "\(line)")
            }
        }
    }

    @Test func aNarrowTerminalGetsAShorterScreenThatNeverWraps() {
        for columns in [40, 44, 46, 50, 56, 60, 72, 79] {
            let text = WelcomeScreen.text(columns: columns, colour: .none, version: "0.2.0")
            for line in text.split(separator: "\n") {
                #expect(line.count <= columns, "\(columns) columns: \(line)")
            }
        }
        let fifty = WelcomeScreen.text(columns: 50, colour: .none, version: "0.2.0")
        #expect(fifty.contains(WelcomeScreen.wordmark[0]) && !fifty.contains("<(o )"))
        #expect(!fifty.contains("once: the macOS Photos prompt"))
        #expect(fifty.contains("  v0.2.0 · `pool --help` lists every command\n  `pool skill` for agents\n"))
        let narrow = WelcomeScreen.text(columns: 40, colour: .none, version: "0.2.0")
        #expect(!narrow.contains("▄") && narrow.contains("  Pool CLI\n  Search your Mac's photos from the\n  terminal.\n"))
        #expect(narrow.contains("$ pool search \"a dog on a beach\""))
    }

    @Test func theEnvironmentSaysHowManyColours() {
        #expect(WelcomeScreen.colour(environment: ["TERM": "xterm-256color", "COLORTERM": "truecolor"]) == .full)
        #expect(WelcomeScreen.colour(environment: ["TERM": "xterm-ghostty", "COLORTERM": "24bit"]) == .full)
        #expect(WelcomeScreen.colour(environment: ["TERM": "xterm-256color"]) == .palette)
        #expect(WelcomeScreen.colour(environment: ["TERM": "xterm"]) == .basic)
        #expect(WelcomeScreen.colour(environment: ["TERM": "xterm-256color", "COLORTERM": "truecolor", "NO_COLOR": "1"]) == .none)
        // An empty NO_COLOR asks for nothing.
        #expect(WelcomeScreen.colour(environment: ["TERM": "xterm-256color", "NO_COLOR": ""]) == .palette)
        #expect(WelcomeScreen.colour(environment: ["TERM": "dumb", "COLORTERM": "truecolor"]) == .none)
        #expect(WelcomeScreen.colour(environment: [:]) == .none)
    }

    @Test func barePoolPipedPrintsTheHelpAsHelpDoes() throws {
        let bare = try #require(try Pool.parseAsRoot([]) as? Pool)
        let piped = try #require(#expect(throws: (any Error).self) { try bare.welcome(onTerminal: false) })
        var helpCommand = try Pool.parseAsRoot(["--help"])
        let help = try #require(#expect(throws: (any Error).self) { try helpCommand.run() })
        #expect(Pool.exitCode(for: piped) == .success)
        #expect(Pool.fullMessage(for: piped) == Pool.fullMessage(for: help))
        #expect(Pool.fullMessage(for: piped).contains("SUBCOMMANDS:"))
        #expect(try bare.welcome(onTerminal: true).contains("GET STARTED"))
    }
}
