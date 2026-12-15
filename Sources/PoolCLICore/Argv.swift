public import Foundation

/// The command line as typed, for `next` hints that re-run it with one option changed.
public enum Argv: Sendable {
    /// What followed `pool` on this run.
    public static var typed: [String] { Array(CommandLine.arguments.dropFirst()) }

    /// An agreement is the person's to give each time: a suggested command never carries one.
    /// `--yes` is the agreement to `pool uninstall` and to a change pool cannot take back; `--ask-again`
    /// is the person's word that an earlier question from macOS is gone.
    public static let agreements: Set<String> = ["--accept-upload", "--accept-license", "--yes", "--ask-again"]

    /// The command line as typed, for running it once more.
    public static func rerun(in arguments: [String] = typed) -> String {
        let (words, rest) = options(in: arguments)
        return (["pool"] + words + rest).map(quoted).joined(separator: " ")
    }

    /// The command line without `option` and its value.
    public static func rerun(dropping option: String, in arguments: [String] = typed) -> String {
        var (words, rest) = options(in: arguments)
        while let index = words.firstIndex(where: { $0 == option || $0.hasPrefix(option + "=") }) {
            words.removeSubrange(index..<min(words.count, index + (words[index] == option ? 2 : 1)))
        }
        return (["pool"] + words + rest).map(quoted).joined(separator: " ")
    }

    /// The command line with `option` set to `value`, or just present when it takes none.
    public static func rerun(setting option: String, to value: String?, in arguments: [String] = typed) -> String {
        var (words, rest) = options(in: arguments)
        var index = 0
        while index < words.count {
            if words[index] == option {
                words.removeSubrange(index..<min(words.count, index + (value == nil ? 1 : 2)))
            } else if words[index].hasPrefix(option + "=") {
                words.remove(at: index)
            } else {
                index += 1
            }
        }
        words.append(option)
        if let value { words.append(value) }
        return (["pool"] + words + rest).map(quoted).joined(separator: " ")
    }

    /// The command with only the options in `options` (true for one that takes a value), as typed.
    public static func rerun(keeping options: [String: Bool], in arguments: [String] = typed) -> String {
        let (words, _) = Self.options(in: arguments)
        var kept = Array(words.prefix { !$0.hasPrefix("-") })
        var index = kept.count
        while index < words.count {
            let word = words[index]
            let name = String(word.split(separator: "=", maxSplits: 1).first ?? "")
            let takesValue = options[name]
            let valueFollows = takesValue == true && !word.contains("=")
            if takesValue != nil { kept += [word] + (valueFollows ? words[(index + 1)..<min(words.count, index + 2)] : []) }
            index += valueFollows ? 2 : 1
        }
        return (["pool"] + kept).map(quoted).joined(separator: " ")
    }

    /// The words options live among, without agreements, and the `--` with everything after it:
    /// past the terminator every word is search text, so an option added there would be one too.
    private static func options(in arguments: [String]) -> (words: [String], rest: [String]) {
        let end = arguments.firstIndex(of: "--") ?? arguments.endIndex
        return (arguments[..<end].filter { !agreements.contains($0) }, Array(arguments[end...]))
    }

    /// Photo ids as given, or one a line from stdin when the only one given is `-`: a folder photo's id
    /// is its path, which `$(…)` splits at every space, so `pool search … --format ids | pool show -`.
    public static func photoIDs(_ given: [String], stdin: () -> String = readStandardInput) throws(PoolError) -> [String] {
        guard given.contains("-") else { return given }
        guard given == ["-"] else { throw .query(.invalidArgument("`-` reads the ids from stdin, one a line, and takes no other id beside it.")) }
        // Lines end at a line feed only: a carriage return or another line separator may be part of a path.
        let text = stdin()
        // A read from a pipe does not end on a stop; what was asked for meanwhile no longer is.
        guard !Task.isCancelled else { throw .cancelled }
        let ids = text.unicodeScalars.split(separator: "\n").map { String(Substring($0)) }.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }.filter { !$0.allSatisfy(\.isWhitespace) }
        guard !ids.isEmpty else { throw .query(.invalidArgument("`-` read no ids from stdin: pipe them in, one a line (`--format ids`).")) }
        return ids
    }

    public static func readStandardInput() -> String {
        String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    }

    public static func quoted(_ word: String) -> String {
        let plain = !word.isEmpty && word.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "@%+=:,./-_").contains($0) || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
        return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
