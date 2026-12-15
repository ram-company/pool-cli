import Foundation
import Synchronization

/// Answers requests to the hosts a test registers and records their bodies; requests to any other
/// host are left alone. Each suite uses its own host, so suites stay parallel.
final class HTTPStub: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
        /// The request fails as the loading system would fail it, with no response.
        var failure: URLError.Code?

        init(status: Int = 200, headers: [String: String] = [:], _ object: [String: Any]) {
            self.status = status
            self.headers = headers
            body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        }

        init(failing code: URLError.Code) {
            self.init([:])
            failure = code
        }
    }

    /// Gets the request's number at its host, from 0, and its JSON body.
    typealias Responder = @Sendable (_ index: Int, _ body: [String: Any]) -> Reply

    private struct Route {
        var responder: Responder
        var sent: [(headers: [String: String], body: Data)] = []
    }

    private static let routes = Mutex<[String: Route]>([:])
    private static let registered: Void = { URLProtocol.registerClass(HTTPStub.self) }()

    static func answer(host: String, with responder: @escaping Responder) {
        _ = registered
        routes.withLock { $0[host] = Route(responder: responder) }
    }

    static func bodies(host: String) -> [[String: Any]] {
        routes.withLock { $0[host]?.sent ?? [] }.map { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] ?? [:] }
    }

    static func headers(host: String) -> [[String: String]] {
        routes.withLock { $0[host]?.sent.map(\.headers) ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host() else { return false }
        return routes.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data = request.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
            return data
        } ?? request.httpBody ?? Data()
        let host = request.url?.host() ?? ""
        let (index, responder) = Self.routes.withLock { routes -> (Int, Responder?) in
            routes[host]?.sent.append((request.allHTTPHeaderFields ?? [:], data))
            return ((routes[host]?.sent.count ?? 1) - 1, routes[host]?.responder)
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let reply = responder?(index, body) ?? Reply(status: 500, [:])
        if let failure = reply.failure { return client?.urlProtocol(self, didFailWithError: URLError(failure)) ?? () }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        if (300..<400).contains(reply.status), let location = reply.headers["Location"].flatMap(URL.init(string:)) {
            // The loader asks the task's delegate; when it refuses, this response is the task's own.
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: location), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { }
}
