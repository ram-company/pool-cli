public import CoreGraphics
public import Foundation

/// A decision model on a provider: it answers questions about a photo with probabilities instead of
/// text. Clef (Cloudflare, open weights) and Jev (TypeSafe) take the same kind of request.
public struct Decider: Sendable, Codable, Hashable {
    public var id: String
    public var provider: String
    public var model: String

    public init(id: String, provider: String, model: String) {
        self.id = id
        self.provider = provider
        self.model = model
    }
}

public enum Deciders: Sendable {
    /// Clef-flash (9B, vision) in the llama.cpp team's 4-bit build: `ollama pull` this name.
    public static let localClef = "hf.co/ggml-org/Clef-Flash-GGUF:Q4_K_M"

    /// The decider asked when neither a flag nor `verify.decider` names one: nothing leaves the Mac.
    public static let defaultID = "clef-local"

    public static let builtIn = [
        Decider(id: defaultID, provider: "ollama", model: localClef),
        Decider(id: "clef", provider: "cloudflare", model: "@cf/cloudflare/clef"),
        Decider(id: "clef-flash", provider: "cloudflare", model: "@cf/cloudflare/clef-flash"),
        Decider(id: "jev", provider: "jev", model: "jev-latest"),
    ]

    public static func all(config: PoolSettings) -> [Decider] {
        let own = config.deciders ?? []
        return builtIn.filter { decider in !own.contains { $0.id == decider.id } } + own
    }

    public static func named(_ id: String, config: PoolSettings) throws(PoolError) -> Decider {
        guard let decider = all(config: config).first(where: { $0.id == id }) else {
            throw .config("There is no decision model called \(id); `pool deciders` lists them.")
        }
        return decider
    }
}

/// Asks a decision model about one photo. One client for every provider: they differ only in the
/// address, how the photo is attached, and whether the answers are wrapped.
public struct DecisionClient: Sendable {
    public struct Label: Sendable, Hashable {
        public var name: String
        public var description: String

        public init(_ name: String, _ description: String) {
            self.name = name
            self.description = description
        }
    }

    public enum Question: Sendable {
        /// Graded levels, worst to best; the answer has a probability per level index ("0", "1"…).
        case score(instructions: String, levels: [String])
        /// One of several named labels; the answer has a probability per name.
        case choice(instructions: String, labels: [Label])

        var json: [String: Any] {
            switch self {
            case .score(let instructions, let levels): ["type": "score", "instructions": instructions, "criteria": levels]
            case .choice(let instructions, let labels):
                ["type": "choice", "instructions": instructions, "criteria": Dictionary(labels.map { ($0.name, $0.description) }, uniquingKeysWith: { first, _ in first })]
            }
        }
    }

    public struct Answer: Sendable, Encodable {
        public var choice: String?
        public var probabilities: [String: Double]
    }

    public struct Reply: Sendable {
        public var answers: [String: Answer]
        /// What the provider billed, when it says.
        public var inputTokens: Int?
    }

    public let provider: Provider
    public let model: String
    /// Set for requests that wait out a rate limit together.
    var pace: RequestPace?

    public init(provider: Provider, model: String) {
        self.provider = provider
        self.model = model
    }

    public init(decider: Decider, config: PoolSettings) throws(PoolError) {
        self.init(provider: try Provider.named(decider.provider, config: config), model: decider.model)
    }

    /// The long side photos are loaded at: enough to judge content, small to send.
    public static let longSide: CGFloat = 640

    /// Jev rejects a photo with a side under 280 px or over 1568 px, so a tall screenshot or a
    /// panorama is scaled until its short side is 300 px, and padded if its long side then overflows.
    static func fitted(_ image: CGImage) -> CGImage {
        let width = Double(image.width), height = Double(image.height)
        let short = min(width, height), long = max(width, height)
        guard short < 300 || long > 1568 else { return image }
        let scale = min(max(300 / short, 1), 1568 / long)
        let drawn = CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        let canvas = CGSize(width: max(drawn.width, 300), height: max(drawn.height, 300))
        guard let context = CGContext(
            data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (canvas.width - drawn.width) / 2, y: (canvas.height - drawn.height) / 2, width: drawn.width, height: drawn.height))
        return context.makeImage() ?? image
    }

    public func ask(state: String, photo: CGImage, questions: [String: Question]) async throws(PoolError) -> Reply {
        guard let jpeg = Images.jpegData(Self.fitted(photo), quality: 0.8) else { throw .verifier("the photo could not be encoded") }
        let (url, headers, body) = try request(state: state, jpeg: jpeg, questions: questions.mapValues(\.json))
        let object: [String: Any]
        do {
            object = try await HTTP.post(url, headers: headers, json: body, timeout: 120, pace: pace)
        } catch .model(.remoteFailed(let reason)) {
            throw .verifier(reason)
        }
        guard let reply = Self.reply(in: object) else { throw .verifier("the answer had no answers") }
        return reply
    }

    func request(state: String, jpeg: Data, questions: [String: Any]) throws(PoolError) -> (URL, [String: String], [String: Any]) {
        var headers = try provider.headers()
        let image = jpeg.base64EncodedString()
        switch provider.kind {
        case .ollama:
            return (provider.baseURL.appending(path: "v1/systemone"), headers, ["model": model, "state": state, "images": [image], "questions": questions])
        case .workersAI:
            guard let account = provider.accountID else {
                throw .config("Workers AI needs the Cloudflare account id: `pool config set providers.\(provider.id).accountID <id>`.")
            }
            let url = provider.baseURL.appending(path: "accounts/\(account)/ai/run").appending(path: model)
            return (url, headers, ["state": state, "images": ["data:image/jpeg;base64,\(image)"], "questions": questions])
        case .jev:
            // Jev takes photos as named assets that the state refers to, behind an opt-in header.
            headers["TypeSafe-Danger-Zone-Images"] = "true"
            return (provider.baseURL.appending(path: "systemone"), headers, [
                "model": model,
                "state": ["about": state, "photo": "photo-asset"],
                "assets": ["photo-asset": ["type": "image", "format": "jpg", "data_base64": image]],
                "questions": questions,
            ])
        case .gemini, .voyage, .openAICompatible:
            throw .config("\(provider.id) does not run decision models.")
        }
    }

    /// Ollama and Jev answer `{answers, usage}`; Workers AI wraps the same in `{result: …}`.
    static func reply(in object: [String: Any]) -> Reply? {
        let root = (object["result"] as? [String: Any]) ?? object
        guard let answers = root["answers"] as? [String: Any] else { return nil }
        var parsed = [String: Answer]()
        for (name, value) in answers {
            guard let value = value as? [String: Any] else { continue }
            let probabilities = (value["probabilities"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.doubleValue } ?? [:]
            parsed[name] = Answer(choice: value["choice"] as? String, probabilities: probabilities)
        }
        let usage = (root["usage"] as? [String: Any]) ?? (object["usage"] as? [String: Any])
        return Reply(answers: parsed, inputTokens: (usage?["input_tokens"] as? NSNumber)?.intValue)
    }
}
