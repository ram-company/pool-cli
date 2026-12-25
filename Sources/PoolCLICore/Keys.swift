public import Foundation

/// API keys, one per provider and host. The provider's environment variables win (`GEMINI_API_KEY`);
/// otherwise the keys file, which the background service reads too. Keys never reach output or
/// logs. A built-in provider pointed at another address gets neither the stored key nor the
/// environment's: it needs its own `pool keys set`, so a changed setting cannot carry a key away.
public enum Keys: Sendable {
    public enum Origin: String, Sendable, Encodable { case environment, file }

    /// One JSON file in the data folder, readable by its owner only. Not the login Keychain: an item
    /// there belongs to the signature that wrote it, so macOS asked for every key again after each
    /// new signature, also when the background service read one with nobody there.
    public static let fileName = "keys.json"
    public static var url: URL { PoolData.directory.appending(path: fileName) }

    /// The file says it is pool's own, since `POOL_DATA` may name a folder holding another `keys.json`.
    private struct Stored: Codable {
        static let format = "pool-keys/1"
        var format = Stored.format
        var keys: [String: String]
    }

    /// Whether the entry is the keys file, or a save a crash left unfinished, by its own word and not
    /// by its name alone: `pool uninstall` removes only these.
    static func owns(_ name: String, _ file: URL) -> Bool {
        let isOwn = { (file: URL) in (try? read(file)) != nil }
        return name == fileName ? isOwn(file) : PrivateFile.isUnfinishedSave(name, of: fileName, at: file, isOwn: isOwn)
    }

    public static func key(for provider: Provider) throws(PoolError) -> String? {
        try lookup(provider)?.key
    }

    /// Where a provider's key comes from, for a listing that never shows the key.
    public static func origin(of provider: Provider) throws(PoolError) -> Origin? {
        try lookup(provider)?.origin
    }

    private static func lookup(_ provider: Provider) throws(PoolError) -> (key: String, origin: Origin)? {
        if let key = environmentKey(for: provider) { return (key, .environment) }
        return try stored(provider.keyAccount).map { ($0, .file) }
    }

    private static func environmentKey(for provider: Provider) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let isMoved = Provider.builtIn.contains { $0.id == provider.id } && !provider.isAtBuiltInAddress
        return isMoved ? nil : provider.environment.lazy.compactMap { environment[$0] }.first { !$0.isEmpty }
    }

    /// What the file holds under this name; nil when it holds nothing.
    static func stored(_ name: String, in file: URL = url) throws(PoolError) -> String? {
        try load(from: file)[name]
    }

    /// Every stored key by its name; none when there is no file. A file that is not the one pool
    /// writes is an error, never "no keys": the next save would replace it and lose what it holds.
    static func load(from file: URL = url) throws(PoolError) -> [String: String] {
        var status = stat()
        guard lstat(file.path, &status) == 0 else {
            if errno == ENOENT { return [:] }
            throw .io("\(file.path) could not be read: \(String(cString: strerror(errno))).")
        }
        let keys = try read(file)
        guard status.st_mode & 0o077 == 0 else {
            throw .io("\(file.path) holds API keys and other users of this Mac can read it. Fix: chmod 600 \(Argv.quoted(file.path))")
        }
        // A rule on the file opens it to whoever the rule names, whatever its mode says.
        guard !hasAccessRules(file) else {
            throw .io("\(file.path) holds API keys and carries access rules beside its owner's. Fix: chmod -N \(Argv.quoted(file.path))")
        }
        return keys.filter { !$0.value.isEmpty }
    }

    /// What a keys file of pool's own holds, whoever may read it; a link, a folder or another file is none.
    private static func read(_ file: URL) throws(PoolError) -> [String: String] {
        var status = stat()
        guard lstat(file.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, let data = try? Data(contentsOf: file),
              let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.format == Stored.format else {
            throw .io("\(file.path) is not the keys file pool writes; move it away and run `pool keys set` again.")
        }
        return stored.keys
    }

    private static func hasAccessRules(_ file: URL) -> Bool {
        guard let rules = acl_get_file(file.path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(rules)) }
        var entry: acl_entry_t?
        return acl_get_entry(rules, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }

    public static func set(_ key: String, for provider: Provider) throws(PoolError) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .query(.invalidArgument("The key is empty.")) }
        try change { $0[provider.keyAccount] = trimmed }
    }

    /// Whether there was a key to remove: the one for the provider's address, else those left from an earlier address
    /// or from a provider the settings no longer name.
    public static func remove(_ id: String, config: PoolSettings, in file: URL = url) throws(PoolError) -> Bool {
        let provider = Provider.all(config: config).first { $0.id == id }
        var stored = false
        try change(in: file) { keys in
            let accounts = keys.keys.filter { $0 == id || $0.hasPrefix("\(id)@") }
            let current = accounts.filter { $0 == provider?.keyAccount }
            for account in current.isEmpty ? accounts : current { keys[account] = nil }
            stored = !accounts.isEmpty
        }
        if !stored, provider == nil { _ = try Provider.named(id, config: config) }
        return stored
    }

    /// One change at a time, each read under the lock it is saved under: two `pool keys set` at once
    /// must not each save without the other's key.
    static func change(in file: URL = url, _ body: (inout [String: String]) -> Void) throws(PoolError) {
        try PrivateFile.locked(beside: file) { () throws(PoolError) in
            let stored = try load(from: file)
            var keys = stored
            body(&keys)
            guard keys != stored else { return }
            guard !keys.isEmpty else {
                guard unlink(file.path) == 0 || errno == ENOENT else { throw .io("Could not remove \(file.path): \(String(cString: strerror(errno))).") }
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(Stored(keys: keys)) else { throw .io("The keys could not be encoded.") }
            try PrivateFile.replace(file, with: data)
        }
    }
}
