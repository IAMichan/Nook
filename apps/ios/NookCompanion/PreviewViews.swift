import SwiftUI
import WebKit

/// A session's dev server on the phone, as in a browser: the page the agent is building, with back, forward, reload and
/// an address bar at the bottom as in Safari. Every request goes sealed through the Mac, which asks the server on its own
/// loopback address (`CompanionFeature.preview`); the phone never reaches the server itself.
struct SessionPreviewView: View {
    @Environment(CompanionClient.self) private var client
    let sessionID: String
    @StateObject private var browser = PreviewBrowser()
    @State private var servers: [PreviewServerDigest]?
    @State private var failed = false
    @State private var port: Int?
    @State private var address = ""
    @FocusState private var editing: Bool

    private var server: PreviewServerDigest? { servers?.first { $0.port == port } }

    var body: some View {
        VStack(spacing: 0) {
            if port != nil {
                PreviewWebView(browser: browser)
                    .overlay(alignment: .top) {
                        if browser.loading {
                            ProgressView(value: max(0.05, browser.progress))
                                .progressViewStyle(.linear)
                                .tint(Theme.textSecondary)
                        }
                    }
                addressBar
            } else if let servers, servers.isEmpty {
                ScrollView {
                    WSEmptyState(symbol: "safari", title: String(localized: "No dev server running"),
                                 message: String(localized: "When this session starts one in its folder (npm run dev, for example), it opens here."))
                        .padding(.top, Theme.Spacing.xxxl)
                }
            } else if failed {
                ScrollView {
                    WSEmptyState(symbol: "lock", title: String(localized: "Not available"),
                                 message: String(localized: "The Mac does not share this."))
                        .padding(.top, Theme.Spacing.xxxl)
                }
            } else {
                ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                SheetTitle(title: browser.title.isEmpty ? String(localized: "Preview") : browser.title,
                           subtitle: server.map { "\($0.command) · :\($0.port)" })
            }
            if let servers, servers.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Server", selection: Binding(get: { port ?? 0 }, set: { open($0) })) {
                            ForEach(servers) { server in
                                Text(verbatim: "\(server.command) · :\(server.port)").tag(server.port)
                            }
                        }
                    } label: {
                        Image(icon: "server.rack")
                    }
                    .accessibilityLabel("Dev servers")
                }
            }
        }
        .screen()
        .onAppear { browser.attach(client: client, sessionID: sessionID) }
        .onChange(of: browser.url) { _, url in
            if !editing { address = Self.display(url) }
        }
        .task {
            // Until a server shows up the list is asked again now and then, so one that starts while you look opens.
            while !Task.isCancelled {
                let found = await client.previewServers(sessionID)
                failed = found == nil
                if let found, found != servers { servers = found }
                if port == nil, let first = found?.first { open(first.port) }
                if port != nil { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// Safari's bar: back and forward, the address to read or type in, and reload or stop.
    private var addressBar: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Button { browser.webView.goBack() } label: { barIcon("chevron.backward") }
                .disabled(!browser.canGoBack)
                .accessibilityLabel("Back")
            Button { browser.webView.goForward() } label: { barIcon("chevron.forward") }
                .disabled(!browser.canGoForward)
                .accessibilityLabel("Forward")
            TextField("Address", text: $address)
                .font(Theme.TextStyle.body)
                .foregroundStyle(Theme.paper)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .focused($editing)
                .onSubmit(go)
                .padding(.horizontal, Theme.Spacing.lg)
                .frame(height: 36)
                .background(Theme.shape(Theme.Radius.control).fill(Theme.field))
            Button {
                if browser.loading { browser.webView.stopLoading() } else { browser.webView.reload() }
            } label: {
                barIcon(browser.loading ? "xmark" : "arrow.clockwise")
            }
            .accessibilityLabel(browser.loading ? Text("Stop") : Text("Reload"))
        }
        .font(Theme.TextStyle.body)
        .foregroundStyle(Theme.paper)
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.xs)
        .background(Theme.canvas)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    /// A bar button's symbol on a 44-point square, so back, forward and reload are easy to hit with a thumb.
    private func barIcon(_ symbol: String) -> some View {
        Image(icon: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func open(_ port: Int) {
        self.port = port
        if let url = PreviewAddress.url(port: port) { browser.load(url) }
    }

    /// What the bar typed: a path, or another server of the session by its port.
    private func go() {
        guard let port, let url = PreviewAddress.typed(address, currentPort: port) else {
            address = Self.display(browser.url)
            return
        }
        if let target = PreviewAddress.parse(url)?.port, target != port { self.port = target }
        browser.load(url)
    }

    /// The address as the bar shows it: as it would read on the Mac.
    static func display(_ url: URL?) -> String {
        guard let url, let parsed = PreviewAddress.parse(url) else { return "" }
        return "localhost:\(parsed.port)" + (parsed.path == "/" ? "" : parsed.path)
    }
}

/// The preview's web view and what its bar shows of it.
@MainActor
final class PreviewBrowser: NSObject, ObservableObject {
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var loading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var title = ""
    @Published private(set) var url: URL?

    private let handler = PreviewSchemeHandler()
    private var observations: [NSKeyValueObservation] = []

    lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewAddress.scheme)
        // Nothing of a dev server's page stays on the phone after it closes.
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsBackForwardNavigationGestures = true
        view.isInspectable = true
        view.isOpaque = false
        view.backgroundColor = .clear
        observations = [
            view.observe(\.canGoBack) { [weak self] view, _ in Task { @MainActor in self?.canGoBack = view.canGoBack } },
            view.observe(\.canGoForward) { [weak self] view, _ in Task { @MainActor in self?.canGoForward = view.canGoForward } },
            view.observe(\.isLoading) { [weak self] view, _ in Task { @MainActor in self?.loading = view.isLoading } },
            view.observe(\.estimatedProgress) { [weak self] view, _ in Task { @MainActor in self?.progress = view.estimatedProgress } },
            view.observe(\.title) { [weak self] view, _ in Task { @MainActor in self?.title = view.title ?? "" } },
            view.observe(\.url) { [weak self] view, _ in Task { @MainActor in self?.url = view.url } },
        ]
        return view
    }()

    func attach(client: CompanionClient, sessionID: String) {
        handler.client = client
        handler.sessionID = sessionID
    }

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }
}

private struct PreviewWebView: UIViewRepresentable {
    let browser: PreviewBrowser

    func makeUIView(context: Context) -> WKWebView { browser.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// Answers the web view's `nook-preview://` requests through the Mac. A request the web view stops (it navigated away)
/// gets nothing more: WebKit raises on a stopped task that is still answered.
@MainActor
final class PreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    weak var client: CompanionClient?
    var sessionID = ""
    private var running: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        running.insert(id)
        let request = task.request
        Task { @MainActor in
            let result: PreviewResult
            if let client, let url = request.url, let target = PreviewAddress.parse(url) {
                let asked = PreviewRequest(port: target.port, method: request.httpMethod ?? "GET", path: target.path,
                                           headers: request.allHTTPHeaderFields, body: Self.body(of: request)?.base64EncodedString())
                result = await client.previewFetch(sessionID, asked)
            } else {
                result = .failed(.unavailable)
            }
            guard running.remove(id) != nil, let url = request.url else { return }
            switch result {
            case let .answer(status, headers, body, _):
                var fields = headers
                if !fields.keys.contains(where: { $0.lowercased() == "content-type" }) { fields["Content-Type"] = "application/octet-stream" }
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)
                    ?? HTTPURLResponse(url: url, statusCode: 502, httpVersion: "HTTP/1.1", headerFields: nil)!
                task.didReceive(response)
                task.didReceive(body)
                task.didFinish()
            case let .failed(failure):
                // The page itself shows why; a script or a picture just fails.
                let page = Self.failurePage(failure)
                let response = HTTPURLResponse(url: url, statusCode: 502, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "text/html; charset=utf-8"])!
                task.didReceive(response)
                task.didReceive(Data(page.utf8))
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.remove(ObjectIdentifier(task))
    }

    /// A request's body: as data, or read from its stream (a form post), up to what one request may carry.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body.count <= PreviewPolicy.maxRequestBody ? body : nil }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable, data.count <= PreviewPolicy.maxRequestBody {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data.count <= PreviewPolicy.maxRequestBody ? data : nil
    }

    private static func failurePage(_ failure: PreviewFailure) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        }
        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>:root{color-scheme:light dark}body{font:17px -apple-system,sans-serif;display:flex;min-height:80vh;
        align-items:center;justify-content:center;text-align:center;padding:24px;color:#888}h2{color:CanvasText;font-size:19px}</style>
        </head><body><div><h2>\(escape(failure.title))</h2><p>\(escape(failure.message))</p></div></body></html>
        """
    }
}
