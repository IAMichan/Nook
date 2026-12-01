import Foundation

/// A session's dev server on the phone (`CompanionFeature.preview`, `CompanionPreview.swift`): its servers, and one
/// request of the preview's browser, put together from its pieces.
extension CompanionClient {
    /// Whether this phone may open a session's dev server: the Mac offers it and lets the phone act.
    var takesPreviews: Bool { can(CompanionFeature.preview) && allows(.operate) }

    /// The session's dev servers that serve a page; nil when the Mac cannot say (unreachable, not allowed).
    func previewServers(_ sessionID: String) async -> [PreviewServerDigest]? {
        #if DEBUG
        if Self.isDemo { return [PreviewServerDigest(port: 5173, command: "vite"), PreviewServerDigest(port: 3000, command: "node")] }
        #endif
        guard takesPreviews else { return nil }
        guard let response = await reply(to: CompanionRequest(op: .servers, session: sessionID)), response.ok else { return nil }
        return response.servers ?? []
    }

    /// One request of the preview's browser: the server's whole answer, or why there is none.
    func previewFetch(_ sessionID: String, _ request: PreviewRequest) async -> PreviewResult {
        #if DEBUG
        if Self.isDemo { return Self.demoPreview(request) }
        #endif
        guard takesPreviews else { return .failed(.unavailable) }
        var asked = request
        var body = Data()
        var first: PreviewAnswer?
        // The first piece answers the request; the rest of a long answer follows with its token.
        while true {
            guard let response = await reply(to: CompanionRequest(op: .preview, session: sessionID, preview: asked)) else {
                return .failed(.offline)
            }
            guard response.ok, let answer = response.preview, let bytes = answer.bytes, answer.offset == body.count else {
                switch (response.error, response.message) {
                case (.failed?, "unreachable"): return .failed(.serverDown)
                case (.badRequest?, "tooLarge"): return .failed(.tooLarge)
                case (.notAllowedFromPhone?, _): return .failed(.notAllowed)
                case (.rateLimited?, _): return .failed(.busy)
                default: return .failed(.unavailable)
                }
            }
            body.append(bytes)
            if first == nil { first = answer }
            guard let token = answer.token, body.count < answer.total, body.count <= PreviewPolicy.maxBodyBytes else { break }
            asked = PreviewRequest(port: request.port, method: "GET", path: request.path, token: token, offset: body.count)
        }
        guard let first else { return .failed(.unavailable) }
        return .answer(status: first.status, headers: first.headers, body: body, path: first.path)
    }
}

/// What the preview's browser gets for one request.
enum PreviewResult {
    case answer(status: Int, headers: [String: String], body: Data, path: String?)
    case failed(PreviewFailure)
}

/// Why a request of the preview got no answer, as the page shows it.
enum PreviewFailure {
    case offline, serverDown, tooLarge, notAllowed, busy, unavailable

    var title: String {
        switch self {
        case .offline: return String(localized: "Your Mac cannot be reached")
        case .serverDown: return String(localized: "The server does not answer")
        case .tooLarge: return String(localized: "Too large for the phone")
        case .notAllowed: return String(localized: "Not a server of this session")
        case .busy: return String(localized: "Too many requests")
        case .unavailable: return String(localized: "Preview not available")
        }
    }

    var message: String {
        switch self {
        case .offline: return String(localized: "The preview loads once your phone reaches your Mac again.")
        case .serverDown: return String(localized: "It may have stopped or still be starting. Try again in a moment.")
        case .tooLarge: return String(localized: "This answer is larger than 16 MB. Open it on your Mac.")
        case .notAllowed: return String(localized: "Only servers started in this session's folder open on the phone.")
        case .busy: return String(localized: "The page asked for more than your Mac allows per minute. Try again in a moment.")
        case .unavailable: return String(localized: "Update Nook on your Mac, and check that this phone may operate sessions.")
        }
    }
}

#if DEBUG
extension CompanionClient {
    /// The demo's dev server (`-NookDemo`): one page with a link to a second.
    static func demoPreview(_ request: PreviewRequest) -> PreviewResult {
        let about = request.path.hasPrefix("/about")
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>\(about ? "About" : "Relay dashboard")</title>
        <style>body{font:16px -apple-system,sans-serif;margin:0;padding:24px;background:#fafafa;color:#111}
        .card{background:#fff;border-radius:12px;padding:16px;margin:12px 0;box-shadow:0 1px 3px #0001}
        a{color:#0a64d6}</style></head><body>
        <h1>\(about ? "About" : "Relay dashboard")</h1>
        <div class="card"><b>Port \(request.port)</b><br>Served by the session's dev server, through your Mac.</div>
        <div class="card">\(about ? "<a href=\"/\">Back home</a>" : "<a href=\"/about\">About this app</a>")</div>
        </body></html>
        """
        return .answer(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(html.utf8), path: nil)
    }
}
#endif
