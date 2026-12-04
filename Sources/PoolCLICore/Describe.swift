import Foundation
internal import CoreGraphics
#if canImport(FoundationModels)
internal import FoundationModels
@_spi(PoolCLI) import PoolIndexPipeline
@_spi(PoolCLI) import PoolKit
#endif

/// A vision-language model that writes what a photo shows, for `pool index --describe`. The text is
/// stored per describer and searched with `--hybrid`, next to the text read from the photo.
public struct Describer: Sendable, Hashable, Encodable {
    public enum Runtime: Sendable, Hashable, Encodable {
        /// Apple's on-device model through FoundationModels (macOS 27).
        case apple
        /// A vision model behind a chat endpoint: Ollama on this Mac, Gemini, or any server that
        /// speaks the OpenAI chat format. The provider decides where the photo goes.
        case chat(provider: String, model: String)
    }

    public let id: String
    public let name: String
    public let summary: String
    public let runtime: Runtime
    /// Photos described at once; local models share one Neural Engine or GPU.
    let concurrency: Int

    public static let apple = Describer(
        id: "apple", name: "Apple on-device model",
        summary: "Built into macOS 27: free, nothing to download, about 22 s a screenshot; outlines more than details.",
        runtime: .apple, concurrency: 2,
    )

    public static let catalog: [Describer] = [
        apple,
        Describer(
            id: "qwen3.5", name: "Qwen 3.5 4B through Ollama (Apache 2.0)",
            summary: "The best local descriptions measured here, about 6 s a screenshot; `ollama pull qwen3.5:4b` (4 GB) first.",
            runtime: .chat(provider: "ollama", model: "qwen3.5:4b"), concurrency: 2,
        ),
        Describer(
            id: "gemini-3.1-flash-lite", name: "Gemini 3.1 Flash-Lite (Google, remote)",
            summary: "Uploads every photo; about $0.0003 a photo at list price.",
            runtime: .chat(provider: "gemini", model: "gemini-3.1-flash-lite"), concurrency: 8,
        ),
    ]

    /// The catalog, then the config's own: a vision model on any provider that describes.
    public static func all(config: PoolSettings) -> [Describer] {
        let own = (config.describers ?? []).map { entry in
            Describer(
                id: entry.id, name: entry.name ?? "\(entry.model) on \(entry.provider)", summary: "From the settings file.",
                runtime: .chat(provider: entry.provider, model: entry.model), concurrency: 4,
            )
        }
        return catalog.filter { describer in !own.contains { $0.id == describer.id } } + own
    }

    public static func named(_ id: String, config: PoolSettings) throws(PoolError) -> Describer {
        guard let describer = all(config: config).first(where: { $0.id == id.lowercased() }) else {
            throw .query(.invalidArgument("No describer called \(id); `pool describers` lists them."))
        }
        return describer
    }

    /// The host photos go to, when its provider is not on this Mac and can be told.
    public func uploadHost(config: PoolSettings) -> String? {
        guard case .chat(let provider, _) = runtime, let provider = try? Provider.named(provider, config: config), provider.isRemote else { return nil }
        return provider.baseURL.host()
    }

    /// True when its provider is not on this Mac.
    public func uploadsPhotos(config: PoolSettings) -> Bool {
        guard case .chat(let provider, _) = runtime else { return false }
        return (try? Provider.named(provider, config: config))?.isRemote ?? true
    }

    /// Bumped with the prompt, so descriptions written with an older one are redone.
    static let promptVersion = 1

    /// Descriptions are stored under this key: one per describer and prompt.
    var key: String { "\(id)|p\(Self.promptVersion)" }

    /// The short side photos are sent at: enough for these models to read signs and labels.
    static let shortSide: CGFloat = 768

    static let system = "You describe photos for a personal photo search. Each description is indexed for full-text search, so write it as the words and phrases the owner would type to find this photo again. Be specific, concrete and dense with searchable terms; skip filler."

    static func prompt(text: String?) -> String {
        var prompt = """
            Describe this photo in 2 to 5 sentences of plain prose. No markdown, no lists, no opening like "This photo shows".
            Lead with what it is: a camera photo of a place, people, food, an animal or an object, or a screenshot of an app or website (name it).
            Then add every specific a person might search for: places and landmarks, brands and products, dishes, animals, activities, the season, time of day and weather, and short distinctive text that is visible (names, prices, dates, codes).
            Only include what is visible or clearly identifiable. Do not guess who people are, and do not describe interface chrome.
            """
        if let text, !text.isEmpty {
            prompt += "\n\nText read from the photo, as a hint (trust the image when they disagree):\n\(text.prefix(1500))"
        }
        return prompt
    }

    /// Where a chat describer's requests go and how they carry the key: looked up once for a job,
    /// not for every photo.
    public struct Chat: Sendable {
        let provider: Provider
        let model: String
        let headers: [String: String]
    }

    /// Nil for the on-device model.
    public func chat(config: PoolSettings) throws(PoolError) -> Chat? {
        guard case .chat(let id, let model) = runtime else { return nil }
        let provider = try Provider.named(id, config: config)
        // Gemini's OpenAI-format endpoint takes the key as a bearer token, unlike its own API.
        let headers = try provider.kind == .gemini ? provider.key().map { ["Authorization": "Bearer \($0)"] } ?? [:] : provider.headers()
        return Chat(provider: provider, model: model, headers: headers)
    }

    /// The description, or an empty one for a photo this model will not take: the job goes on, and
    /// the photo is not asked about again.
    func describe(_ image: CGImage, text: String?, chat: Chat?) async throws(PoolError) -> String {
        func attempt(hint: String?) async throws(PoolError) -> String {
            if let chat {
                try await Self.describeWithChat(chat, image, prompt: Self.prompt(text: hint))
            } else {
                try await Self.describeOnDevice(image, prompt: Self.prompt(text: hint))
            }
        }
        do throws(PoolError) {
            return try await attempt(hint: text).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch .model(.remoteRejected) {
            // The text read from the photo is only a hint: try without it before giving the photo up.
            guard text?.isEmpty == false else { return "" }
            do throws(PoolError) {
                return try await attempt(hint: nil).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch .model(.remoteRejected) {
                return ""
            }
        }
    }

    private static func describeOnDevice(_ image: CGImage, prompt: String) async throws(PoolError) -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 27, *) else { throw .model(.loadFailed("Apple's on-device model takes photos from macOS 27")) }
        let model = SystemLanguageModel.default
        guard model.capabilities.contains(.vision) else {
            throw .model(.loadFailed("Apple's on-device model is not available on this Mac (Apple Intelligence off, or still downloading)"))
        }
        do {
            let session = LanguageModelSession(model: model, instructions: system)
            return try await session.respond {
                prompt
                Attachment(image)
            }.content
        } catch {
            if PoolError.wrap(error) == .cancelled { throw .cancelled }
            let reason = "Apple's on-device model: \(error.localizedDescription)"
            throw .model(turnsDownOnePhoto(error) ? .remoteRejected(reason) : .remoteFailed(reason))
        }
        #else
        throw .model(.loadFailed("this build has no FoundationModels"))
        #endif
    }

    #if canImport(FoundationModels)
    /// True when the model refused this photo (too long for its context, its safety filter, a
    /// language it does not write), which says nothing about the next one.
    @available(macOS 27, *)
    private static func turnsDownOnePhoto(_ error: any Error) -> Bool {
        switch error {
        case let error as LanguageModelError:
            switch error {
            case .contextSizeExceeded, .guardrailViolation, .refusal, .unsupportedLanguageOrLocale, .unsupportedTranscriptContent: true
            default: false
            }
        // A build that also runs on macOS before 27 is given these older errors instead.
        case let error as LanguageModelSession.GenerationError:
            switch error {
            case .exceededContextWindowSize, .guardrailViolation, .refusal, .unsupportedLanguageOrLocale: true
            default: false
            }
        default: false
        }
    }
    #endif

    /// One chat request with the photo attached, in the shape the provider's kind speaks.
    private static func describeWithChat(_ chat: Chat, _ image: CGImage, prompt: String) async throws(PoolError) -> String {
        let provider = chat.provider, model = chat.model
        guard let data = HTTP.jpegBase64(image) else { throw .io("Could not encode the photo") }
        let content: String?
        switch provider.kind {
        case .ollama:
            let response: [String: Any]
            do {
                response = try await HTTP.post(provider.baseURL.appending(path: "api/chat"), headers: chat.headers, json: [
                    "model": model, "stream": false, "think": false, "options": ["temperature": 0],
                    "messages": [
                        ["role": "system", "content": system],
                        ["role": "user", "content": prompt, "images": [data]],
                    ],
                ], timeout: 300)
            } catch .model(.remoteFailed(let reason)) {
                throw .model(.remoteFailed("Ollama (`brew services start ollama`, then `ollama pull \(model)`): \(reason)"))
            }
            content = (response["message"] as? [String: Any])?["content"] as? String
        case .gemini, .openAICompatible:
            // Gemini serves the OpenAI chat format under `openai/`; other servers at their base URL.
            let path = provider.kind == .gemini ? "openai/chat/completions" : "chat/completions"
            let response = try await HTTP.post(provider.baseURL.appending(path: path), headers: chat.headers, json: [
                "model": model, "temperature": 0,
                "messages": [
                    ["role": "system", "content": system],
                    ["role": "user", "content": [
                        ["type": "text", "text": prompt],
                        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(data)"]],
                    ]],
                ],
            ], timeout: 300)
            content = ((response["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
        case .voyage, .workersAI, .jev:
            throw .config("The provider \(provider.id) does not describe photos; use one of kind ollama, gemini or openAICompatible.")
        }
        guard let content, !content.isEmpty else { throw .model(.remoteFailed("\(provider.id)'s \(model) answered with no text")) }
        return content
    }
}

extension Indexer {
    public struct DescribeSummary: Sendable, Encodable {
        public let describer: String
        public let described: Int
        public let unreadable: Int
        public let seconds: Double

        /// The same job over another source, added up.
        public static func + (one: DescribeSummary, other: DescribeSummary) -> DescribeSummary {
            DescribeSummary(
                describer: one.describer, described: one.described + other.described,
                unreadable: one.unreadable + other.unreadable, seconds: one.seconds + other.seconds)
        }
    }

    /// Writes a description for every photo the query covers that this describer has not described
    /// yet. Photos load through the same lanes as indexing; text read earlier goes in as a hint.
    /// `chat` is the provider the caller checked upload consent against, resolved once.
    public func describe(source: any AssetSource, query: PhotoQuery, describer: Describer, chat: Describer.Chat?) async throws(PoolError) -> DescribeSummary {
        let start = ContinuousClock.now
        var described = 0
        guard let scoped = Self.scope(query, to: source) else { return DescribeSummary(describer: describer.id, described: 0, unreadable: 0, seconds: 0) }
        let unreadable: Int
        do throws(IndexingError<PoolError>) { unreadable = try await runJob(
            width: describer.concurrency, batch: 16,
            page: { cursor throws(IndexError) in
                let rows = try store.pendingDescriptions(scoped, describer: describer.key, after: cursor, limit: 128)
                return (rows.filter { scoped.containsRegion($0.record) }.map { ($0.rowID, (record: $0.record, text: $0.text)) }, rows.last?.rowID)
            },
            work: { (item: (record: PhotoRecord, text: String?)) -> Result<String, PoolError>? in
                guard let image = await source.jobImage(for: item.record, side: Describer.shortSide) else { return nil }
                do throws(PoolError) {
                    return .success(try await describer.describe(image, text: item.text, chat: chat))
                } catch {
                    // A model or provider failure stops the job.
                    return .failure(error)
                }
            },
            save: { answers throws(IndexError) in
                try store.saveDescriptions(answers.map { ($0.rowID, $0.output) }, describer: describer.key)
                described += answers.count
                publish(.describing(described: described))
            },
        ) } catch { throw PoolError(error) }
        return DescribeSummary(describer: describer.id, described: described, unreadable: unreadable, seconds: (ContinuousClock.now - start).seconds)
    }
}
