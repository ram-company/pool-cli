import Foundation

/// What bare `pool` prints on a terminal: Pool's wordmark on a line of water with a duck beside it,
/// one line on what pool does, the first three commands and where the rest are. Only the art's own
/// characters and a few words are coloured, never the background, so it reads on dark and light
/// terminals alike. Piped, bare `pool` prints its help instead; this is only the text to write.
public enum WelcomeScreen: Sendable {
    /// How many colours the terminal takes: none (no escape codes at all), the basic 16, the
    /// 256-colour palette, or full 24-bit colour.
    public enum Colour: Sendable, Hashable {
        case none, basic, palette, full
    }

    public static func colour(environment: [String: String]) -> Colour {
        let term = environment["TERM"] ?? ""
        if let noColour = environment["NO_COLOR"], !noColour.isEmpty { return .none }
        if term.isEmpty || term == "dumb" { return .none }
        if let colour = environment["COLORTERM"], colour == "truecolor" || colour == "24bit" { return .full }
        return term.contains("256") ? .palette : .basic
    }

    /// The screen for a terminal `columns` wide. Narrower than the art, it drops the duck, then the
    /// whole art, rather than let lines wrap; the commands lose their notes, and the last line
    /// breaks at its dots.
    public static func text(columns: Int, colour: Colour, version: String?) -> String {
        var lines: [[Span]] = [[]]
        lines += art(columns: columns)
        lines.append([])
        let tagline = ": search your Mac's photos from the terminal."
        if margin.count + name.count + tagline.count <= columns {
            lines.append([Span(margin), Span(name, .accent), Span(tagline)])
        } else {
            lines.append([Span(margin), Span(name, .accent)])
            let words = "Search your Mac's photos from the terminal.".split(separator: " ").map(String.init)
            for row in packed(words, separator: " ", width: columns - margin.count) { lines.append([Span(margin + row)]) }
        }
        lines.append([])
        lines.append([Span(margin), Span("GET STARTED", .bold)])
        let notesFit = steps.allSatisfy { stepIndent.count + 2 + noteColumn + $0.note.count <= columns }
        for step in steps {
            var line = [Span(stepIndent), Span("$", .weak), Span(" " + step.command)]
            if notesFit, !step.note.isEmpty {
                line += [Span(String(repeating: " ", count: noteColumn - step.command.count)), Span(step.note, .weak)]
            }
            lines.append(line)
        }
        lines.append([])
        let pointers = (version.map { ["v\($0)"] } ?? []) + ["`pool --help` lists every command", "`pool skill` for agents"]
        for row in packed(pointers, separator: " · ", width: columns - margin.count) { lines.append([Span(margin), Span(row, .weak)]) }
        lines.append([])
        return lines.map { render($0, colour) + "\n" }.joined()
    }

    // MARK: - Content

    private static let margin = "  ", stepIndent = "    ", name = "Pool CLI"
    /// The column, counted from after `$ `, where a command's note starts.
    private static let noteColumn = 34
    private static let steps: [(command: String, note: String)] = [
        ("pool permissions request", "once: the macOS Photos prompt"),
        ("pool index", "read the library; safe to stop"),
        ("pool search \"a dog on a beach\"", ""),
    ]

    /// Pool's wordmark in quadrant blocks, 2 by 2 pixels a cell: `web/landing/public/press/wordmark-b.png`
    /// in the Pool repository, cropped to its ink, resized (Lanczos) to 84 by 20 pixels, a pixel set
    /// where its alpha is over 110 of 255. Each cell's character is the one whose quarters match its
    /// four pixels. Regenerate it the same way rather than editing cells by hand.
    static let wordmark = [
        "▄▄▄▄▄▄▄▄▄▄▄                        ▐███▌",
        "▝▜███▀▀▀▀▜███▖                      ▐██▌",
        " ▐███     ▝███▖                     ▐██▌",
        "  ███      ███▘▄▄▄▄▄▄▄     ▄▄▄▄▄▄▄  ▐██▌",
        "  ███     ▟█████▘  ▝▜██▖ ▄██▀   ▜██▄▐██▌",
        "  ███▄▄▄▄█▛▀▜██▘     ███▟██▌     ▜██▙██▌",
        "  ███▘      ███      ▐█████      ▐█████▌",
        "  ███       ███▖     ▐█████▌     ▐█████▙",
        " ▐███▖      ▝██▙    ▗██▛ ▜██▖   ▗██▛▐███",
        "██████▛       ▀▜█▙▄██▀▘   ▀▜██▄██▀▘▐█████▖",
    ]
    static let wordmarkWidth = wordmark.map(\.count).max() ?? 0
    /// Sits on the water beside the last four rows of the wordmark, two cells after it.
    static let duck = [
        "    __",
        "  <(o )___",
        "   ( ._> /",
        "    `---'",
    ]
    /// The duck and one cell of water past its tail.
    static let duckWidth = (duck.map(\.count).max() ?? 0) + 1

    private static func art(columns: Int) -> [[Span]] {
        let withDuck = margin.count + wordmarkWidth + 2 + duckWidth <= columns
        guard withDuck || margin.count + wordmarkWidth <= columns else { return [] }
        let duckFrom = wordmark.count - duck.count
        var lines = wordmark.enumerated().map { row, mark -> [Span] in
            var line = [Span(margin), Span(mark, .bold)]
            guard withDuck, row >= duckFrom else { return line }
            line.append(Span(String(repeating: " ", count: wordmarkWidth - mark.count + 2)))
            for character in duck[row - duckFrom] {
                line.append(Span(String(character), character == "<" ? .beak : character == "o" ? .eye : character == " " ? nil : .duck))
            }
            return line
        }
        let waterWidth = wordmarkWidth + (withDuck ? 2 + duckWidth : 0)
        let water: [Span] = (0..<waterWidth).map { x in
            [Span("~", .water), Span("~", .shallow), Span("~", .water), Span("-", .deep)][x % 4]
        }
        lines.append([Span(margin)] + water)
        return lines
    }

    /// `parts` joined by `separator` on as few lines as fit `width`; a part wider than that gets a line of its own.
    static func packed(_ parts: [String], separator: String, width: Int) -> [String] {
        var rows = [String]()
        for part in parts {
            if let last = rows.last, last.count + separator.count + part.count <= width {
                rows[rows.count - 1] = last + separator + part
            } else {
                rows.append(part)
            }
        }
        return rows
    }

    // MARK: - Colour

    private enum Tone: Sendable {
        case bold, weak, accent, deep, water, shallow, duck, beak, eye

        func code(_ colour: Colour) -> String {
            switch self {
            case .bold, .eye: "1"
            case .weak: "2"
            case .accent: "1;" + Tone.water.code(colour)
            case .deep: colour.pick(full: "38;2;47;111;214", palette: "38;5;26", basic: "34")
            case .water: colour.pick(full: "38;2;85;159;239", palette: "38;5;75", basic: "94")
            case .shallow: colour.pick(full: "38;2;140;192;247", palette: "38;5;111", basic: "36")
            case .duck: colour.pick(full: "38;2;242;194;48", palette: "38;5;220", basic: "33")
            case .beak: colour.pick(full: "38;2;240;138;36", palette: "38;5;208", basic: "31")
            }
        }
    }

    private struct Span {
        var text: String
        var tone: Tone?
        init(_ text: String, _ tone: Tone? = nil) {
            self.text = text
            self.tone = tone
        }
    }

    /// A line's spans as text, one escape code a run of the same tone and a reset after it.
    private static func render(_ line: [Span], _ colour: Colour) -> String {
        guard colour != .none else { return line.map(\.text).joined() }
        var output = "", open: Tone?
        for span in line {
            if span.tone != open {
                if open != nil { output += "\u{1B}[0m" }
                if let tone = span.tone { output += "\u{1B}[\(tone.code(colour))m" }
                open = span.tone
            }
            output += span.text
        }
        return open == nil ? output : output + "\u{1B}[0m"
    }
}

private extension WelcomeScreen.Colour {
    func pick(full: String, palette: String, basic: String) -> String {
        switch self {
        case .full: full
        case .palette: palette
        case .basic, .none: basic
        }
    }
}
