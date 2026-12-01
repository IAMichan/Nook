import Foundation

// A session's local dev server on the phone (`CompanionFeature.preview`): the page an agent is building, opened in the
// companion as in a browser. The phone never reaches the server itself: every request travels sealed to the computer,
// which asks the server on its own loopback address and sends the answer back, in pieces when it is large. Only the
// ports a process in the session's folder listens on are reachable (the Mac's dev server scan), never any other port or
// host, so the phone cannot use the computer to reach the rest of its network.

/// A dev server of a session's folder, as the phone lists it (`CompanionOp.servers`).
struct PreviewServerDigest: Codable, Equatable, Identifiable, Sendable {
    var port: Int
    /// The program that listens ("node", "vite", "python3"…).
    var command: String
    var id: Int { port }
}

/// One request of the preview's browser on the phone (`CompanionOp.preview`, `CompanionRequest.preview`).
struct PreviewRequest: Codable, Equatable, Sendable {
    /// One of the session's dev servers (`PreviewServerDigest.port`).
    var port: Int
    var method: String
    /// The path with its query, starting with "/".
    var path: String
    var headers: [String: String]? = nil
    /// The request's body, base64, at most `PreviewPolicy.maxRequestBody` bytes.
    var body: String? = nil
    /// The rest of a long answer: the `PreviewAnswer.token` of its first piece, and where to go on.
    var token: String? = nil
    var offset: Int? = nil
}

/// The server's answer to a `PreviewRequest`, or one piece of it (`CompanionResponse.preview`).
struct PreviewAnswer: Codable, Equatable, Sendable {
    var status: Int
    var headers: [String: String]
    /// The whole body's size, and where this piece starts.
    var total: Int
    var offset: Int
    /// This piece of the body, base64.
    var data: String
    /// Set while more pieces follow: ask for them with this token and the next offset.
    var token: String? = nil
    /// The path the server answered for when it redirected within itself (the address bar shows it).
    var path: String? = nil

    var bytes: Data? { Data(base64Encoded: data) }
    var nextOffset: Int { offset + (bytes?.count ?? 0) }
}

/// What the computer lets through, the same on every side (Mac, phone, Windows and Linux).
enum PreviewPolicy {
    /// One piece of an answer: base64 twice (in the JSON and in the sealed envelope) stays under the frame's limit.
    static let maxChunkBytes = FileChunk.maxChunkBytes
    /// The largest answer the phone gets: a dev bundle can be a few megabytes.
    static let maxBodyBytes = 16 * 1024 * 1024
    /// The largest body the phone may send (a form, a JSON call): one request frame.
    static let maxRequestBody = 96 * 1024
    /// How long the computer waits for the server.
    static let timeout: TimeInterval = 30
    /// How long the rest of a long answer waits for the phone to fetch it.
    static let keepRest: TimeInterval = 60
    /// Requests per minute a phone may send for previews: a page of a dev server loads a hundred modules or more. They
    /// count apart from every other request (`RequestGuard`).
    static let requestsPerMinute = 1200

    static let methods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    /// Headers that belong to one connection, or that the computer sets itself: never passed on in either direction.
    private static let hopByHop: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te", "trailer",
        "transfer-encoding", "upgrade", "host", "content-length",
    ]
    /// Answer headers that no longer hold once the body travelled: it arrives decoded, whole, and not over HTTPS.
    private static let droppedAnswer: Set<String> = ["content-encoding", "strict-transport-security", "alt-svc"]

    /// Whether the computer takes `request`: a known method, a path on the server itself, a body within the limit, and
    /// one of `ports` (the session's dev servers).
    static func accepts(_ request: PreviewRequest, ports: Set<Int>) -> Bool {
        guard ports.contains(request.port), (1...65535).contains(request.port) else { return false }
        guard methods.contains(request.method.uppercased()) else { return false }
        guard url(request) != nil else { return false }
        if let body = request.body {
            guard let bytes = Data(base64Encoded: body), bytes.count <= maxRequestBody else { return false }
        }
        if let offset = request.offset, offset < 0 { return false }
        return true
    }

    /// Where the computer sends `request`: always its own loopback address and the asked port. A path that would leave
    /// it (`//other.host`, a full URL, a backslash) gives nil.
    static func url(_ request: PreviewRequest) -> URL? {
        let path = request.path
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"),
              path.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }) else { return nil }
        guard let url = URL(string: "http://127.0.0.1:\(request.port)" + path),
              url.host == "127.0.0.1", url.port == request.port, url.scheme == "http" else { return nil }
        return url
    }

    /// The phone's headers as the server gets them: without the connection's own, with `Host` and `Origin` as if the
    /// page were opened on the computer (frameworks refuse a foreign origin), and the `Referer` likewise.
    static func forwardHeaders(_ headers: [String: String]?, port: Int) -> [String: String] {
        var result: [String: String] = [:]
        let origin = "http://localhost:\(port)"
        for (name, value) in headers ?? [:] {
            let lower = name.lowercased()
            // Checked by scalar: "\r\n" is one Character, which `contains("\r")` does not find.
            guard !hopByHop.contains(lower),
                  !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else { continue }
            switch lower {
            case "origin": result["Origin"] = origin
            case "referer": result["Referer"] = localReferer(value, origin: origin)
            default: result[name] = value
            }
        }
        result["Host"] = "localhost:\(port)"
        return result
    }

    /// The server's headers as the phone gets them: without the connection's own and those that no longer hold.
    static func answerHeaders(_ headers: [String: String]) -> [String: String] {
        headers.filter { name, _ in
            let lower = name.lowercased()
            return !hopByHop.contains(lower) && !droppedAnswer.contains(lower)
        }
    }

    /// Whether a redirect stays on the same server: only those are followed on the computer.
    static func staysOnServer(_ url: URL?, port: Int) -> Bool {
        guard let url, url.scheme == "http", url.port == port else { return false }
        return url.host == "127.0.0.1" || url.host == "localhost"
    }

    /// `/path?query` of an address on the server.
    static func pathAndQuery(_ url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var path = components?.percentEncodedPath ?? "/"
        if path.isEmpty { path = "/" }
        if let query = components?.percentEncodedQuery { path += "?" + query }
        return path
    }

    /// The first piece of `body` (or the piece from `offset`), and whether more follow.
    static func piece(of body: Data, from offset: Int) -> (data: Data, more: Bool)? {
        guard offset >= 0, offset <= body.count else { return nil }
        let end = min(body.count, offset + maxChunkBytes)
        return (body.subdata(in: offset..<end), end < body.count)
    }

    private static func localReferer(_ value: String, origin: String) -> String {
        guard let url = URL(string: value) else { return origin + "/" }
        return origin + pathAndQuery(url)
    }
}

/// The phone's side of a preview: the address it shows (`nook-preview://localhost:5173/path`), and an answer put
/// together from its pieces.
enum PreviewAddress {
    static let scheme = "nook-preview"

    static func url(port: Int, path: String = "/") -> URL? {
        URL(string: "\(scheme)://localhost:\(port)\(path.hasPrefix("/") ? path : "/" + path)")
    }

    /// The server's port and the path of a preview address; nil for anything else.
    static func parse(_ url: URL) -> (port: Int, path: String)? {
        guard url.scheme == scheme, let port = url.port else { return nil }
        return (port, PreviewPolicy.pathAndQuery(url))
    }

    /// What the address bar shows and takes: a path ("/about"), "localhost:3000/x", or a full `http://localhost` address
    /// of the same computer. nil for anything that is not one of its servers.
    static func typed(_ text: String, currentPort: Int) -> URL? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("/") { return url(port: currentPort, path: value) }
        for prefix in ["http://", "https://", "\(scheme)://"] where value.lowercased().hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
        }
        let hostEnd = value.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? value.endIndex
        let host = value[..<hostEnd]
        let rest = String(value[hostEnd...])
        let parts = host.split(separator: ":", maxSplits: 1)
        guard let name = parts.first?.lowercased(), ["localhost", "127.0.0.1", "0.0.0.0"].contains(name) else { return nil }
        let port = parts.count == 2 ? Int(parts[1]) : currentPort
        guard let port else { return nil }
        return url(port: port, path: rest.isEmpty ? "/" : (rest.hasPrefix("/") ? rest : "/" + rest))
    }
}
