public import CoreGraphics
public import Foundation

/// Pictures in a terminal, three ways: the kitty graphics protocol, inline images (OSC 1337), and
/// blocks of colour that any terminal with 24-bit colour shows. Each gives back the bytes to write;
/// nothing here touches the terminal.
public enum TerminalImages: Sendable {
    public enum Mode: String, Sendable {
        case kitty, iterm, blocks, none
    }

    /// Asks a terminal whether it speaks the kitty protocol: a one-pixel picture it should answer
    /// about without showing. Follow it with `deviceAttributes`, which every terminal answers.
    public static let kittyQuery = "\u{1B}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1B}\\"
    public static let deviceAttributes = "\u{1B}[c"

    /// Whether `reply`, read up to the answer to `deviceAttributes`, holds the kitty answer.
    public static func kittyAnswered(in reply: [UInt8]) -> Bool {
        String(decoding: reply, as: UTF8.self).contains("_Gi=31;OK")
    }

    /// Whether `reply` already holds the answer to `deviceAttributes`: `ESC [ ? … c`.
    public static func deviceAttributesAnswered(in reply: [UInt8]) -> Bool {
        let text = String(decoding: reply, as: UTF8.self)
        guard let start = text.range(of: "\u{1B}[?") else { return false }
        return text[start.upperBound...].contains("c")
    }

    /// The way to show pictures here. A terminal that answered the kitty query wins; otherwise the
    /// environment says what the terminal is. Inside tmux only colour blocks are sure to arrive whole.
    public static func mode(kittyAnswered: Bool, environment: [String: String]) -> Mode {
        let program = environment["TERM_PROGRAM"] ?? "", term = environment["TERM"] ?? ""
        if environment["TMUX"] != nil { return .blocks }
        if kittyAnswered { return .kitty }
        if environment["KITTY_WINDOW_ID"] != nil || environment["GHOSTTY_RESOURCES_DIR"] != nil || term.contains("kitty") || term.contains("ghostty") { return .kitty }
        if environment["ITERM_SESSION_ID"] != nil || program == "iTerm.app" || environment["WEZTERM_EXECUTABLE"] != nil || program == "WezTerm" { return .iterm }
        if program == "WarpTerminal" { return .kitty }
        let colour = environment["COLORTERM"] ?? ""
        if colour == "truecolor" || colour == "24bit" || program == "Apple_Terminal" || program == "vscode" { return .blocks }
        return term.isEmpty || term == "dumb" ? .none : .blocks
    }

    /// Hands a PNG to the terminal under `id` without showing it: sent in base64 pieces of at most
    /// 4,096 bytes, each but the last saying more follows, with the terminal's replies switched off.
    /// A picture is sent once and placed as often as the screen is drawn.
    public static func kittyTransmit(png: Data, id: Int) -> String {
        let encoded = Array(png.base64EncodedString().utf8)
        var output = "", offset = 0
        while offset < encoded.count {
            let end = min(offset + 4096, encoded.count)
            let more = end < encoded.count ? 1 : 0
            // Only the first piece carries the settings; the rest say just whether more follows.
            let keys = offset == 0 ? "a=t,f=100,t=d,q=2,i=\(id),m=\(more)" : "m=\(more)"
            output += "\u{1B}_G\(keys);" + String(decoding: encoded[offset..<end], as: UTF8.self) + "\u{1B}\\"
            offset = end
        }
        return output
    }

    /// Shows the picture sent under `id` at the cursor over `columns` by `rows` cells, leaving the
    /// cursor where it is. It is this picture's one placement: showing it again moves it.
    public static func kittyPlace(id: Int, columns: Int, rows: Int) -> String {
        "\u{1B}_Ga=p,i=\(id),p=1,q=2,C=1,c=\(columns),r=\(rows)\u{1B}\\"
    }

    /// Shows the picture sent under `id` under the text of the cells it covers: a shape for text to
    /// stand on. Only terminals that draw pictures under text do this (a negative z). Whole cells
    /// only, no pixel offset: a terminal fits the picture into what an offset leaves of its cells,
    /// which squeezes it (seen in Ghostty), so a shape that starts mid-row has that half row in it.
    public static func kittyPlaceUnder(id: Int, columns: Int, rows: Int) -> String {
        "\u{1B}_Ga=p,i=\(id),p=1,q=2,C=1,c=\(columns),r=\(rows),z=-1\u{1B}\\"
    }

    /// Takes the picture sent under `id` off the screen and keeps what was sent, to be placed again.
    public static func kittyUnplace(id: Int) -> String { "\u{1B}_Ga=d,d=i,i=\(id),q=2\u{1B}\\" }

    /// Takes the picture sent under `id` off the screen and frees what was sent.
    public static func kittyFree(id: Int) -> String { "\u{1B}_Ga=d,d=I,i=\(id),q=2\u{1B}\\" }

    /// The ids a screen of pictures uses: two rows of six tiles, and the name field's shape. A screen
    /// never sends "erase the display" to a kitty terminal: that frees every picture that is sent
    /// but not placed yet.
    public static let kittyIDs = 1...13
    public static let fieldID = 13

    /// Frees every picture of `kittyIDs`. A signal handler writes it, so it is text the binary holds as it is.
    public static let kittyFreeAll: StaticString = "\u{1B}_Ga=d,d=I,i=1,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=2,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=3,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=4,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=5,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=6,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=7,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=8,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=9,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=10,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=11,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=12,q=2\u{1B}\\\u{1B}_Ga=d,d=I,i=13,q=2\u{1B}\\"

    /// Shows a PNG at the cursor over `columns` by `rows` cells as an inline image.
    public static func iterm(png: Data, columns: Int, rows: Int) -> String {
        guard !png.isEmpty else { return "" }
        return "\u{1B}]1337;File=inline=1;size=\(png.count);width=\(columns);height=\(rows);preserveAspectRatio=1:" + png.base64EncodedString() + "\u{07}"
    }

    /// The picture as `rows` lines of `columns` half blocks: each cell's upper half takes one pixel's
    /// colour and its lower half the pixel's below, so a cell shows two pixels.
    public static func blocks(_ image: CGImage, columns: Int, rows: Int, on background: (red: UInt8, green: UInt8, blue: UInt8)? = nil) -> [String] {
        let height = rows * 2
        // Sizes come from the window, which says anything it likes.
        guard (1...512).contains(columns), (1...256).contains(rows), let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: columns, height: height, bitsPerComponent: 8, bytesPerRow: columns * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { return [] }
        context.interpolationQuality = .high
        // A picture with see-through corners or a faded one shows the terminal's background through.
        if let background {
            context.setFillColor(CGColor(srgbRed: Double(background.red) / 255, green: Double(background.green) / 255, blue: Double(background.blue) / 255, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: columns, height: height))
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: height))
        guard let data = context.data else { return [] }
        let pixels = data.bindMemory(to: UInt8.self, capacity: columns * height * 4)
        func colour(_ x: Int, _ y: Int) -> String {
            let at = (y * columns + x) * 4
            return "\(pixels[at]);\(pixels[at + 1]);\(pixels[at + 2])"
        }
        return (0..<rows).map { row in
            (0..<columns).map { "\u{1B}[38;2;\(colour($0, row * 2));48;2;\(colour($0, row * 2 + 1))m▀" }.joined() + "\u{1B}[0m"
        }
    }

    private static func canvas(width: Int, height: Int) -> CGContext? {
        guard (1...4096).contains(width), (1...4096).contains(height), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// A face as a tile of exactly `width` by `height` pixels: the portrait filling it, its corners
    /// rounded off into nothing, so no frame has to be drawn around it. `opacity` below 1 fades it,
    /// which is how a tile says "marked": nothing can be drawn over a picture in a terminal.
    public static func tile(_ portrait: CGImage, width: Int, height: Int, radius: Double, opacity: Double = 1) -> CGImage? {
        guard let context = canvas(width: width, height: height) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height), corner = min(radius, Double(min(width, height)) / 2)
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.clip()
        context.setAlpha(opacity)
        context.interpolationQuality = .high
        let scale = max(Double(width) / Double(portrait.width), Double(height) / Double(portrait.height))
        let size = CGSize(width: Double(portrait.width) * scale, height: Double(portrait.height) * scale)
        context.draw(portrait, in: CGRect(x: (Double(width) - size.width) / 2, y: (Double(height) - size.height) / 2, width: size.width, height: size.height))
        return context.makeImage()
    }

    /// The name field's shape for cells `rowHeight` pixels tall: Pool's blue, a shade lighter at the
    /// top than at the bottom, two rows tall with ends as round as it is tall. The picture is three
    /// rows tall with half a row of nothing above and below the shape, so that placed on whole
    /// cells from the row above the text, the shape has the text's row in its middle.
    public static func pool(width: Int, rowHeight: Int) -> CGImage? {
        let height = 3 * rowHeight
        guard let context = canvas(width: width, height: height), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bounds = CGRect(x: 0, y: Double(rowHeight) / 2, width: Double(width), height: Double(2 * rowHeight))
        let corner = min(Double(width) / 2, Double(rowHeight))
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.clip()
        let top = CGColor(srgbRed: 0x5D / 255.0, green: 0xA5 / 255.0, blue: 0xF1 / 255.0, alpha: 1)
        let bottom = CGColor(srgbRed: 0x4C / 255.0, green: 0x98 / 255.0, blue: 0xE6 / 255.0, alpha: 1)
        guard let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1]) else { return nil }
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: bounds.maxY), end: CGPoint(x: 0, y: bounds.minY), options: [])
        return context.makeImage()
    }
}
