import Foundation

/// A session's dev server on the phone (`CompanionFeature.preview`, `CompanionPreview.swift`): the phone's browser asks,
/// the Mac fetches from the server on its own loopback address and answers, a long answer in pieces. Only the ports a
/// process in the session's folder listens on (`DevServerScanner`), never another port or host.
extension CompanionServer {
    /// The session's dev servers that serve a page, as the Mac's browser bar lists them.
    func previewServers(_ request: CompanionRequest, app: AppModel) async -> CompanionResponse {
        guard let folder = previewFolder(request, app: app) else { return .failure(request.id, .unknownSession) }
        let servers = await PreviewPorts.shared.pages(folder: folder)
        var response = CompanionResponse(id: request.id, ok: true)
        response.servers = servers.map { PreviewServerDigest(port: $0.port, command: $0.command) }
        return response
    }

    /// One request of the phone's preview, or the next piece of a long answer.
    func preview(_ request: CompanionRequest, app: AppModel) async -> CompanionResponse {
        guard let folder = previewFolder(request, app: app) else { return .failure(request.id, .unknownSession) }
        guard let asked = request.preview else { return .failure(request.id, .badRequest) }
        // The rest of a long answer: only to the session and port it was fetched for.
        if let token = asked.token {
            guard let piece = await PreviewRests.shared.piece(token: token, offset: asked.offset ?? 0, folder: folder,
                                                              port: asked.port) else {
                return .failure(request.id, .unknownItem)
            }
            var response = CompanionResponse(id: request.id, ok: true)
            response.preview = piece
            return response
        }
        guard await PreviewPorts.shared.reachable(asked.port, folder: folder),
              PreviewPolicy.accepts(asked, ports: [asked.port]) else {
            return .failure(request.id, .notAllowedFromPhone)
        }
        guard let fetched = await PreviewFetcher.fetch(asked) else { return .failure(request.id, .failed, message: "unreachable") }
        guard fetched.body.count <= PreviewPolicy.maxBodyBytes else { return .failure(request.id, .badRequest, message: "tooLarge") }
        // The page itself, once per address: the rest of its requests would flood the audit log.
        if asked.method.uppercased() == "GET", (fetched.headers["Content-Type"] ?? "").contains("text/html") {
            audit("preview", ":\(asked.port)\(fetched.path ?? asked.path)")
        }
        var response = CompanionResponse(id: request.id, ok: true)
        response.preview = await PreviewRests.shared.first(of: fetched, folder: folder, port: asked.port)
        return response
    }

    /// The folder of a session that runs on this Mac; nil for an unknown one, or one that runs on another machine.
    private func previewFolder(_ request: CompanionRequest, app: AppModel) -> String? {
        guard let session = request.session, let folder = sessionFolder(session, app: app), !folder.isEmpty else { return nil }
        if let id = UUID(uuidString: session), app.workspace.run(id)?.isRemote == true { return nil }
        return WorkspacePathPolicy.normalize(folder)
    }
}

/// The ports of a folder's dev servers, scanned at most every few seconds: a page loads a hundred requests, and each
/// scan runs `lsof` twice.
actor PreviewPorts {
    static let shared = PreviewPorts()
    private var found: [String: (servers: [DevServer], at: Date)] = [:]
    private static let fresh: TimeInterval = 10

    /// The servers that answer as a page, for the list on the phone.
    func pages(folder: String) async -> [DevServer] {
        await DevServerProbe.pages(scan(folder: folder, force: true))
    }

    /// Whether `port` belongs to one of the folder's servers. A port the last scan did not know is looked up again once,
    /// so a server that just started answers at once.
    func reachable(_ port: Int, folder: String) async -> Bool {
        if scan(folder: folder, force: false).contains(where: { $0.port == port }) { return true }
        return scan(folder: folder, force: true).contains { $0.port == port }
    }

    private func scan(folder: String, force: Bool) -> [DevServer] {
        if !force, let hit = found[folder], Date().timeIntervalSince(hit.at) < Self.fresh { return hit.servers }
        if force, let hit = found[folder], Date().timeIntervalSince(hit.at) < 1 { return hit.servers }
        let servers = DevServerScanner.scan(folder: folder)
        found[folder] = (servers, Date())
        if found.count > 16 { found = found.filter { Date().timeIntervalSince($0.value.at) < Self.fresh } }
        return servers
    }
}

/// The server's answer, whole, before it goes out in pieces.
struct PreviewFetched: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data
    /// Where the server answered, when it redirected within itself.
    var path: String?
}

/// Asks the dev server on the loopback address. No cookies kept here: the phone's own travel along with the request, and
/// the server's go back to it. Redirects are followed only on the same server.
enum PreviewFetcher {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = PreviewPolicy.timeout
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: SameServer(), delegateQueue: nil)
    }()

    static func fetch(_ asked: PreviewRequest) async -> PreviewFetched? {
        guard let url = PreviewPolicy.url(asked) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: PreviewPolicy.timeout)
        request.httpMethod = asked.method.uppercased()
        for (name, value) in PreviewPolicy.forwardHeaders(asked.headers, port: asked.port) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body = asked.body { request.httpBody = Data(base64Encoded: body) }
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else {
            return nil
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        let final = http.url.map(PreviewPolicy.pathAndQuery)
        return PreviewFetched(status: http.statusCode, headers: PreviewPolicy.answerHeaders(headers), body: data,
                              path: final != asked.path ? final : nil)
    }

    private final class SameServer: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let port = task.originalRequest?.url?.port ?? -1
            guard PreviewPolicy.staysOnServer(request.url, port: port), let url = request.url,
                  var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                // Another host: the answer goes to the phone as the redirect it is.
                completionHandler(nil)
                return
            }
            components.host = "127.0.0.1"
            var next = request
            next.url = components.url
            completionHandler(next)
        }
    }
}

/// The rest of long answers, kept a minute for the phone to fetch piece by piece.
actor PreviewRests {
    static let shared = PreviewRests()
    private struct Rest {
        var fetched: PreviewFetched
        var folder: String
        var port: Int
        var at: Date
    }
    private var rests: [String: Rest] = [:]
    /// What all kept answers may hold together.
    private static let maxKept = 48 * 1024 * 1024

    func first(of fetched: PreviewFetched, folder: String, port: Int) -> PreviewAnswer {
        let piece = PreviewPolicy.piece(of: fetched.body, from: 0) ?? (Data(), false)
        var token: String?
        if piece.more {
            prune()
            let id = UUID().uuidString
            rests[id] = Rest(fetched: fetched, folder: folder, port: port, at: Date())
            token = id
        }
        return PreviewAnswer(status: fetched.status, headers: fetched.headers, total: fetched.body.count, offset: 0,
                             data: piece.data.base64EncodedString(), token: token, path: fetched.path)
    }

    func piece(token: String, offset: Int, folder: String, port: Int) -> PreviewAnswer? {
        guard let rest = rests[token], rest.folder == folder, rest.port == port,
              Date().timeIntervalSince(rest.at) < PreviewPolicy.keepRest,
              let piece = PreviewPolicy.piece(of: rest.fetched.body, from: offset) else { return nil }
        if !piece.more { rests[token] = nil }
        return PreviewAnswer(status: rest.fetched.status, headers: rest.fetched.headers, total: rest.fetched.body.count,
                             offset: offset, data: piece.data.base64EncodedString(), token: piece.more ? token : nil,
                             path: rest.fetched.path)
    }

    private func prune() {
        let now = Date()
        rests = rests.filter { now.timeIntervalSince($0.value.at) < PreviewPolicy.keepRest }
        var kept = rests.values.reduce(0) { $0 + $1.fetched.body.count }
        for (id, rest) in rests.sorted(by: { $0.value.at < $1.value.at }) where kept > Self.maxKept {
            rests[id] = nil
            kept -= rest.fetched.body.count
        }
    }
}
