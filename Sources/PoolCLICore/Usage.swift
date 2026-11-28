internal import Foundation

/// A command and the commands under it, by name: what a line of arguments is read against.
public struct CommandNode: Sendable, Hashable {
    public var name: String
    /// Left out of help: still a command, never a suggestion.
    public var isHidden: Bool
    public var children: [CommandNode]

    public init(_ name: String, isHidden: Bool = false, children: [CommandNode] = []) {
        self.name = name
        self.isHidden = isHidden
        self.children = children
    }
}

/// Reading a command line the way the parser does, to say which command it was for and what was meant.
public enum Usage: Sendable {
    public struct Reading: Sendable, Hashable {
        /// The command the words name, from the root: `["pool", "people", "groups"]`.
        public var path: [String]
        /// The first word that should have been a command and is none.
        public var stray: String?
        /// Commands under `path` that `stray` is close to.
        public var suggestions: [String]

        public var command: String { path.joined(separator: " ") }
        /// The command that prints `path`'s own help.
        public var help: Next { Next(command + " --help", why: "The options and arguments `\(command)` takes.") }
    }

    /// Follows the leading words of `arguments` down `root`. A word that is no command stops the walk;
    /// it is `stray` only where a command was expected, so search text is never taken for a typo.
    public static func read(_ arguments: [String], in root: CommandNode) -> Reading {
        var node = root, path = [root.name]
        for word in arguments {
            guard !word.hasPrefix("-") else { break }
            if let child = node.children.first(where: { $0.name == word }) {
                node = child
                path.append(word)
            } else {
                guard !node.children.isEmpty else { break }
                return Reading(path: path, stray: word, suggestions: nearest(word, among: node.children.filter { !$0.isHidden }.map(\.name)))
            }
        }
        return Reading(path: path, stray: nil, suggestions: [])
    }

    /// Up to three of `names` a typo of `word` could have meant: one or two edits away, or starting with it.
    public static func nearest(_ word: String, among names: [String]) -> [String] {
        let word = word.lowercased()
        guard !word.isEmpty else { return [] }
        let allowed = max(1, min(2, word.count / 3))
        let ranked = names.compactMap { name -> (name: String, distance: Int)? in
            let distance = distance(word, name.lowercased())
            if distance <= allowed { return (name, distance) }
            return word.count >= 3 && name.lowercased().hasPrefix(word) ? (name, allowed + 1) : nil
        }
        return ranked.sorted { ($0.distance, $0.name) < ($1.distance, $1.name) }.prefix(3).map(\.name)
    }

    /// Edits (insert, delete, replace, swap of neighbours) between two words.
    static func distance(_ one: String, _ other: String) -> Int {
        let a = Array(one), b = Array(other)
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var rows = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { rows[i][0] = i }
        for j in 0...b.count { rows[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                rows[i][j] = min(rows[i - 1][j] + 1, rows[i][j - 1] + 1, rows[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    rows[i][j] = min(rows[i][j], rows[i - 2][j - 2] + 1)
                }
            }
        }
        return rows[a.count][b.count]
    }

    /// The parser's message for an unknown option, keeping its "Did you mean" only when the option
    /// it offers is close: the parser offers its nearest one however far that is.
    public static func option(in message: String) -> (message: String, suggestions: [String]) {
        guard let offer = message.range(of: " Did you mean '"), let end = message[offer.upperBound...].firstIndex(of: "'") else { return (message, []) }
        let offered = String(message[offer.upperBound..<end])
        let typed = message.split(separator: "'", omittingEmptySubsequences: false).dropFirst().first.map(String.init) ?? ""
        func bare(_ option: String) -> String { String(option.drop { $0 == "-" }) }
        guard !nearest(bare(typed), among: [bare(offered)]).isEmpty else { return (String(message[..<offer.lowerBound]), []) }
        return (message, [offered])
    }
}
