internal import Foundation

/// Any JSON, kept as is.
public indirect enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let value) = self { value[key] } else { nil }
    }

    public var array: [JSONValue]? {
        if case .array(let value) = self { value } else { nil }
    }

    public var string: String? {
        if case .string(let value) = self { value } else { nil }
    }
}

/// `pool commands --summary`: every command on one line, built from the parser's own description
/// of itself so it cannot drift from what the parser accepts.
public enum CommandCatalog: Sendable {
    public struct Line: Sendable, Hashable, Encodable {
        public var command: String
        public var abstract: String
        /// Arguments as `<name>`, options as `--name <value>`, flags as `--name`.
        public var options: [String]
        /// True when the command also takes every option in the summary's `filters`.
        public var filters: Bool?
        /// True when the command changes what pool keeps: the index, settings, keys, people, models, the service.
        /// Left out for a command that only reads.
        public var writes: Bool?
        /// True when the command can send photos off this Mac; it does so only with `--accept-upload`.
        public var uploads: Bool?
    }

    public struct ErrorLine: Sendable, Hashable, Encodable {
        public var code: String
        public var exitCode: Int32
        public var retrySafe: Bool
    }

    public struct Summary: Sendable, Hashable, Encodable {
        public var commands: [Line]
        /// The photo filters, listed once: every command whose `filters` is true takes all of them.
        public var filters: [String]
        public var errors: [ErrorLine]
        /// What an agent must not do with what pool prints.
        public var rules: [String]
    }

    /// Both commands documents carry these.
    public static let rules = [
        "A `next` entry with `writes: true` changes something (what pool keeps, the Mac's settings) or needs the person at the Mac, such as a macOS prompt only they can answer: ask the person before running it.",
    ]

    /// Measured on the built tool: `pool commands --summary | wc -c`, and the same without --summary.
    public static let summarySize = "about 20 KB"
    public static let fullSize = "about 270 KB"

    /// `pool commands` as `pool --help` lists it.
    public static let abstract = "For agents: `pool commands --summary --json` is every command, option and error code in \(summarySize); without --summary, \(fullSize)."

    /// The flag that is the person's agreement to an upload: a command that has it can upload.
    static let uploadFlag = "--accept-upload"

    /// - Parameters:
    ///   - root: the parser's description of the root command.
    ///   - writing: the commands that change what pool keeps, as `pool models use`.
    ///   - filterSection: the help section whose options are the shared filters.
    public static func summary(of root: JSONValue, writing: Set<String>, filterSection: String = "Filters", errors: [PoolError] = PoolError.catalog) -> Summary {
        var lines = [Line](), shared = [String]()
        func rendered(_ argument: JSONValue) -> String? {
            guard argument["shouldDisplay"] != .bool(false), let kind = argument["kind"]?.string else { return nil }
            let value = argument["valueName"]?.string ?? "value"
            guard kind != "positional" else { return "<\(value)>" }
            guard let name = argument["preferredName"]?["name"]?.string, name != "help", name != "version" else { return nil }
            return kind == "flag" ? "--\(name)" : "--\(name) <\(value)>"
        }
        func walk(_ node: JSONValue, path: [String]) {
            guard node["shouldDisplay"] != .bool(false) else { return }
            let children = node["subcommands"]?.array ?? []
            if children.isEmpty || !path.isEmpty {
                let arguments = node["arguments"]?.array ?? []
                if shared.isEmpty {
                    shared = arguments.filter { $0["sectionTitle"]?.string == filterSection }.compactMap(rendered)
                }
                let command = (["pool"] + path).joined(separator: " ")
                lines.append(Line(
                    command: command, abstract: node["abstract"]?.string ?? "", options: arguments.compactMap(rendered),
                    filters: nil, writes: writing.contains(command) ? true : nil, uploads: nil))
            }
            for child in children { walk(child, path: path + [child["commandName"]?.string ?? ""]) }
        }
        walk(root, path: [])
        let filters = Set(shared)
        for index in lines.indices {
            if lines[index].options.contains(uploadFlag) { lines[index].uploads = true }
            guard !filters.isEmpty, filters.isSubset(of: lines[index].options) else { continue }
            lines[index].options.removeAll(where: filters.contains)
            lines[index].filters = true
        }
        var seen = Set<String>()
        let codes = errors.filter { seen.insert($0.code).inserted }.map { ErrorLine(code: $0.code, exitCode: $0.exitCode, retrySafe: $0.isRetrySafe) }
        return Summary(commands: lines, filters: shared, errors: codes, rules: rules)
    }
}
