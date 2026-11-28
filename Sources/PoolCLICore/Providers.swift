public import Foundation

/// Where a remote or local model server lives and how to talk to it. A provider is data: the
/// built-in ones below, changed or added to in `config.json`. Its key is never part of it.
public struct Provider: Sendable, Hashable, Encodable {
    /// The wire format the server speaks.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case gemini, voyage, ollama, workersAI, jev, openAICompatible

        var capabilities: [Capability] {
            switch self {
            case .gemini: [.embedPhotos, .embedText, .describe]
            case .voyage: [.embedPhotos, .embedText]
            case .ollama: [.describe, .decide]
            case .workersAI, .jev: [.decide]
            case .openAICompatible: [.describe]
            }
        }
    }

    public enum Capability: String, Codable, Sendable { case embedPhotos, embedText, describe, decide }

    public enum Auth: String, Codable, Sendable, CaseIterable {
        case none
        /// `Authorization: Bearer <key>`.
        case bearer
        /// `x-goog-api-key: <key>`.
        case googleKey
    }

    public let id: String
    public var kind: Kind
    public var baseURL: URL
    public var auth: Auth
    /// Workers AI addresses calls by account.
    public var accountID: String?
    /// Environment variables that hold the key, checked before the keys file.
    public var environment: [String]

    public var capabilities: [Capability] { kind.capabilities }

    /// True when photos sent to it leave this Mac.
    public var isRemote: Bool {
        !["localhost", "127.0.0.1", "::1"].contains(baseURL.host() ?? "")
    }

    /// The built-in provider of this id still at its own address, if this is one.
    var isAtBuiltInAddress: Bool {
        Self.builtIn.contains { $0.id == id && $0.baseURL.host() == baseURL.host() }
    }

    /// The name this provider's key is stored under. A key is stored for one host: pointing a provider
    /// at another address (a proxy) does not send it the key stored for the old one.
    var keyAccount: String {
        isAtBuiltInAddress ? id : "\(id)@\(baseURL.host() ?? "")"
    }

    public static let builtIn: [Provider] = [
        Provider(id: "gemini", kind: .gemini, baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta")!, auth: .googleKey,
                 environment: ["GEMINI_API_KEY", "GOOGLE_API_KEY"]),
        Provider(id: "voyage", kind: .voyage, baseURL: URL(string: "https://api.voyageai.com/v1")!, auth: .bearer, environment: ["VOYAGE_API_KEY"]),
        Provider(id: "ollama", kind: .ollama, baseURL: URL(string: "http://localhost:11434")!, auth: .none, environment: []),
        Provider(id: "cloudflare", kind: .workersAI, baseURL: URL(string: "https://api.cloudflare.com/client/v4")!, auth: .bearer,
                 environment: ["CLOUDFLARE_API_TOKEN"]),
        Provider(id: "jev", kind: .jev, baseURL: URL(string: "https://api.typesafe.ai/v1")!, auth: .bearer, environment: ["TYPESAFE_API_KEY", "JEV_API_KEY"]),
    ]

    /// The built-in providers with the config's changes applied, then the config's own.
    public static func all(config: PoolSettings) -> [Provider] {
        var providers = builtIn
        for entry in config.providers ?? [] {
            if let index = providers.firstIndex(where: { $0.id == entry.id }) {
                if let kind = entry.kind { providers[index].kind = kind }
                if let baseURL = entry.baseURL { providers[index].baseURL = baseURL }
                if let auth = entry.auth { providers[index].auth = auth }
                if let accountID = entry.accountID { providers[index].accountID = accountID }
            } else if let kind = entry.kind, let baseURL = entry.baseURL {
                providers.append(Provider(
                    id: entry.id, kind: kind, baseURL: baseURL, auth: entry.auth ?? .bearer, accountID: entry.accountID,
                    environment: entry.environment ?? [],
                ))
            }
        }
        return providers
    }

    public static func named(_ id: String, config: PoolSettings) throws(PoolError) -> Provider {
        guard var provider = all(config: config).first(where: { $0.id == id }) else {
            throw .config("There is no provider called \(id); `pool providers` lists them. A new one needs a kind and a baseURL in config.json.")
        }
        guard provider.baseURL.scheme == "https" || (provider.baseURL.scheme == "http" && !provider.isRemote) else {
            throw .config("providers.\(id).baseURL must be https; plain http is only for a server on this Mac.")
        }
        // Stored by `pool keys set cloudflare-account` before providers had settings of their own.
        if provider.kind == .workersAI, provider.accountID == nil {
            if let account = ProcessInfo.processInfo.environment["CLOUDFLARE_ACCOUNT_ID"] {
                provider.accountID = account
            } else {
                provider.accountID = try Keys.stored("cloudflare-account")
            }
        }
        return provider
    }

    /// The key, or nil when the provider needs none. Throws when one is needed and missing.
    public func key() throws(PoolError) -> String? {
        guard auth != .none else { return nil }
        guard let key = try Keys.key(for: self) else { throw .model(.keyMissing(id)) }
        return key
    }

    /// The headers that carry the key.
    func headers() throws(PoolError) -> [String: String] {
        guard let key = try key() else { return [:] }
        return auth == .googleKey ? ["x-goog-api-key": key] : ["Authorization": "Bearer \(key)"]
    }
}
