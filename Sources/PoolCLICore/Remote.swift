import Foundation
internal import CoreGraphics
@_spi(PoolCLI) import PoolModels

/// A model that runs on a provider's servers: every photo it embeds is uploaded there, and every
/// search sends the query text.
public struct RemoteModel: Sendable, Hashable, Encodable {
    public enum API: String, Sendable, Hashable, Encodable { case gemini, voyage }

    public let api: API
    /// The provider's id in the registry; its address and key come from there.
    public let provider: String
    public let model: String
    public let dimension: Int
    /// Short side of the uploaded JPEG; it also sets what the provider bills.
    public let imageSide: Int
    public let batchSize: Int
    /// List price per image, for the estimate `pool models install` prints.
    public let dollarsPerImage: Double
}

/// Where a remote model's photos were agreed to go: written when it is installed and checked at
/// every request, so a provider pointed at another host afterwards needs the agreement again.
struct UploadConsent: Codable, Equatable {
    var host: String
    var auth: Provider.Auth

    init(_ provider: Provider) {
        host = provider.baseURL.host() ?? ""
        auth = provider.auth
    }

    /// Throws unless `marker` records an agreement to send photos to `provider` as it is now.
    ///
    /// A marker that is missing (the model was removed), unreadable or not a record is no agreement.
    static func require(at marker: URL, for provider: Provider, model: String) throws(PoolError) {
        guard let data = try? Data(contentsOf: marker), let agreed = recorded(in: data, providerID: provider.id), agreed == UploadConsent(provider) else {
            throw .model(.uploadNotAccepted(model, host: provider.baseURL.host()))
        }
    }

    /// An install from before the record was kept left an empty marker: it agreed to the provider's own address.
    private static func recorded(in data: Data, providerID: String) -> UploadConsent? {
        data.isEmpty ? Provider.builtIn.first { $0.id == providerID }.map(UploadConsent.init) : try? JSONDecoder().decode(UploadConsent.self, from: data)
    }
}

/// Follows a redirect only within the host it asked: the key and the photo in a request are for
/// that host alone.
final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        let from = task.originalRequest?.url, to = request.url
        let sameOrigin = from != nil && from?.scheme == to?.scheme && from?.host() == to?.host() && from?.port == to?.port
        completionHandler(sameOrigin ? request : nil)
    }
}

/// JSON over HTTPS with the retries every provider asks for: 429 and 5xx back off, honouring
/// `Retry-After`, and so do a timeout and a dropped connection; other failures are final. With a `pace`, a 429
/// pauses every request that shares it instead.
enum HTTP {
    static func post(
        _ url: URL, headers: [String: String], json: [String: Any], timeout: TimeInterval = 60, pace: RequestPace? = nil,
    ) async throws(PoolError) -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        } catch {
            throw .io("Could not encode the request: \(error.localizedDescription)")
        }
        var attempt = 0
        while true {
            let round = try await pace?.turn() ?? 0
            attempt += 1
            let wait: Duration
            do {
                let (data, response) = try await URLSession.shared.data(for: request, delegate: SameOriginRedirects())
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw PoolError.model(.remoteFailed("\(url.host() ?? "the provider") answered with something other than a JSON object"))
                    }
                    pace?.answered(in: round)
                    return object
                }
                let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    .flatMap { Duration(seconds: min($0, 60)) }
                if status == 429, let pace, pace.refused(in: round, retryAfter: retryAfter) {
                    attempt -= 1
                    continue
                }
                let body = String(decoding: data.prefix(400), as: UTF8.self)
                guard status == 429 && pace == nil || status >= 500, attempt < 5 else {
                    let answer = "\(url.host() ?? "the provider") answered HTTP \(status): \(body)"
                    // Gemini answers a bad key with 400, not 401.
                    if status == 401 || status == 403 || body.contains("API_KEY_INVALID") { throw PoolError.model(.keyRejected(answer)) }
                    if status == 400 || status == 413 || status == 422 { throw PoolError.model(.remoteRejected(answer)) }
                    throw PoolError.model(.remoteFailed(answer))
                }
                wait = retryAfter ?? .seconds(pow(2, Double(attempt - 1)))
            } catch let error as PoolError {
                throw error
            } catch {
                if Task.isCancelled || PoolError.wrap(error) == .cancelled || (error as? URLError)?.code == .cancelled { throw .cancelled }
                // A connection that timed out or dropped may go through again; a host that is not there or refuses will not.
                let passing: Set<URLError.Code> = [.timedOut, .networkConnectionLost]
                guard attempt < 5, let code = (error as? URLError)?.code, passing.contains(code) else {
                    throw .model(.remoteFailed(error.localizedDescription))
                }
                wait = .seconds(pow(2, Double(attempt - 1)))
            }
            do {
                try await Task.sleep(for: wait)
            } catch {
                throw .cancelled
            }
        }
    }

    static func jpegBase64(_ image: CGImage, quality: Double = 0.85) -> String? {
        Images.jpegData(image, quality: quality)?.base64EncodedString()
    }
}

/// Embeds photos and query text with a `RemoteModel`.
struct RemoteEmbedder: Sendable {
    /// Where requests go, and on what agreement.
    enum Destination: Sendable {
        /// The provider as the settings have it at each request, held to the agreement the install recorded.
        case installed(marker: URL, model: String)
        /// The provider the person is agreeing to now: the install's own check, before any record exists.
        case agreeing(Provider)
    }

    let spec: RemoteModel
    let destination: Destination

    private func provider() throws(PoolError) -> Provider {
        switch destination {
        case .agreeing(let provider): return provider
        case .installed(let marker, let model):
            let provider = try Provider.named(spec.provider, config: try PoolSettings.load())
            try UploadConsent.require(at: marker, for: provider, model: model)
            return provider
        }
    }

    func embed(text: String) async throws(PoolError) -> [Float] {
        let provider = try provider()
        let headers = try provider.headers()
        switch spec.api {
        case .gemini:
            let response = try await HTTP.post(geminiURL("embedContent", provider), headers: headers, json: [
                "model": "models/\(spec.model)",
                // gemini-embedding-2 takes the task in the text rather than a task_type.
                "content": ["parts": [["text": "task: search result | query: \(text)"]]],
                "output_dimensionality": spec.dimension,
            ])
            guard let values = (response["embedding"] as? [String: Any])?["values"] as? [Double] else { throw Self.malformed }
            return values.map(Float.init)
        case .voyage:
            let vectors = try await voyage(inputs: [[["type": "text", "text": text]]], inputType: "query", provider: provider, headers: headers)
            guard let vector = vectors.first else { throw Self.malformed }
            return vector
        }
    }

    /// Nil for an image the provider rejects on its own; a failure of the whole request throws.
    func embed(images: [CGImage]) async throws(PoolError) -> [[Float]?] {
        let provider = try provider()
        let headers = try provider.headers()
        let encoded = images.map { HTTP.jpegBase64($0) }
        let present = encoded.indices.filter { encoded[$0] != nil }
        guard !present.isEmpty else { return images.map { _ in nil } }
        do {
            let vectors = try await embed(encoded: present.map { encoded[$0]! }, provider: provider, headers: headers)
            var result = [[Float]?](repeating: nil, count: images.count)
            for (index, vector) in zip(present, vectors) { result[index] = vector }
            return result
        } catch .model(.remoteRejected(let reason)) {
            // One unacceptable image fails the whole batch; find it by asking for each alone.
            var result = [[Float]?](repeating: nil, count: images.count)
            guard present.count > 1 else { return result }
            for index in present {
                do {
                    result[index] = try await embed(encoded: [encoded[index]!], provider: provider, headers: headers).first
                } catch .model(.remoteRejected) {
                    continue
                }
            }
            // Every image refused alone as well: the request is wrong, not the photos.
            guard result.contains(where: { $0 != nil }) else { throw .model(.remoteFailed(reason)) }
            return result
        }
    }

    private func embed(encoded: [String], provider: Provider, headers: [String: String]) async throws(PoolError) -> [[Float]] {
        switch spec.api {
        case .gemini:
            let requests = encoded.map { data -> [String: Any] in
                [
                    "model": "models/\(spec.model)",
                    "content": ["parts": [["inline_data": ["mime_type": "image/jpeg", "data": data]]]],
                    "output_dimensionality": spec.dimension,
                ]
            }
            let response = try await HTTP.post(geminiURL("batchEmbedContents", provider), headers: headers, json: ["requests": requests])
            guard let embeddings = response["embeddings"] as? [[String: Any]], embeddings.count == encoded.count else { throw Self.malformed }
            return try embeddings.map { item throws(PoolError) in
                guard let values = item["values"] as? [Double] else { throw Self.malformed }
                return Search.normalized(values.map(Float.init))
            }
        case .voyage:
            return try await voyage(
                inputs: encoded.map { [["type": "image_base64", "image_base64": "data:image/jpeg;base64,\($0)"]] },
                inputType: "document", provider: provider, headers: headers,
            )
        }
    }

    private func voyage(inputs: [[[String: Any]]], inputType: String, provider: Provider, headers: [String: String]) async throws(PoolError) -> [[Float]] {
        let response = try await HTTP.post(
            provider.baseURL.appending(path: "multimodalembeddings"), headers: headers,
            json: ["model": spec.model, "input_type": inputType, "output_dimension": spec.dimension, "inputs": inputs.map { ["content": $0] }],
        )
        guard let data = response["data"] as? [[String: Any]], data.count == inputs.count else { throw Self.malformed }
        return try data.sorted { ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0) }.map { item throws(PoolError) in
            guard let values = item["embedding"] as? [Double] else { throw Self.malformed }
            return Search.normalized(values.map(Float.init))
        }
    }

    private func geminiURL(_ method: String, _ provider: Provider) -> URL {
        provider.baseURL.appending(path: "models/\(spec.model):\(method)")
    }

    private static var malformed: PoolError { .model(.remoteFailed("the provider's answer had no embeddings")) }
}

/// Uploads run several requests at once; the provider's rate limit, not the Mac, sets the pace.
final class RemoteImageEncoder: ImageEncoding {
    let embedder: RemoteEmbedder
    var batchSize: Int { embedder.spec.batchSize }

    init(embedder: RemoteEmbedder) {
        self.embedder = embedder
    }

    func embed(_ images: [CGImage]) async throws(PoolError) -> [[Float]?] {
        try await embedder.embed(images: images)
    }
}
