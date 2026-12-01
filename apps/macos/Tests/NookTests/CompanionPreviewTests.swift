import XCTest

/// What a session's dev server preview lets through on the computer (`CompanionPreview.swift`).
final class CompanionPreviewTests: XCTestCase {
    private func request(_ path: String, port: Int = 5173, method: String = "GET", body: Data? = nil) -> PreviewRequest {
        PreviewRequest(port: port, method: method, path: path, body: body?.base64EncodedString())
    }

    func testOnlyPathsOnTheServerItself() {
        XCTAssertEqual(PreviewPolicy.url(request("/"))?.absoluteString, "http://127.0.0.1:5173/")
        XCTAssertEqual(PreviewPolicy.url(request("/@vite/client"))?.absoluteString, "http://127.0.0.1:5173/@vite/client")
        XCTAssertEqual(PreviewPolicy.url(request("/api/x?a=1&b=%20"))?.absoluteString, "http://127.0.0.1:5173/api/x?a=1&b=%20")
        for path in ["", "api", "//evil.example/x", "http://evil.example/", "/\\evil", "/a b", "/x\r\nHost: evil"] {
            XCTAssertNil(PreviewPolicy.url(request(path)), path)
        }
    }

    func testOnlyTheSessionsPortsAndKnownMethods() {
        XCTAssertTrue(PreviewPolicy.accepts(request("/"), ports: [5173]))
        XCTAssertFalse(PreviewPolicy.accepts(request("/", port: 22), ports: [5173]))
        XCTAssertFalse(PreviewPolicy.accepts(request("/", method: "CONNECT"), ports: [5173]))
        XCTAssertTrue(PreviewPolicy.accepts(request("/", method: "post", body: Data(count: 10)), ports: [5173]))
        XCTAssertFalse(PreviewPolicy.accepts(request("/", method: "POST", body: Data(count: PreviewPolicy.maxRequestBody + 1)),
                                             ports: [5173]))
        var bad = request("/")
        bad.body = "not base64!"
        XCTAssertFalse(PreviewPolicy.accepts(bad, ports: [5173]))
    }

    func testHeadersAsIfOpenedOnTheComputer() {
        let headers = PreviewPolicy.forwardHeaders([
            "Host": "evil", "Origin": "nook-preview://localhost:5173", "Referer": "nook-preview://localhost:5173/a?b=1",
            "Connection": "upgrade", "Upgrade": "websocket", "Content-Length": "9", "Accept": "text/html", "X-Bad": "a\r\nb",
        ], port: 5173)
        XCTAssertEqual(headers["Host"], "localhost:5173")
        XCTAssertEqual(headers["Origin"], "http://localhost:5173")
        XCTAssertEqual(headers["Referer"], "http://localhost:5173/a?b=1")
        XCTAssertEqual(headers["Accept"], "text/html")
        XCTAssertNil(headers["Connection"])
        XCTAssertNil(headers["Upgrade"])
        XCTAssertNil(headers["Content-Length"])
        XCTAssertNil(headers["X-Bad"])

        let answer = PreviewPolicy.answerHeaders(["Content-Type": "text/html", "Content-Encoding": "gzip", "Content-Length": "5",
                                                  "Strict-Transport-Security": "max-age=1", "Set-Cookie": "a=1"])
        XCTAssertEqual(answer, ["Content-Type": "text/html", "Set-Cookie": "a=1"])
    }

    func testRedirectsFollowedOnlyOnTheSameServer() {
        XCTAssertTrue(PreviewPolicy.staysOnServer(URL(string: "http://localhost:5173/login"), port: 5173))
        XCTAssertTrue(PreviewPolicy.staysOnServer(URL(string: "http://127.0.0.1:5173/"), port: 5173))
        XCTAssertFalse(PreviewPolicy.staysOnServer(URL(string: "http://localhost:6379/"), port: 5173))
        XCTAssertFalse(PreviewPolicy.staysOnServer(URL(string: "https://accounts.example/"), port: 5173))
        XCTAssertFalse(PreviewPolicy.staysOnServer(URL(string: "http://192.168.1.1:5173/"), port: 5173))
    }

    func testLongAnswersGoInPieces() throws {
        let body = Data(repeating: 7, count: PreviewPolicy.maxChunkBytes * 2 + 5)
        let first = try XCTUnwrap(PreviewPolicy.piece(of: body, from: 0))
        XCTAssertEqual(first.data.count, PreviewPolicy.maxChunkBytes)
        XCTAssertTrue(first.more)
        let last = try XCTUnwrap(PreviewPolicy.piece(of: body, from: PreviewPolicy.maxChunkBytes * 2))
        XCTAssertEqual(last.data.count, 5)
        XCTAssertFalse(last.more)
        XCTAssertNil(PreviewPolicy.piece(of: body, from: body.count + 1))
        XCTAssertEqual(PreviewPolicy.piece(of: Data(), from: 0)?.more, false)
    }

    func testThePhonesAddressBar() {
        let url = PreviewAddress.url(port: 5173, path: "/a?b=1")
        XCTAssertEqual(url?.absoluteString, "nook-preview://localhost:5173/a?b=1")
        XCTAssertEqual(url.flatMap(PreviewAddress.parse)?.port, 5173)
        XCTAssertEqual(url.flatMap(PreviewAddress.parse)?.path, "/a?b=1")
        XCTAssertEqual(PreviewAddress.typed("/about", currentPort: 5173)?.absoluteString, "nook-preview://localhost:5173/about")
        XCTAssertEqual(PreviewAddress.typed("localhost:3000/x", currentPort: 5173)?.absoluteString, "nook-preview://localhost:3000/x")
        XCTAssertEqual(PreviewAddress.typed("http://127.0.0.1:3000", currentPort: 5173)?.absoluteString, "nook-preview://localhost:3000/")
        XCTAssertEqual(PreviewAddress.typed("localhost", currentPort: 5173)?.absoluteString, "nook-preview://localhost:5173/")
        XCTAssertNil(PreviewAddress.typed("example.com", currentPort: 5173))
        XCTAssertNil(PreviewAddress.typed("localhost:abc", currentPort: 5173))
        XCTAssertNil(PreviewAddress.parse(URL(string: "http://localhost:5173/")!))
    }

    /// A page's hundred requests have their own budget: they do not use up the rate of messages and approvals, and do
    /// not push those ids out of the replay log.
    func testPreviewRequestsCountApart() {
        var guardian = RequestGuard()
        let now = Date()
        for index in 0..<300 {
            let request = CompanionRequest(id: "p\(index)", sent: now.timeIntervalSince1970, op: .preview)
            XCTAssertNil(guardian.admit(request, now: now))
        }
        let send = CompanionRequest(id: "s1", sent: now.timeIntervalSince1970, op: .send)
        XCTAssertNil(guardian.admit(send, now: now))
        for index in 300..<600 {
            _ = guardian.admit(CompanionRequest(id: "p\(index)", sent: now.timeIntervalSince1970, op: .preview), now: now)
        }
        XCTAssertEqual(guardian.admit(send, now: now), .replay)
        XCTAssertEqual(guardian.admit(CompanionRequest(id: "p1", sent: now.timeIntervalSince1970, op: .preview), now: now), .replay)
        // An id used for a preview cannot come back as another op.
        XCTAssertEqual(guardian.admit(CompanionRequest(id: "p2", sent: now.timeIntervalSince1970, op: .send), now: now), .replay)
    }

    func testPreviewNeedsTheRightToOperate() {
        XCTAssertFalse(CompanionScopes.allows(.preview, granted: [.read, .approve]))
        XCTAssertTrue(CompanionScopes.allows(.preview, granted: [.operate]))
        var response = CompanionResponse(id: "x", ok: true)
        response.servers = [PreviewServerDigest(port: 5173, command: "node")]
        response.preview = PreviewAnswer(status: 200, headers: [:], total: 0, offset: 0, data: "")
        let redacted = CompanionScopes.redact(response, granted: [.read])
        XCTAssertNil(redacted.servers)
        XCTAssertNil(redacted.preview)
    }
}
