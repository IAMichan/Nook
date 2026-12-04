import Combine
import SwiftUI
import WebKit
import Security

/// A browser in Nook's window, with one or more tabs (`BrowserPage`). You browse as usual; Nook can read the open page
/// when you ask (a read tool), and only navigates on its own after your approval (an action). It remembers the pages you
/// visit for the address bar (`BrowserHistory`), saves passwords when you say so (`BrowserPasswords`) and runs the web
/// extensions you add (`BrowserExtensions`); sign-ins stay as Settings › Browser and each project say (`BrowserProfiles`). Everything that acts on "the page" (agents, the bridge, the chat) acts on the
/// tab in view. `shared` is Nook's own browser (the chat, Agents › Browser); every agent session has one of its own
/// (`SessionBrowsers`), so one agent opening a page leaves the page of another alone.
@MainActor
final class BrowserStore: ObservableObject {
    /// Made on first use: a web view starts WebKit's own processes, so Nook only pays for them once the browser is used.
    static var shared: BrowserStore {
        if let instance { return instance }
        let made = BrowserStore()
        instance = made
        return made
    }
    private static var instance: BrowserStore?
    /// The browser if it was ever opened, without starting it.
    static var existing: BrowserStore? { instance }

    /// One tab as the side panel's tab row shows it.
    struct Tab: Identifiable, Equatable {
        let id: UUID
        let title: String
    }

    /// The open tabs, in order; there is always at least one.
    @Published private(set) var pages: [BrowserPage]
    /// The tab in view.
    @Published private(set) var page: BrowserPage
    /// The tabs with their titles, kept current for the tab row.
    @Published private(set) var tabs: [Tab] = []
    /// How many browser pages (notch, workspace window) show the web view now. While one does, a page Nook opens is
    /// already in sight and needs no popup.
    var shownInWorkbench = 0
    /// How many chats show the page in their corner now.
    var shownInChat = 0
    private var watchers: [UUID: AnyCancellable] = [:]
    /// The pages of the tabs you closed, last closed at the end, for ⌘⇧T.
    private var closedTabs: [URL] = []
    /// The session this browser belongs to; nil for Nook's own browser.
    let session: BrowserSession.Key?
    /// The site you just signed in to while this browser still asks whether to keep sign-ins (`BrowserProfiles`): the
    /// browser asks above the page until you answer.
    @Published private(set) var signInQuestion: String?
    /// A sign-in you just sent that is not saved yet: the browser asks above the page whether to save it.
    @Published private(set) var passwordQuestion: PasswordQuestion?
    /// The user name a site asked for on a page of its own before the password (`rememberUsername`), for a few minutes.
    private var pendingUsername: (site: String, name: String, at: Date)?
    /// The agent driving this browser now (opening, clicking, typing), while it does: the page glows at its edges with a
    /// way to stop it (`BrowserTakeoverOverlay`). Clears a while after its last step, or as soon as you browse yourself.
    @Published private(set) var drivenBy: String?
    /// You stopped agents driving this browser: their next step is refused until you allow them again.
    @Published private(set) var agentsStopped = false
    private var driveEnd: Task<Void, Never>?
    /// How long the glow stays after an agent's last step: long enough to cover the model thinking between two clicks.
    static let driveLinger: UInt64 = 20

    /// One website data store for all tabs of this browser: see `BrowserProfiles`.
    private let dataStore: WKWebsiteDataStore
    /// Where this browser's cookies are now, for sign-ins imported while it is open.
    var websiteDataStore: WKWebsiteDataStore { dataStore }

    init(session: BrowserSession.Key? = nil) {
        self.session = session
        dataStore = BrowserProfiles.dataStore(for: session)
        let first = BrowserPage(dataStore: dataStore)
        pages = [first]
        page = first
        first.store = self
        watch(first)
        updateTabs()
        BrowserExtensions.shared.opened(self)
    }

    /// Whether something shows this browser now: a browser page, a chat corner or (Nook's own) the popup.
    private var inView: Bool {
        shownInWorkbench > 0 || shownInChat > 0 || (session == nil && BrowserPopup.shared.isVisible)
    }

    /// Whether `page` is in sight now: the tab in view while the browser is.
    func isShowing(_ page: BrowserPage) -> Bool { page === self.page && inView }

    /// One of the places showing the browser went: with none left, its tabs may be put away after a while.
    func leftView() {
        if !inView { outOfSight() }
    }

    /// Opens an empty tab after the one in view and brings it into view.
    @discardableResult
    func newTab() -> BrowserPage {
        let made = newBackgroundTab()
        select(made.id)
        return made
    }

    /// Opens an empty tab after the one in view, leaving that one in view (an extension opening a page behind it).
    @discardableResult
    func newBackgroundTab() -> BrowserPage {
        let made = BrowserPage(dataStore: dataStore)
        made.store = self
        let index = pages.firstIndex { $0 === page }.map { $0 + 1 } ?? pages.count
        pages.insert(made, at: index)
        watch(made)
        updateTabs()
        BrowserExtensions.shared.openedTab(made)
        return made
    }

    /// Brings a tab into view; the one that was in view may be put away after a while (see `BrowserPage.outOfSight`).
    func select(_ id: UUID) {
        guard let next = pages.first(where: { $0.id == id }), next !== page else { return }
        let previous = page
        page = next
        updateTabs()
        previous.outOfSight()
        next.inSight()
        BrowserExtensions.shared.activated(next, previous: previous)
    }

    /// Closes a tab; the one next to it comes into view. The last tab stays: closing it closes the browser's panel tab.
    func close(_ id: UUID) {
        guard pages.count > 1, let index = pages.firstIndex(where: { $0.id == id }) else { return }
        let closing = pages.remove(at: index)
        if let url = closing.pageURL, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") {
            closedTabs = Array((closedTabs + [url]).suffix(20))
        }
        watchers[closing.id] = nil
        BrowserExtensions.shared.closedTab(closing)
        closing.discard()
        if closing === page {
            page = pages[min(index, pages.count - 1)]
            page.inSight()
            BrowserExtensions.shared.activated(page, previous: nil)
        }
        updateTabs()
    }

    /// Opens the tab you closed last again, with its page (⌘⇧T); false when none was closed.
    func reopenClosedTab() -> Bool {
        guard let url = closedTabs.popLast() else { return false }
        newTab().open(url)
        return true
    }

    private func watch(_ page: BrowserPage) {
        // Every change in the tab in view reaches the views watching the store; a title change in any tab reaches the tab row.
        watchers[page.id] = page.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self, weak page] in
                guard let self, let page else { return }
                if page === self.page { self.objectWillChange.send() }
                self.updateTabs()
            }
    }

    private func updateTabs() {
        let next = pages.map { Tab(id: $0.id, title: $0.title) }
        if next != tabs { tabs = next }
    }

    // MARK: The tab in view

    var address: String {
        get { page.address }
        set { page.address = newValue }
    }
    var title: String { page.title }
    var loading: Bool { page.loading }
    var canGoBack: Bool { page.canGoBack }
    var canGoForward: Bool { page.canGoForward }
    var openedBy: String? { page.openedBy }
    var lastError: String? { page.lastError }
    var certificateQuestion: CertificateQuestion? { page.certificateQuestion }
    func trustCertificate(always: Bool) { page.trustCertificate(always: always) }
    func dismissCertificateQuestion() { page.dismissCertificateQuestion() }
    var webView: WKWebView { page.webView }
    var pageURL: URL? { page.pageURL }
    var pageTitle: String { page.pageTitle }

    /// You browse yourself now, or the chat does: the page is no longer what an agent opened for its chat's corner.
    func go(_ input: String) {
        SessionBrowsers.shared.putAway(self)
        endDrive()
        page.go(input)
    }
    func open(_ url: URL) {
        SessionBrowsers.shared.putAway(self)
        page.open(url)
    }
    func load(_ url: URL, by agent: String, timeout: TimeInterval = 15) async -> String? {
        await page.load(url, by: agent, timeout: timeout)
    }
    func consoleMessages() async -> [String] { await page.consoleMessages() }
    func screenshot(maxWidth: Int = 1280) async throws -> Data { try await page.screenshot(maxWidth: maxWidth) }
    func pageText() async throws -> (title: String, url: String, text: String) { try await page.pageText() }
    func evaluate(_ script: String) async throws -> Any { try await page.evaluate(script) }
    func pickElement() async throws -> PickedElement? { try await page.pickElement() }
    func cancelPick() { page.cancelPick() }
    func clearPicks() { page.clearPicks() }
    func openInDefaultBrowser() { page.openInDefaultBrowser() }

    /// No browser page and no popup shows the browser any more: every tab may be put away after a while.
    func outOfSight() { pages.forEach { $0.outOfSight() } }

    /// The browser shows again: the tab in view comes back.
    func inSight() { page.inSight() }

    /// The session's tabs are done with: its pages go and their web views stop.
    func discard() {
        BrowserExtensions.shared.closed(self)
        pages.forEach { $0.discard() }
    }

    /// A page of this browser was signed in to: ask once whether to keep sign-ins, while nobody answered yet.
    func signedIn(to host: String) {
        guard signInQuestion == nil, BrowserProfiles.policy(for: session) == .ask else { return }
        signInQuestion = host.isEmpty ? (page.webView.url?.host ?? "") : host
    }

    // MARK: An agent driving

    /// An agent takes a step in this browser: it glows for a while from now. Refused (false) while you stopped agents.
    @discardableResult
    func agentDrives(_ agent: String) -> Bool {
        guard !agentsStopped else { return false }
        if drivenBy != agent { drivenBy = agent }
        driveEnd?.cancel()
        driveEnd = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.driveLinger * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.drivenBy = nil
        }
        return true
    }

    /// An agent only looks (a snapshot, a wait): the glow stays on if it was, but looking alone does not turn it on.
    func agentLooks(_ agent: String) {
        if drivenBy != nil { agentDrives(agent) }
    }

    /// Stop: the page stops where it is and agents may not drive this browser until you allow it again.
    func stopAgents() {
        agentsStopped = true
        endDrive()
        pages.forEach { $0.webView.stopLoading() }
    }

    /// Agents may drive this browser again.
    func allowAgents() { agentsStopped = false }

    private func endDrive() {
        driveEnd?.cancel()
        driveEnd = nil
        if drivenBy != nil { drivenBy = nil }
    }

    // MARK: Saved passwords

    /// A site asked for the user name alone; the password comes on its next page, which is when the browser asks to save.
    func rememberUsername(_ name: String, site: String) {
        guard !name.isEmpty else { return }
        pendingUsername = (site, name, Date())
    }

    /// A sign-in was sent on a page of this browser: ask whether to save it, unless it is saved like this already or
    /// the site is one you said never for. Not for a page an agent opened or while one drives: you did not type it.
    func offerPassword(site: String, username: String, password: String) {
        guard !password.isEmpty, drivenBy == nil, page.openedBy == nil else { return }
        var name = username
        if name.isEmpty, let pending = pendingUsername, pending.site == site, Date().timeIntervalSince(pending.at) < 600 {
            name = pending.name
        }
        let offer = BrowserPasswords.shared.offer(site: site, username: name, password: password)
        guard offer != .none else { return }
        passwordQuestion = PasswordQuestion(site: site, username: name, password: password, isUpdate: offer == .update)
    }

    /// Your answer: save it, never for this site, or not now (nil).
    func answerPassword(save: Bool?) {
        guard let question = passwordQuestion else { return }
        passwordQuestion = nil
        pendingUsername = nil
        switch save {
        case true?: BrowserPasswords.shared.save(site: question.site, username: question.username, password: question.password)
        case false?: BrowserPasswords.shared.never(question.site)
        case nil: break
        }
    }

    /// Your answer to the question: stored for good (Settings › Browser or the project's own row), or nil for "later",
    /// which asks again at the next sign-in.
    func answerSignIns(keep: Bool?) {
        signInQuestion = nil
        if let keep { BrowserProfiles.answer(session, keep) }
    }

    /// Shows a page you asked for (a pull request Nook made, say) in the browser of the session in view when its browser
    /// shows, otherwise in Nook's own browser: the small window beside where you are, unless a browser page is already in view.
    static func show(_ url: URL) {
        if let inPanel = SessionBrowsers.shared.shownInPanel {
            inPanel.open(url)
            return
        }
        shared.open(url)
        BrowserPopup.shared.show()
    }

    /// Apple's browser entitlement. A build signed with it gets the system's passkeys in this web view: iCloud Keychain,
    /// a phone nearby (over Bluetooth or a QR code) and security keys, like Safari. Apple grants it on request; see
    /// docs/BROWSER-PASSKEYS.md.
    static let passkeyEntitlement = "com.apple.developer.web-browser.public-key-credential"

    /// Whether this build is signed with the browser entitlement, so WebKit can handle passkeys itself.
    static var hasPasskeyEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, passkeyEntitlement as CFString, nil) else { return false }
        return (value as? Bool) == true
    }

    /// Without the entitlement passkeys cannot work here: sites like Google then ask for Bluetooth and a nearby phone
    /// and stop there. Hiding them makes such sites offer a password, a code or the phone prompt instead. Other
    /// credential requests pass through. Not on Google's sign-in pages: Google turns a page without passkey support away
    /// as an unsafe browser ("Couldn't sign you in"), so there `WebSignInAgent.googlePasskeys` handles them instead.
    static let hidePasskeys = """
    (function () {
      \(WebSignInAgent.skipOnGoogle)
      try { Object.defineProperty(window, 'PublicKeyCredential', { value: undefined, configurable: true }); } catch (e) {}
      var credentials = navigator.credentials;
      if (!credentials) { return; }
      ['get', 'create'].forEach(function (name) {
        var original = credentials[name];
        if (typeof original !== 'function') { return; }
        credentials[name] = function (options) {
          if (options && options.publicKey) {
            return Promise.reject(new DOMException('Passkeys are not available in this browser.', 'NotAllowedError'));
          }
          return original.apply(credentials, arguments);
        };
      });
    })();
    """

    // MARK: Tools

    /// Reading the open page runs right away; going somewhere is an action that waits for approval. Static, so offering
    /// the tools to the model does not start the browser.
    static var tools: [ToolSpec] {
        [
            ToolSpec(
                name: "read_nook_browser",
                description: "Reads the text of the page open in Nook's own browser (Agents › Browser), with its title and address.",
                schema: ["type": "object", "properties": [String: Any](), "required": [String]()],
                kind: .read,
                summarize: { _ in "Read Nook's browser" },
                tag: { _ in ("", .neutral) },
                run: { _ in
                    // Never opened: nothing to read, and no reason to start the browser for that.
                    guard let browser = BrowserStore.instance else { throw NookError(tr("workbench.browser.nothingOpen")) }
                    let page = try await browser.pageText()
                    return "## \(page.title)\nURL: \(page.url)\n\n\(page.text)\n\n" + ReferenceParser.line(title: page.title, url: page.url, detail: "Nook browser")
                }
            ),
            ToolSpec(
                name: "open_in_nook_browser",
                description: "Opens a web address in Nook's own browser so the user can look at it together with Nook. Only https addresses.",
                schema: ["type": "object", "properties": ["url": ["type": "string", "description": "The full https address."]], "required": ["url"]],
                kind: .action,
                summarize: { input in "Browser: open \((input["url"] as? String) ?? "")" },
                tag: { _ in ("", .neutral) },
                run: { input in
                    guard let raw = input["url"] as? String, let url = URL(string: raw), url.scheme?.lowercased() == "https" else {
                        throw NookError("Only https addresses can be opened.")
                    }
                    BrowserStore.shared.open(url)
                    // The chat stays where it is; the page shows in a small window to follow along.
                    BrowserPopup.shared.show()
                    return "Opened \(url.absoluteString) in Nook's browser"
                }
            )
        ]
    }
}

/// One tab of Nook's browser: its own web view and page.
@MainActor
final class BrowserPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    @Published var address = ""
    @Published private(set) var title = ""
    @Published private(set) var loading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    /// The agent that opened the current page through the workspace bridge; nil once you browse yourself.
    @Published private(set) var openedBy: String?
    /// Why the last page did not load, if it did not.
    @Published private(set) var lastError: String?
    /// A local server whose certificate macOS does not trust: the bar above the page asks whether to trust it. Only your
    /// click answers it (`trustCertificate`); the browser tools agents use act inside the page and cannot reach the bar.
    @Published private(set) var certificateQuestion: CertificateQuestion?
    /// When the page was last loaded again after its process crashed.
    private var lastCrashReload = Date.distantPast
    /// Counts the reloads the page asks for itself, so a dev server's reload loop stops (`BrowserReloadGuard`).
    private var reloadGuard = BrowserReloadGuard()
    let webView: WKWebView
    /// The browser this tab is in.
    weak var store: BrowserStore?
    /// The page put away while the browser was out of sight (see `outOfSight`), and its title.
    private var parked: (url: URL, title: String)?
    private var parkTask: Task<Void, Never>?
    private static let parkSeconds: UInt64 = 15 * 60

    /// The open page, also while it is put away.
    var pageURL: URL? { parked?.url ?? webView.url }
    var pageTitle: String { parked?.title ?? webView.title ?? "" }

    /// Collects console errors and warnings (and uncaught errors) of each page, so an agent checking its dev server can
    /// see what went wrong. The list lives in the page itself and starts empty on every load. Not on Google's sign-in
    /// pages, which take a replaced `console` function for an app's own browser and refuse the sign-in.
    private static let consoleCapture = """
    (function () {
      \(WebSignInAgent.skipOnGoogle)
      if (window.__nookConsole) { return; }
      var log = [];
      window.__nookConsole = log;
      function keep(level, parts) {
        try {
          var text = Array.prototype.map.call(parts, function (p) {
            if (p instanceof Error) { return p.stack || String(p); }
            if (typeof p === 'object') { try { return JSON.stringify(p); } catch (e) { return String(p); } }
            return String(p);
          }).join(' ');
          log.push(level + ': ' + text.slice(0, 2000));
          if (log.length > 100) { log.shift(); }
        } catch (e) {}
      }
      ['error', 'warn'].forEach(function (level) {
        var original = console[level];
        console[level] = function () { keep(level, arguments); return original.apply(console, arguments); };
      });
      window.addEventListener('error', function (e) {
        keep('error', [e.message + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : '')]);
      });
      window.addEventListener('unhandledrejection', function (e) { keep('error', ['Unhandled rejection: ' + e.reason]); });
    })();
    """

    init(dataStore: WKWebsiteDataStore) {
        let configuration = WKWebViewConfiguration()
        // What stays between launches is up to the store (see `BrowserProfiles`).
        configuration.websiteDataStore = dataStore
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.consoleCapture, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(
            WKUserScript(source: BrowserSignInScript.source, injectionTime: .atDocumentEnd, forMainFrameOnly: false,
                         in: .defaultClient))
        let signIns = SignInMessages()
        configuration.userContentController.add(signIns, contentWorld: .defaultClient, name: BrowserSignInScript.handlerName)
        // Saved passwords: noticed when sent, filled in when asked for (`BrowserPasswords`).
        configuration.userContentController.addUserScript(
            WKUserScript(source: BrowserPasswordScript.source, injectionTime: .atDocumentEnd, forMainFrameOnly: false,
                         in: .defaultClient))
        let passwords = PasswordMessages()
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: .defaultClient,
                                                                    name: BrowserPasswordScript.handlerName)
        BrowserExtensions.shared.configure(configuration)
        // Passkeys only where they can work: a build with Apple's browser entitlement whose passkeys macOS did not
        // refuse. On such a build macOS asks once, the first time the browser opens, whether Nook may use them.
        if BrowserPasskeys.usable {
            BrowserPasskeys.shared.ask()
        } else {
            configuration.userContentController.addUserScript(
                WKUserScript(source: BrowserStore.hidePasskeys, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        // Signing in with Google: passkeys this browser cannot use are kept out of Google's way (`WebSignInAgent`).
        configuration.userContentController.addGoogleSignInHelp()
        // Present as Safari, so sign-in pages treat it like the browser it is built on instead of refusing an unknown one.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        // A video's own full-screen button (YouTube, Vimeo) works, as in other browsers.
        configuration.preferences.isElementFullscreenEnabled = true
        // Until the browser is shown it has no size of its own; give it a laptop-sized page so agents can load and read it.
        let browserWebView = BrowserWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
        webView = browserWebView
        super.init()
        browserWebView.tabKey = { [weak self] request in self?.tabKey(request) ?? false }
        browserWebView.reloadedByNook = { [weak self] in self?.reloadGuard.reset() }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        signIns.page = self
        passwords.page = self
    }

    /// Hands the sign-in script's message to the page without the web view holding on to the page.
    private final class SignInMessages: NSObject, WKScriptMessageHandler {
        weak var page: BrowserPage?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let host = message.body as? String ?? ""
            MainActor.assumeIsolated { page?.store?.signedIn(to: host) }
        }
    }

    /// Not in sight any more (the browser went away, or another tab came into view): after `parkSeconds` the page is put away, since a page can
    /// hold hundreds of MB and keep running its scripts for no one. It comes back as soon as the browser is shown or read.
    func outOfSight() {
        parkTask?.cancel()
        parkTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.parkSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.parked == nil, self.store?.isShowing(self) != true,
                  !self.loading, let url = self.webView.url, url.scheme != "about" else { return }
            self.parked = (url, self.webView.title ?? "")
            self.webView.loadHTMLString("", baseURL: nil)
        }
    }

    /// The browser shows again: the page put away comes back.
    func inSight() {
        parkTask?.cancel()
        guard let parked else { return }
        self.parked = nil
        webView.load(URLRequest(url: parked.url))
    }

    /// Before the page is read: back from where it was put away, loaded.
    private func restoreParked() async {
        BrowserHiddenHost.keepDrawing(webView)
        if let parked {
            self.parked = nil
            let by = openedBy
            _ = await load(parked.url, by: by ?? "")
            openedBy = by
        }
        parkUnlessShown()
    }

    /// An agent can load and read a page nobody ever shows: it is put away a while after that last use, as a page that left
    /// view is (`outOfSight`). Each use starts the wait again, so a page an agent is busy with stays as it is.
    private func parkUnlessShown() {
        if store?.isShowing(self) != true { outOfSight() }
    }

    /// Opens what the user typed: an address, or otherwise a search.
    func go(_ input: String) {
        guard let url = BrowserSearchEngine.address(input, engine: .current()) else { return }
        parked = nil
        reloadGuard.reset()
        openedBy = nil
        webView.load(URLRequest(url: url))
    }

    /// Opens a page Nook's chat asked for, without waiting for it.
    func open(_ url: URL) {
        parked = nil
        reloadGuard.reset()
        openedBy = nil
        lastError = nil
        // A web page opened from Finder (Nook as the default browser): WebKit only reads files it was allowed to, here the
        // page's own folder for its pictures and styles.
        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    /// Opens a page for an agent and waits (up to `timeout`) until it has loaded. Returns the error when it failed.
    func load(_ url: URL, by agent: String, timeout: TimeInterval = 15) async -> String? {
        parked = nil
        reloadGuard.reset()
        openedBy = agent
        lastError = nil
        // Drawn while it loads, also when no place on screen shows it: a page that renders with a script needs that.
        BrowserHiddenHost.keepDrawing(webView)
        webView.load(URLRequest(url: url))
        // didStartProvisionalNavigation sets `loading`; wait for it to start, then for it to end.
        let deadline = Date().addingTimeInterval(timeout)
        var started = false
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if loading { started = true } else if started || webView.url != nil && !webView.isLoading { break }
        }
        parkUnlessShown()
        if loading { return "Still loading after \(Int(timeout)) seconds." }
        return lastError
    }

    /// Console errors and warnings the open page logged since it loaded.
    func consoleMessages() async -> [String] {
        await restoreParked()
        guard webView.url != nil,
              let result = try? await webView.evaluateJavaScript("JSON.stringify(window.__nookConsole || [])"),
              let text = result as? String, let data = text.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return list
    }

    /// The visible part of the page as JPEG, at most `maxWidth` pixels wide.
    func screenshot(maxWidth: Int = 1280) async throws -> Data {
        // Just put where it can draw: give the page a moment to draw its first frame.
        if BrowserHiddenHost.keepDrawing(webView) { try? await Task.sleep(nanoseconds: 400_000_000) }
        await restoreParked()
        guard webView.url != nil else { throw NookError(tr("workbench.browser.nothingOpen")) }
        let configuration = WKSnapshotConfiguration()
        let width = max(320, min(maxWidth, 2560))
        if webView.bounds.width > CGFloat(width) { configuration.snapshotWidth = NSNumber(value: width) }
        let image: NSImage = try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, error in
                if let image { continuation.resume(returning: image) } else {
                    continuation.resume(throwing: error ?? NookError("The browser could not take a screenshot."))
                }
            }
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else {
            throw NookError("The browser could not take a screenshot.")
        }
        return jpeg
    }

    /// The visible text of the open page (for Nook to read), with its address.
    func pageText() async throws -> (title: String, url: String, text: String) {
        await restoreParked()
        guard let url = webView.url else { throw NookError(tr("workbench.browser.nothingOpen")) }
        var text = try await visibleText()
        // A page that is still loading, rendering with a script or sending you on (a sign-in redirect) has no text yet:
        // give it a few seconds before saying it has none.
        let deadline = Date().addingTimeInterval(Self.textWaitSeconds)
        while text.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
            text = (try? await visibleText()) ?? ""
        }
        let address = webView.url ?? url
        return (webView.title ?? address.absoluteString, address.absoluteString, String(text.prefix(14_000)))
    }

    /// How long `pageText` waits for a page without text to get some.
    static let textWaitSeconds: TimeInterval = 4

    private func visibleText() async throws -> String {
        let result = try await webView.evaluateJavaScript("document.body ? document.body.innerText : ''")
        return ((result as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs an agent's script on the open page (see BridgeBrowserScript), first bringing back a page that was put away.
    func evaluate(_ script: String) async throws -> Any {
        await restoreParked()
        guard webView.url != nil else { throw NookError(tr("workbench.browser.nothingOpen")) }
        return try await webView.evaluateJavaScript(script) as Any
    }

    // MARK: Tools

    /// Waits for you to point at an element; nil when you cancel. Runs apart from the page's own scripts.
    func pickElement() async throws -> PickedElement? {
        await restoreParked()
        guard let url = webView.url else { throw NookError(tr("workbench.browser.nothingOpen")) }
        let result = try await webView.callAsyncJavaScript(BrowserPickScript.pick, contentWorld: .defaultClient)
        guard let found = result as? [String: Any], let selector = found["selector"] as? String else { return nil }
        return PickedElement(url: url.absoluteString, selector: selector, text: found["text"] as? String ?? "",
                             label: found["label"] as? String ?? "", html: found["html"] as? String ?? "")
    }

    func cancelPick() {
        webView.evaluateJavaScript(BrowserPickScript.cancel, in: nil, in: .defaultClient) { _ in }
    }

    /// Takes the marks of the selected elements off the page.
    func clearPicks() {
        webView.evaluateJavaScript(BrowserPickScript.clear, in: nil, in: .defaultClient) { _ in }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // A new load asks again if it has to; the question was about the page before.
        if certificateQuestion != nil { certificateQuestion = nil }
        refresh(loading: true)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refresh(loading: false)
        remember()
        BrowserSessionCookies.pageLoaded()
    }

    /// A page you opened yourself goes into the history the address bar suggests from; one an agent opened does not.
    private func remember() {
        guard openedBy == nil, store?.drivenBy == nil, BrowserHistory.isEnabled(), let url = webView.url else { return }
        let title = webView.title ?? ""
        BrowserHistory.shared.record(url: url, title: title)
        // Many sites set their title with a script after the page loaded.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.webView.url == url, let later = self.webView.title, later != title else { return }
            BrowserHistory.shared.updateTitle(url: url, title: later)
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        lastError = failure(error)
        refresh(loading: false)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if certificateQuestion != nil, let failing = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            certificateQuestion?.pageURL = failing
            address = failing.absoluteString
        }
        lastError = failure(error)
        refresh(loading: false)
    }

    /// Why a load failed, as an agent reads it from `load`. A certificate waiting for you says that only you can approve it.
    private func failure(_ error: Error) -> String {
        guard let question = certificateQuestion else { return error.localizedDescription }
        return error.localizedDescription + " The certificate of \(question.hostLabel) is not trusted by macOS. "
            + "Nook's browser asks the user whether to trust it; only the user can approve it there, then load the page again."
    }

    /// A server's certificate. One macOS trusts goes as usual. One it does not trust is accepted only for a local host
    /// (`LocalCertificateTrust.isLocal`) you approved for this host, port and certificate; for another local host the
    /// load fails as before and the bar above the page asks you. A public host always keeps WebKit's own answer.
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              LocalCertificateTrust.isLocal(space.host) else { return (.performDefaultHandling, nil) }
        guard !SecTrustEvaluateWithError(trust, nil), let certificate = ServerCertificate(trust) else {
            return (.performDefaultHandling, nil)
        }
        let approval = CertificateApproval(host: space.host, port: space.port, fingerprint: certificate.fingerprint)
        if CertificateTrustStore.shared.isTrusted(approval) { return (.useCredential, URLCredential(trust: trust)) }
        // One question at a time: the page's own server first, a second one (a socket on another port) after reloading.
        if certificateQuestion == nil {
            certificateQuestion = CertificateQuestion(approval: approval, certificate: certificate, pageURL: webView.url)
        }
        return (.performDefaultHandling, nil)
    }

    /// Your answer in the bar above the page: trust the certificate (for this session, or `always`) and load the page
    /// again. Nothing else calls this; no tool an agent has does.
    func trustCertificate(always: Bool) {
        guard let question = certificateQuestion else { return }
        certificateQuestion = nil
        guard CertificateTrustStore.shared.trust(question.approval, always: always) else { return }
        lastError = nil
        if let url = question.pageURL { webView.load(URLRequest(url: url)) } else { webView.reload() }
    }

    /// The tab keys on the page (`BrowserWebView`): ⌘T opens a tab with the cursor in its address bar, ⌘W closes this
    /// tab unless it is the last, ⌘⇧T opens the tab closed last.
    private func tabKey(_ request: BrowserWebView.Request) -> Bool {
        guard let store else { return false }
        switch request {
        case .newTab:
            let made = store.newTab()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: BrowserWebView.request, object: made.webView,
                                                userInfo: [BrowserWebView.requestKey: BrowserWebView.Request.focusAddress])
            }
            return true
        case .closeTab:
            guard store.pages.count > 1 else { return false }
            store.close(id)
            return true
        case .reopenTab:
            return store.reopenClosedTab()
        case .focusAddress, .find, .history, .bookmarks:
            return false
        }
    }

    /// "Not now": the page stays as it failed.
    func dismissCertificateQuestion() {
        certificateQuestion = nil
    }

    /// The tab was closed: its page goes and its web view stops.
    func discard() {
        parkTask?.cancel()
        parked = nil
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        BrowserHiddenHost.letGo(webView)
    }

    /// The page's process crashed or was ended by macOS (memory pressure): the view would stay blank, so load the page
    /// again, at most once per ten seconds so a page that crashes on load does not loop.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        guard now.timeIntervalSince(lastCrashReload) > 10 else {
            lastError = tr("ws.browser.crashed")
            refresh(loading: false)
            return
        }
        lastCrashReload = now
        if webView.url != nil { webView.reload() } else if let url = URL(string: address) { webView.load(URLRequest(url: url)) }
    }

    /// WebKit suspends a page that is out of view. A dev server's live-reload socket then drops, and when the page shows
    /// again the dev server reloads it and compiles once more (Next.js, Vite). A page on this Mac keeps running, so its
    /// updates arrive as they are made; other pages are suspended as before, and every page is put away after
    /// `parkSeconds` out of sight.
    private func keepAwakeIfLocal(_ url: URL?) {
        let local = BridgeURLPolicy.isLoopback((url?.host ?? "").lowercased())
        let policy: WKPreferences.InactiveSchedulingPolicy = local ? .none : .suspend
        let preferences = webView.configuration.preferences
        if preferences.inactiveSchedulingPolicy != policy { preferences.inactiveSchedulingPolicy = policy }
    }

    /// Only web pages open inside; mail, phone and app links go to the system, other schemes are refused. Google's
    /// sign-in pages turn this browser away as an app's own, so there it calls itself Firefox (`WebSignInAgent`).
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        if navigationAction.shouldPerformDownload { return .download }
        if navigationAction.targetFrame?.isMainFrame == true {
            // A page reloading itself over and over (a dev server's live reload gone round in circles) stops here.
            if navigationAction.navigationType == .reload, !reloadGuard.pageReloads() {
                lastError = tr("ws.browser.reloadLoop")
                refresh(loading: false)
                return .cancel
            }
            keepAwakeIfLocal(navigationAction.request.url)
        }
        // ⌘-click or a middle click on a link opens it in a tab behind this one, as in every browser.
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url, let store,
           navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == 2 {
            store.newBackgroundTab().open(url)
            return .cancel
        }
        if ["http", "https", "about", "blob", "data"].contains(scheme) {
            return webView.presentsItself(for: navigationAction, otherwise: nil) ? .cancel : .allow
        }
        if scheme == "mailto", let url = navigationAction.request.url { NSWorkspace.shared.open(url) }
        return .cancel
    }

    /// A file the browser cannot show, or one sent as an attachment, downloads (`BrowserDownloads`).
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        BrowserDownloads.policy(for: navigationResponse)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        BrowserDownloads.shared.track(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        BrowserDownloads.shared.track(download)
    }

    /// "Download Linked File" and "Download Image" in the right-click menu. WebKit only reports those downloads to this
    /// method of its private delegate protocol; without it they started and went nowhere.
    @objc(_webView:contextMenuDidCreateDownload:)
    func contextMenuDidCreate(_ webView: WKWebView, download: WKDownload) {
        BrowserDownloads.shared.track(download)
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        await BrowserPageDialogs.alert(message, frame: frame, in: webView)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await BrowserPageDialogs.confirm(message, frame: frame, in: webView)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        await BrowserPageDialogs.prompt(prompt, defaultText: defaultText, frame: frame, in: webView)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        await BrowserPageDialogs.chooseFiles(parameters, in: webView)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        await BrowserPageDialogs.media(type, origin: origin, in: webView)
    }

    /// A page that opens a window of its own (`window.open`, such as "Continue with Google") gets one, tied to this
    /// page so the sign-in can answer it (`BrowserSitePopup`); a link that asks for a new tab opens in a new tab.
    /// Without this WebKit opened nothing, and those buttons did nothing.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let asTab = (webView as? BrowserWebView)?.takeTabWindowRequest() == true
        if !asTab, BrowserSitePopup.isWindow(navigationAction, features: windowFeatures) {
            return BrowserSitePopup.open(configuration: configuration, features: windowFeatures, over: webView.window)
        }
        if let url = navigationAction.request.url, let store {
            // "Open Link in New Tab" leaves you on this page, as in Safari.
            if asTab { store.newBackgroundTab().open(url) } else { store.newTab().open(url) }
        } else if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    /// The open page in the user's own browser, for what does not work inside an app (passkeys, some sign-ins).
    func openInDefaultBrowser() {
        guard let url = webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        // While Nook is the default browser this is the browser you had before, so the page does not come back here.
        DefaultBrowser.openOutside(url)
    }

    private func refresh(loading: Bool) {
        self.loading = loading
        title = webView.title ?? ""
        if let url = webView.url?.absoluteString { address = url }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        BrowserExtensions.shared.changed(self)
    }
}

/// Hosts the browser's web view in a container without an intrinsic size, so the window's layout does not loop.
/// Holds a web view that several places can show, such as the chat corner and the side panel. A web view can only be in
/// one of them: the place shown last has it, and a place that leaves the screen hands it back to the one shown before it.
/// Without that, a place on its way out (the corner card during its closing animation) could take the web view back
/// after the new place got it, and the page would go black once the card was gone.
private final class WebViewContainer: NSView {
    let webView: WKWebView
    /// The places showing each web view, oldest first.
    private static var hosts: [ObjectIdentifier: [WeakContainer]] = [:]
    private struct WeakContainer { weak var view: WebViewContainer? }

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        // A page held at its size while a panel's line is dragged (`WebViewResize`) does not draw past the panel.
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    private var key: ObjectIdentifier { ObjectIdentifier(webView) }

    /// Shown here now: this place is the newest, so it takes the web view.
    func claim() {
        var list = (Self.hosts[key] ?? []).filter { $0.view != nil && $0.view !== self }
        list.append(WeakContainer(view: self))
        Self.hosts[key] = list
        attach()
    }

    /// Takes the web view back unless a newer place has it, also one still being put on screen.
    func reclaimIfOrphaned() {
        guard webView.superview !== self, window != nil else { return }
        if let holder = webView.superview as? WebViewContainer, holder.isNewer(than: self) { return }
        attach()
    }

    private func isNewer(than other: WebViewContainer) -> Bool {
        let list = Self.hosts[key] ?? []
        guard let mine = list.firstIndex(where: { $0.view === self }) else { return false }
        guard let theirs = list.firstIndex(where: { $0.view === other }) else { return true }
        return mine > theirs
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            // Put on screen (also a tab shown once more): this is now the place shown last.
            claim()
            return
        }
        // Off screen: the newest place still on screen gets the web view back.
        let list = (Self.hosts[key] ?? []).filter { $0.view != nil && $0.view !== self }
        Self.hosts[key] = list
        guard webView.superview === self, let next = list.last(where: { $0.view?.window != nil })?.view else { return }
        next.attach()
    }

    private func attach() {
        guard webView.superview !== self else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = bounds
        // Sized here (`resizeSubviews`), not by its mask, so it can keep its size while a panel is dragged.
        webView.autoresizingMask = []
        addSubview(webView)
    }

    /// The web view fills the place, except while a panel's line is dragged: then it keeps its size, pinned to the top
    /// left, and only the place around it changes.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard webView.superview === self else { return super.resizeSubviews(withOldSize: oldSize) }
        // The window itself being resized by hand holds the page the same way a dragged panel line does.
        if window?.inLiveResize == true { WebViewResize.hold() }
        if WebViewResize.held {
            webView.setFrameOrigin(NSPoint(x: 0, y: bounds.height - webView.frame.height))
        } else {
            fit()
        }
    }

    private func fit() {
        if webView.frame != bounds { webView.frame = bounds }
    }

    /// Every web view on screen takes the size of its place again.
    static func fitAll() {
        for list in hosts.values {
            for host in list { if let view = host.view, view.webView.superview === view { view.fit() } }
        }
    }
}

/// Keeps web pages at their size while a panel's line is dragged (`PanelDrag`), and lays them out again when the line
/// rests a moment or is let go. A web view laid out on every frame of the drag relays the whole page in WebKit's own
/// process each time, which made dragging the side panel next to the browser stutter.
@MainActor
enum WebViewResize {
    private(set) static var held = false
    private static var settle: DispatchWorkItem?
    /// How long the line rests before the pages take their new size during the drag.
    private static let restSeconds = 0.18

    /// A drag step: pages keep their size until the line rests. Resting lets go of them too, so a drag that never
    /// reports its end cannot leave them held.
    static func hold() {
        held = true
        settle?.cancel()
        let work = DispatchWorkItem { release() }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + restSeconds, execute: work)
    }

    /// The drag ended: the pages take their size.
    static func release() {
        settle?.cancel()
        settle = nil
        guard held else { return }
        held = false
        WebViewContainer.fitAll()
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = WebViewContainer(webView: webView)
        container.claim()
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        (container as? WebViewContainer)?.reclaimIfOrphaned()
    }
}

/// A browser's page: Nook's own in Agents › Browser and beside the chat, a session's own beside that session.
struct BrowserView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var store: BrowserStore
    @Environment(\.sessionContextTarget) private var session
    @State private var asking = false
    /// Finding on the page (⌘F): the bar shows while this is on (`BrowserFindBar`).
    @State private var finding = false
    @State private var findText = ""
    @State private var findRequest = BrowserFindBar.Request()
    /// Your history or bookmarks over the page (⌘Y, ⌥⌘B), until you open one or go back.
    @State private var library: BrowserLibraryView.Section?
    /// Your bookmarks, read again when one is added or removed.
    @State private var bookmarks: [BrowserBookmarks.Bookmark] = BrowserBookmarks.shared.all
    /// Selecting elements on the page: each one you click goes to the composer as a snippet until you stop.
    @State private var picking = false
    /// Outside a session the selected elements go to the chat, which holds one attachment: all of this round's under
    /// one name (`chatAttachment`), so selecting another grows it.
    @State private var chatPicks: [PickedElement] = []
    @State private var chatAttachment: String?
    /// Servers on this Mac, offered while the browser is empty.
    @State private var servers: [LocalServer] = []
    /// The pointer is on the address field, which shows its fill only then.
    @State private var addressHovering = false
    /// The pages you visited that fit what you type in the address bar.
    @StateObject private var suggestions = AddressSuggestions()
    @FocusState private var addressFocused: Bool
    @ObservedObject private var extensions = BrowserExtensions.shared
    /// Shown beside the chat: a button that puts the browser away again.
    var onClose: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            // The page's own bar: back, forward and reload together, the address, then
            // what to do with the page.
            HStack(spacing: NookTheme.Spacing.xs) {
                HStack(spacing: NookTheme.Spacing.xxs) {
                    ToolbarIconButton("chevron.left", tr("a11y.back"), enabled: store.canGoBack) { store.webView.goBack() }
                    ToolbarIconButton("chevron.right", tr("a11y.forward"), enabled: store.canGoForward) { store.webView.goForward() }
                    ToolbarIconButton(store.loading ? "xmark" : "arrow.clockwise", tr(store.loading ? "a11y.stopLoading" : "a11y.reload")) {
                        if store.loading {
                            store.webView.stopLoading()
                        } else if NSEvent.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.option) {
                            // Shift- or Option-click, as in Safari: past the cache.
                            _ = store.webView.reloadFromOrigin()
                        } else {
                            _ = store.webView.reload()
                        }
                    }
                }
                HStack(spacing: NookTheme.Spacing.xs) {
                    Image(icon: store.webView.url?.scheme == "https" ? "lock.fill" : "globe")
                        .font(NookTheme.font(9.5, .medium))
                        .foregroundStyle(NookTheme.textTertiary)
                    TextField(tr("workbench.browser.address"), text: addressText)
                        .textFieldStyle(.plain)
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.paper)
                        .focused($addressFocused)
                        .onSubmit { submitAddress() }
                        .onKeyPress(.downArrow) { moveSuggestion(1) }
                        .onKeyPress(.upArrow) { moveSuggestion(-1) }
                        .onKeyPress(.escape) {
                            guard suggestions.isOpen else { return .ignored }
                            suggestions.close()
                            return .handled
                        }
                        .onChange(of: addressFocused) { _, focused in
                            if !focused { suggestions.close() }
                        }
                    bookmarkStar
                }
                .padding(.horizontal, NookTheme.Spacing.sm)
                .frame(height: SidePanelMetrics.toolbar)
                .roundedBackground(addressHovering ? WS.subtle : .clear, radius: NookTheme.Radius.control)
                .onHover { addressHovering = $0 }
                // The pointer tool, first of what you do with the page: on, the page highlights what the pointer is on and
                // a click hands that element to the composer. It stays selected until you click it again or press Escape.
                ToolbarIconButton("cursorarrow", tr(picking ? "browser.annotate.cancel" : "browser.annotate"),
                                  enabled: store.webView.url != nil, selected: picking) { annotate() }
                BrowserExtensionButtons(store: store)
                BrowserDownloadsButton()
                // The rest of what you do with a page, in one menu instead of a row of buttons.
                BrowserMoreMenu(store: store,
                                addPage: session != nil && !asking ? { addPage() } : nil,
                                showLibrary: { library = $0 })
                ToolbarIconButton("plus.bubble", tr("workbench.browser.askHelp"), enabled: store.webView.url != nil && !asking) {
                    askAboutPage()
                }
                if let onClose {
                    SidePanelCloseButton(help: tr("embedded.close"), action: onClose)
                }
            }
            .padding(.horizontal, NookTheme.Spacing.xs)
            .frame(height: SidePanelMetrics.toolbar)
            if let agent = store.openedBy {
                HStack(spacing: NookTheme.Spacing.sm) {
                    AgentMark(agent: agent, account: nil, size: 12, ring: .clear)
                    Text(tr("bridge.browserBy", agent))
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(NookTheme.textSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, NookTheme.Spacing.lg)
                .padding(.bottom, NookTheme.Spacing.sm)
            }
            if let question = store.certificateQuestion { certificateQuestion(question) }
            if let site = store.signInQuestion { signInQuestion(site) }
            if let question = store.passwordQuestion { passwordQuestion(question) }
            if let id = storeExtensionID { addExtensionBar(id) }
            if picking { pickHint }
            if finding {
                BrowserFindBar(webView: store.webView, text: $findText, request: findRequest) { closeFind() }
            }
            // A line only above a page; the empty browser runs on into the background.
            NookDivider()
                .opacity(store.webView.url == nil && !store.loading ? 0 : 1)
            // A container of its own for each tab: a container holds one web view.
            WebViewHost(webView: store.webView)
                .id(store.page.id)
                .opacity(store.webView.url == nil && !store.loading ? 0 : 1)
                .overlay { BrowserTakeoverOverlay(store: store) }
                // The empty browser's note over the hidden page, in the middle of the tab: above it, the two split the
                // height and the note sat in the top half.
                .overlay {
                    if store.webView.url == nil && !store.loading {
                        VStack(spacing: 0) {
                            WSEmptyState(symbol: "safari", title: tr("workbench.browser.emptyTitle"),
                                         message: tr("workbench.browser.emptyMessage"), action: nil)
                            if !servers.isEmpty { serverList }
                            if !bookmarks.isEmpty { bookmarkList }
                            libraryLinks
                        }
                        // Clicks on the note stay on it, not on the hidden page under it.
                        .contentShape(Rectangle())
                    }
                }
                // Your history or bookmarks, over the page until you open one or go back to it.
                .overlay {
                    if library != nil {
                        BrowserLibraryView(store: store, section: $library)
                    }
                }
                .onChange(of: library) { _, shown in
                    if shown == nil { store.webView.window?.makeFirstResponder(store.webView) }
                }
        }
        // Over the page, under the address bar: the pages you visited that fit what you type.
        .overlay(alignment: .topLeading) {
            if suggestions.isOpen && addressFocused {
                AddressSuggestionList(model: suggestions) { open($0) }
                    .frame(maxWidth: 560)
                    .padding(.top, SidePanelMetrics.toolbar + NookTheme.Spacing.xxs)
                    .padding(.horizontal, NookTheme.Spacing.xl * 3)
            }
        }
        // What the page asks of the browser around it (`BrowserWebView.Request`): ⌘L, ⌘F, ⌘G.
        .onReceive(NotificationCenter.default.publisher(for: BrowserWebView.request)) { note in
            guard (note.object as? WKWebView) === store.webView,
                  let request = note.userInfo?[BrowserWebView.requestKey] as? BrowserWebView.Request else { return }
            switch request {
            case .focusAddress:
                // The cursor goes to the address, all of it selected so you can type over it.
                addressFocused = true
                DispatchQueue.main.async { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
            case .find(let step):
                finding = true
                findRequest = BrowserFindBar.Request(count: findRequest.count + 1, step: step)
            case .history:
                library = library == .history ? nil : .history
            case .bookmarks:
                library = library == .bookmarks ? nil : .bookmarks
            case .newTab, .closeTab, .reopenTab:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: BrowserBookmarks.changed)) { _ in
            bookmarks = BrowserBookmarks.shared.all
        }
        // Another tab: the find bar belongs to the page it searched.
        .onChange(of: store.page.id) { _, _ in finding = false }
        // In view: whatever an agent opens here is seen, also while you watch.
        .onAppear {
            store.shownInWorkbench += 1
            store.inSight()
            // The web view can only be in one place: here now, so the popup goes.
            if store.session == nil { BrowserPopup.shared.close() }
        }
        .onDisappear {
            store.shownInWorkbench = max(0, store.shownInWorkbench - 1)
            store.leftView()
        }
        // Asked once each time the browser is empty; nothing watches the ports.
        .task(id: store.webView.url == nil) {
            guard store.webView.url == nil else { return }
            let found = await LocalServers.scan()
            if found != servers { servers = found }
        }
    }

    // MARK: The address bar

    /// The address bar's text: what you type goes to the page's address and to the suggestions.
    private var addressText: Binding<String> {
        Binding(
            get: { store.address },
            set: { text in
                store.address = text
                guard addressFocused else { return }
                suggestions.update(for: text)
            })
    }

    private func moveSuggestion(_ step: Int) -> KeyPress.Result {
        guard suggestions.isOpen else { return .ignored }
        suggestions.move(step)
        return .handled
    }

    /// Enter: the suggestion lit, or else what you typed.
    private func submitAddress() {
        if let chosen = suggestions.chosen { return open(chosen) }
        suggestions.close()
        store.go(store.address)
    }

    private func open(_ suggestion: BrowserSuggestion) {
        suggestions.close()
        store.address = suggestion.url
        store.go(suggestion.url)
    }

    // MARK: Questions above the page

    /// A sign-in you just sent: save it so the browser fills it in next time, never for this site, or not now.
    private func passwordQuestion(_ question: PasswordQuestion) -> some View {
        PanelNoticeBar(title: tr(question.isUpdate ? "browser.passwords.updateQuestion" : "browser.passwords.question", question.site),
                       detail: question.username.isEmpty ? tr("browser.passwords.noUsername") : question.username,
                       symbol: "key") {
            NookNoticeActions(
                primary: NookNoticeAction(tr(question.isUpdate ? "browser.passwords.update" : "browser.passwords.save")) {
                    store.answerPassword(save: true)
                },
                secondary: NookNoticeAction(tr("browser.passwords.notNow")) { store.answerPassword(save: nil) },
                extra: question.isUpdate ? [] : [NookNoticeAction(tr("browser.passwords.never")) { store.answerPassword(save: false) }])
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.bottom, NookTheme.Spacing.sm)
    }

    /// The extension the Chrome Web Store page in view is about, when it is not in Nook yet.
    private var storeExtensionID: String? {
        guard BrowserExtensions.isSupported, let url = store.webView.url,
              let id = ChromeWebStore.extensionID(from: url.absoluteString), !extensions.has(storeID: id) else { return nil }
        return id
    }

    /// On an extension's page in the Chrome Web Store, whose own button only works in Chrome: add it to Nook instead.
    private func addExtensionBar(_ id: String) -> some View {
        let name = store.title.components(separatedBy: " - Chrome Web Store").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let busy = extensions.installing == id
        return PanelNoticeBar(title: tr("browser.extensions.storeTitle", name.isEmpty ? tr("browser.extensions.thisOne") : name),
                              detail: tr("browser.extensions.storeDetail"),
                              symbol: "puzzlepiece.extension") {
            NookNoticeActions(primary: NookNoticeAction(tr(busy ? "browser.extensions.adding" : "browser.extensions.add")) {
                guard !busy else { return }
                Task { await extensions.installFromStore(id) }
            })
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.bottom, NookTheme.Spacing.sm)
    }

    /// After the first sign-in while sign-ins are still undecided: keep them after Nook quits, or not. Settings › Browser
    /// changes the answer later.
    private func signInQuestion(_ site: String) -> some View {
        PanelNoticeBar(title: tr("browser.signIns.question"),
                       detail: tr(store.session == nil ? "browser.signIns.detail" : "browser.signIns.detailProject", site),
                       symbol: "person.badge.key") {
            NookNoticeActions(
                primary: NookNoticeAction(tr("browser.signIns.keep")) { store.answerSignIns(keep: true) },
                secondary: NookNoticeAction(tr("browser.signIns.forget")) { store.answerSignIns(keep: false) },
                extra: [NookNoticeAction(tr("browser.signIns.later")) { store.answerSignIns(keep: nil) }])
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.bottom, NookTheme.Spacing.sm)
    }

    /// A local server's certificate macOS does not trust (a dev server's own, mkcert's): trust it for this session or for
    /// good, and the page loads again. Never asked for a public site.
    private func certificateQuestion(_ question: CertificateQuestion) -> some View {
        PanelNoticeBar(title: tr("browser.cert.title", question.hostLabel),
                       detail: tr("browser.cert.detail", question.certificate.subject.isEmpty ? question.approval.host : question.certificate.subject,
                                  question.certificate.shortFingerprint),
                       symbol: "lock.trianglebadge.exclamationmark", tone: NookTheme.amber,
                       help: question.certificate.fingerprint) {
            NookNoticeActions(
                primary: NookNoticeAction(tr("browser.cert.trustSession")) { store.trustCertificate(always: false) },
                secondary: NookNoticeAction(tr("browser.cert.notNow")) { store.dismissCertificateQuestion() },
                extra: [NookNoticeAction(tr("browser.cert.trustAlways")) { store.trustCertificate(always: true) }])
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.bottom, NookTheme.Spacing.sm)
    }

    /// The servers running on this Mac: one click opens one.
    private var serverList: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            Text(tr("browser.servers.title"))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
            ForEach(servers) { server in
                Button { store.go(server.address) } label: {
                    HStack(spacing: NookTheme.Spacing.sm) {
                        Image(icon: "server.rack").font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary)
                        Text(verbatim: "localhost:\(server.port)").font(NookTheme.TextStyle.body).foregroundStyle(NookTheme.paper)
                        Spacer(minLength: NookTheme.Spacing.sm)
                        Text(verbatim: server.process).font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.textTertiary)
                    }
                    .frame(height: SidePanelMetrics.toolbar)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.nookPlain)
            }
        }
        .frame(maxWidth: 320)
        .padding(.bottom, NookTheme.Spacing.xl)
    }

    /// The star at the end of the address: filled on a page you bookmarked; on another web page only while the pointer
    /// is on the address, so the bar stays quiet.
    @ViewBuilder
    private var bookmarkStar: some View {
        if let url = store.webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            let starred = bookmarks.contains { BrowserHistory.key($0.url) == BrowserHistory.key(url.absoluteString) }
            if starred || addressHovering {
                ToolbarIconButton(starred ? "star.fill" : "star",
                                  tr(starred ? "browser.bookmarks.remove" : "browser.bookmarks.add"),
                                  height: 20, width: 20, selected: starred, symbolSize: 10) {
                    BrowserBookmarks.shared.toggle(url: url, title: store.title)
                }
            }
        }
    }

    /// Your bookmarks on an empty tab, newest first.
    private var bookmarkList: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            Text(tr("browser.bookmarks.title"))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textTertiary)
            ForEach(bookmarks.prefix(12)) { bookmark in
                Button { if let url = URL(string: bookmark.url) { store.open(url) } } label: {
                    HStack(spacing: NookTheme.Spacing.sm) {
                        SiteIcon(domain: URL(string: bookmark.url)?.host ?? "", fallback: "star",
                                 tint: NookTheme.textTertiary, size: 14)
                        Text(verbatim: bookmark.title.isEmpty ? BrowserHistory.bare(bookmark.url) : bookmark.title)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(NookTheme.paper)
                            .lineLimit(1)
                        Spacer(minLength: NookTheme.Spacing.sm)
                    }
                    .frame(height: SidePanelMetrics.toolbar)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.nookPlain)
                .contextMenu {
                    Button(role: .destructive) { BrowserBookmarks.shared.remove(url: bookmark.url) } label: {
                        Label(tr("browser.bookmarks.remove"), icon: "star.slash")
                    }
                }
            }
        }
        .frame(maxWidth: 320)
        .padding(.bottom, NookTheme.Spacing.xl)
    }

    /// The way to all your history and bookmarks from an empty tab.
    private var libraryLinks: some View {
        HStack(spacing: NookTheme.Spacing.lg) {
            NookGhostButton(title: tr("browser.history.title"), symbol: "clock", compact: true, height: 24) { library = .history }
            NookGhostButton(title: tr("browser.bookmarks.all"), symbol: "star", compact: true, height: 24) { library = .bookmarks }
        }
        .padding(.bottom, NookTheme.Spacing.xl)
    }

    /// Closes the find bar; the match stays lit no longer and the page gets the keys again.
    private func closeFind() {
        finding = false
        store.webView.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges()", completionHandler: nil)
        store.webView.window?.makeFirstResponder(store.webView)
    }

    /// The whole page for the session's agent, in its composer.
    private func addPage() {
        guard let session else { return }
        asking = true
        Task {
            defer { asking = false }
            do {
                let page = try await store.pageText()
                ComposerInbox.shared.add(SessionPrompts.page(url: page.url, title: page.title, text: page.text), to: session)
            } catch {
                ToastCenter.shared.error(error.localizedDescription)
            }
        }
    }

    /// Starts selecting, or stops when you already are. Every element you click lands in the composer as a snippet
    /// (its markup and where it sits), the session's beside it or else the chat's; Escape or the button stops.
    private func annotate() {
        guard !picking else { store.cancelPick(); return }
        picking = true
        chatPicks = []
        chatAttachment = nil
        Task {
            // A page that navigates away ends the selection with an error: that is a stop, not a failure to report.
            while let element = try? await store.pickElement() { take(element) }
            picking = false
            store.clearPicks()
            // Selected from Agents › Browser: the chat they went to opens, with the page beside it.
            if session == nil, onClose == nil, !chatPicks.isEmpty {
                if EmbeddedAppStore.shared.current == nil {
                    app.viewModel.terminalBesideChat = nil
                    app.viewModel.browserBesideChat = true
                }
                app.showChat()
            }
        }
    }

    private func take(_ element: PickedElement) {
        if let session {
            ComposerInbox.shared.add(element: element, to: session)
        } else {
            chatPicks.append(element)
            chatAttachment = app.attachPageElements(chatPicks, replacing: chatAttachment)
            ToastCenter.shared.success(tr("browser.pick.added", element.name))
        }
    }

    /// While selecting: what a click does, and how to stop.
    private var pickHint: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            Image(icon: "cursorarrow").font(NookTheme.TextStyle.detail).foregroundStyle(NookTheme.iris)
            Text(tr(session == nil ? "browser.pick.hintChat" : "browser.pick.hint"))
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: NookTheme.Spacing.sm)
            NookGhostButton(title: tr("browser.pick.done"), compact: true, height: 24) { store.cancelPick() }
        }
        .padding(.horizontal, NookTheme.Spacing.lg)
        .frame(height: SidePanelMetrics.toolbar)
    }

    /// Hands the open page to the chat as an attachment, like dropping a file.
    private func askAboutPage() {
        asking = true
        Task {
            defer { asking = false }
            do {
                let page = try await store.pageText()
                // Each page gets a chat of its own, never the end of an older conversation.
                app.chat.startNew()
                app.attachText(name: page.title, text: "URL: \(page.url)\n\n\(page.text)")
                // The page stays in sight next to the chat, unless an app is open there already.
                if EmbeddedAppStore.shared.current == nil {
                    app.viewModel.terminalBesideChat = nil
                    app.viewModel.browserBesideChat = true
                }
                app.showChat()
            } catch {
                app.viewModel.present(app.errorCard(error.localizedDescription))
            }
        }
    }
}

/// A small floating window that shows Nook's own browser when the chat or an agent opens a page while no browser page is in
/// view, so you can follow along. It does not take focus from the app you are in.
@MainActor
final class BrowserPopup: NSObject, NSWindowDelegate {
    static let shared = BrowserPopup()
    private var panel: NSPanel?
    private var frameMemory: WindowFrameMemory?

    var isVisible: Bool { panel?.isVisible == true }

    func show() {
        let store = BrowserStore.shared
        guard store.shownInWorkbench == 0 else { return }
        if let panel, panel.isVisible { return }
        store.inSight()
        // A fresh window each time: the web view may have moved to a browser page since the last one.
        let root = BrowserPopupView(store: store, expand: { [weak self] in self?.expand() })
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        NookWindowLook.adopt(panel, background: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 320, height: 220)
        panel.setContentSize(NSSize(width: 440, height: 320))
        panel.delegate = self
        let frameMemory = WindowFrameMemory(window: panel, name: "NookBrowserPopup")
        if !frameMemory.restore(), let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - panel.frame.height - 16))
        }
        self.frameMemory = frameMemory
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func close() {
        panel?.close()
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        BrowserStore.existing?.leftView()
    }

    /// The full browser: in the main window when that is in front, otherwise in the notch.
    private func expand() {
        close()
        AppModel.shared.showWorkbench(.browser)
    }
}

private struct BrowserPopupView: View {
    @ObservedObject var store: BrowserStore
    let expand: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: NookTheme.Spacing.md) {
                if let agent = store.openedBy {
                    AgentMark(agent: agent, account: nil, size: 14, ring: .clear)
                } else {
                    Image(icon: "safari")
                        .font(NookTheme.font(12, .semibold))
                        .foregroundStyle(NookTheme.textSecondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.title.isEmpty ? tr("browser.popup.title") : store.title)
                        .font(NookTheme.TextStyle.strong)
                        .lineLimit(1)
                    Text(store.address)
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if store.loading { ProgressView().controlSize(.small) }
                Button { store.openInDefaultBrowser() } label: { Image(icon: "arrow.up.forward.app") }
                    .disabled(store.webView.url == nil)
                Button(action: expand) { Image(icon: "arrow.up.left.and.arrow.down.right") }
                    .accessibilityLabel(tr("browser.popup.expand"))
            }
            .buttonStyle(.nookBorderless)
            // Room for the window's own buttons on the left.
            .padding(.leading, 64)
            .padding(.trailing, 10)
            .frame(height: 38)
            Divider()
            WebViewHost(webView: store.webView).id(store.page.id)
                .overlay { BrowserTakeoverOverlay(store: store, compact: true) }
        }
        .background(NookTheme.field)
        .ignoresSafeArea()
    }
}

/// The browsers of the agent sessions, one for each session that used one, and which of them show in the corner of their
/// session's chat (`SessionBrowserCorner`). A chat watches this object without starting a browser.
@MainActor
final class SessionBrowsers: ObservableObject {
    static let shared = SessionBrowsers()

    /// Not `@Published`: views ask for their browser while they draw, and that may make it (see `make`).
    private var stores: [BrowserSession.Key: BrowserStore] = [:]

    /// Every session's browser open now (the extensions see each as a window).
    var allStores: [BrowserStore] { Array(stores.values) }
    /// The sessions whose agent opened a page that shows in their chat's corner, until you browse yourself or put it away.
    @Published private var corners: Set<BrowserSession.Key> = []
    /// The sessions on screen, the latest last: the notch and the main window can both show one.
    private var shown: [BrowserSession] = []

    /// The browser that shows for `session`, without starting one; Nook's own when it is no session.
    func existing(_ session: BrowserSession) -> BrowserStore? {
        guard session.own != nil else { return BrowserStore.existing }
        return session.key(among: Set(stores.keys)).flatMap { stores[$0] }
    }

    /// The browser that shows for `session`, started if there is none yet: you opened it there.
    func store(_ session: BrowserSession) -> BrowserStore {
        existing(session) ?? ownStore(session)
    }

    /// The session's very own browser, also when it shows its folder's now: an agent opening a page leaves other pages alone.
    func ownStore(_ session: BrowserSession) -> BrowserStore {
        guard let key = session.own else { return .shared }
        return stores[key] ?? make(key)
    }

    private func make(_ key: BrowserSession.Key) -> BrowserStore {
        let made = BrowserStore(session: key)
        stores[key] = made
        // Later: this can run while a view draws, and a change may not be published then.
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
        return made
    }

    /// What an agent reads and drives: its session's page, or without one the page you opened in Nook's own browser.
    func existing(for caller: BridgeCaller) -> BrowserStore? {
        if let own = existing(caller.browserSession), own.pageURL != nil { return own }
        return BrowserStore.existing
    }

    /// The session was deleted: its browser goes with it.
    func discard(run: UUID) {
        let key = BrowserSession.Key.run(run)
        corners.remove(key)
        stores.removeValue(forKey: key)?.discard()
    }

    // MARK: The chat's corner

    /// The page shows in the corner of its session's chat.
    func showInCorner(_ store: BrowserStore) {
        if let key = store.session { corners.insert(key) }
    }

    /// The corner lets go of the page.
    func putAway(_ store: BrowserStore) {
        if let key = store.session, corners.contains(key) { corners.remove(key) }
    }

    /// The browser to show in the corner of `session`'s chat, if its agent opened a page.
    func corner(_ session: BrowserSession) -> BrowserStore? {
        guard let key = session.key(among: Set(stores.keys)), corners.contains(key) else { return nil }
        return stores[key]
    }

    // MARK: The session on screen

    func appeared(_ session: BrowserSession) { shown.append(session) }

    func disappeared(_ session: BrowserSession) {
        if let index = shown.lastIndex(of: session) { shown.remove(at: index) }
    }

    /// The browser for a page you open now: that of the session on screen, otherwise Nook's own.
    var inView: BrowserStore { shown.last.map(store) ?? .shared }

    /// Whether a session is on screen now (the notch or the main window).
    var sessionOnScreen: Bool { !shown.isEmpty }

    /// The browser of the session on screen, when its panel shows it.
    var shownInPanel: BrowserStore? {
        shown.last.flatMap(existing).flatMap { $0.shownInWorkbench > 0 ? $0 : nil }
    }
}

extension BridgeCaller {
    /// The session whose browser this agent uses.
    var browserSession: BrowserSession {
        switch kind {
        case .run(let id): return BrowserSession(run: id, directory: directory)
        case .external: return BrowserSession(run: nil, directory: directory)
        }
    }
}

/// The page an agent opened, small beside its own session's chat so you follow along without leaving the conversation:
/// under the docked session panel's cards when that panel shows, otherwise in the chat's bottom right corner just above
/// the composer. Only that session shows it; you can drag it anywhere over the row, drag its edges to make it larger or
/// smaller (also where it rests), expanding opens the browser tab in the side panel, and the cross puts it away until the
/// agent opens a page again.
struct SessionBrowserCorner: View {
    let runID: UUID?
    let directory: String
    /// The session shows the browser in a panel already.
    let hidden: Bool
    /// Where the card rests, in the row it floats over.
    let rest: CGRect
    /// Where it may be dragged to, in the same row.
    let area: CGRect
    let expand: () -> Void
    @ObservedObject private var browsers = SessionBrowsers.shared
    /// Where you dragged the card to, from its resting place; it keeps that while the chat is open.
    @State private var moved: CGSize = .zero
    @State private var dragStart: CGSize?
    /// How much larger (or smaller) you made the card than its resting size, by dragging an edge.
    @State private var grown: CGSize = .zero
    /// The card's place in the row when a resize began.
    @State private var resizeStart: CGRect?

    /// The smallest the card gets by dragging its edges.
    static let minSize = CGSize(width: 240, height: 160)

    /// Where the page this session's agent opened rests in the row: right under the docked session panel's cards, its right
    /// edge on theirs, as long as it fits in that column; otherwise in the conversation's bottom right corner, above the
    /// composer, narrower when the conversation is narrow.
    static func rest(conversation: CGRect, dockColumn: CGRect?, dockCards: CGRect?, row: CGSize) -> CGRect {
        let size = SessionBrowserCard.size
        if let dockColumn, let dockCards {
            let bottom = min(dockColumn.maxY, row.height) - NookTheme.Spacing.md
            let top = min(dockCards.maxY + NookTheme.Spacing.md, bottom - size.height)
            if top >= dockColumn.minY {
                return CGRect(x: max(0, dockCards.maxX - size.width), y: top, width: size.width, height: size.height)
            }
        }
        let width = min(size.width, max(240, conversation.width * 0.7))
        return CGRect(x: conversation.maxX - NookTheme.Spacing.lg - width,
                      y: conversation.maxY - NookTheme.Spacing.md - size.height,
                      width: width, height: size.height)
    }

    /// The card's size: its resting size with what you dragged its edges by, never larger than `area`.
    private var cardSize: CGSize { Self.sized(rest.size, grown: grown, area: area.size) }

    static func sized(_ rest: CGSize, grown: CGSize, area: CGSize) -> CGSize {
        func side(_ base: CGFloat, _ extra: CGFloat, _ room: CGFloat, _ least: CGFloat) -> CGFloat {
            max(min(base, least), min(max(base + extra, least), max(room, base)))
        }
        return CGSize(width: side(rest.width, grown.width, area.width, minSize.width),
                      height: side(rest.height, grown.height, area.height, minSize.height))
    }

    /// Kept inside `area`; when the card is larger than it, it keeps to the area's top left.
    private func clamped(_ size: CGSize) -> CGSize {
        let card = cardSize
        let x = rest.minX + size.width, y = rest.minY + size.height
        let clampedX = max(area.minX, min(area.maxX - card.width, x))
        let clampedY = max(area.minY, min(area.maxY - card.height, y))
        return CGSize(width: clampedX - rest.minX, height: clampedY - rest.minY)
    }

    /// Where the card goes when `edge` is dragged by `translation` from `start`: the opposite edge stays put, and the card
    /// stays at least `minSize` and inside `area`.
    static func resized(_ start: CGRect, edge: SessionBrowserEdge, by translation: CGSize, area: CGRect) -> CGRect {
        var minX = start.minX, maxX = start.maxX, minY = start.minY, maxY = start.maxY
        if edge.left { minX = max(area.minX, min(maxX - minSize.width, minX + translation.width)) }
        if edge.right { maxX = min(area.maxX, max(minX + minSize.width, maxX + translation.width)) }
        if edge.top { minY = max(area.minY, min(maxY - minSize.height, minY + translation.height)) }
        if edge.bottom { maxY = min(area.maxY, max(minY + minSize.height, maxY + translation.height)) }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func resize(_ edge: SessionBrowserEdge, _ translation: CGSize) {
        let offset = clamped(moved)
        let start = resizeStart ?? CGRect(origin: CGPoint(x: rest.minX + offset.width, y: rest.minY + offset.height),
                                          size: cardSize)
        resizeStart = start
        let frame = Self.resized(start, edge: edge, by: translation, area: area)
        grown = CGSize(width: frame.width - rest.width, height: frame.height - rest.height)
        moved = CGSize(width: frame.minX - rest.minX, height: frame.minY - rest.minY)
    }

    var body: some View {
        let store = hidden ? nil : browsers.corner(BrowserSession(run: runID, directory: directory))
        let shown = store != nil
        let offset = clamped(moved)
        let size = cardSize
        ZStack(alignment: .topLeading) {
            if let store {
                SessionBrowserCard(store: store, directory: directory, expand: expand, close: { browsers.putAway(store) },
                                   drag: { translation in
                    let start = dragStart ?? clamped(moved)
                    dragStart = start
                    moved = clamped(CGSize(width: start.width + translation.width, height: start.height + translation.height))
                }, dragEnded: { dragStart = nil })
                    .id(ObjectIdentifier(store))
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        SessionBrowserResizeEdges(resize: resize, ended: { resizeStart = nil }, reset: {
                            // Back to its resting size, its bottom right corner where it was.
                            let offset = clamped(moved)
                            moved = CGSize(width: offset.width + size.width - rest.width,
                                           height: offset.height + size.height - rest.height)
                            grown = .zero
                        })
                        .padding(-4)
                    }
                    // Clamped here too: a panel that closes takes the room the card was moved into with it.
                    .offset(x: rest.minX + offset.width, y: rest.minY + offset.height)
                    .transition(.scale(scale: 0.92, anchor: .topTrailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(NookTheme.reveal, value: shown)
    }
}

struct SessionBrowserCard: View {
    @ObservedObject var store: BrowserStore
    let directory: String
    let expand: () -> Void
    let close: () -> Void
    /// Called while the header is dragged, with how far the pointer moved since the drag began.
    let drag: (CGSize) -> Void
    let dragEnded: () -> Void

    static let size = CGSize(width: 380, height: 260)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: NookTheme.Spacing.sm) {
                if let agent = store.openedBy {
                    AgentMark(agent: agent, account: nil, size: 12, ring: .clear)
                } else {
                    Image(icon: "safari")
                        .font(NookTheme.font(11, .semibold))
                        .foregroundStyle(NookTheme.textSecondary)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(store.title.isEmpty ? tr("browser.popup.title") : store.title)
                        .font(NookTheme.TextStyle.label)
                        .foregroundStyle(NookTheme.paper)
                        .lineLimit(1)
                    Text(store.address)
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if store.loading { ProgressView().controlSize(.mini) }
                ToolbarIconButton("arrow.up.left.and.arrow.down.right", tr("browser.popup.expand"), expand)
                SidePanelCloseButton(help: tr("embedded.close"), action: close)
            }
            .padding(.leading, NookTheme.Spacing.md)
            .padding(.trailing, NookTheme.Spacing.xs)
            .frame(height: 34)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { drag($0.translation) }
                .onEnded { _ in dragEnded() })
            NookDivider()
            WebViewHost(webView: store.webView).id(store.page.id)
                .overlay { BrowserTakeoverOverlay(store: store, compact: true) }
        }
        // Its size comes from `SessionBrowserCorner`: narrower when the conversation is narrow, or what you dragged it to.
        .background(NookTheme.field)
        .roundedClip(NookTheme.Radius.panel)
        .roundedStroke(NookTheme.fieldStroke, radius: NookTheme.Radius.panel)
        .shadow(color: NookTheme.notch.opacity(0.45), radius: 14, y: 6)
        .onAppear {
            store.shownInChat += 1
            store.inSight()
            // The web view can only be in one place: here now, so the popup goes.
            if store.session == nil { BrowserPopup.shared.close() }
            WorkspaceBridge.shared.markSeen(directory, SessionTool.browser.rawValue)
        }
        .onDisappear {
            store.shownInChat = max(0, store.shownInChat - 1)
            store.leftView()
        }
    }
}

/// An edge or corner of the browser card in a chat that resizes it.
struct SessionBrowserEdge: Hashable {
    var left = false, right = false, top = false, bottom = false

    static let leading = Self(left: true), trailing = Self(right: true)
    static let topEdge = Self(top: true), bottomEdge = Self(bottom: true)
    static let topLeading = Self(left: true, top: true), topTrailing = Self(right: true, top: true)
    static let bottomLeading = Self(left: true, bottom: true), bottomTrailing = Self(right: true, bottom: true)
}

/// Thin strips along the browser card's edges and its corners: drag one to make the card larger or smaller, double-click
/// it to go back to its resting size. They straddle the card's border, clear of its header's buttons.
private struct SessionBrowserResizeEdges: View {
    let resize: (SessionBrowserEdge, CGSize) -> Void
    let ended: () -> Void
    let reset: () -> Void
    /// Half of a strip lies outside the card, so the page under its edge keeps most of its pointer.
    private let thickness: CGFloat = 8
    private let corner: CGFloat = 16

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay(alignment: .leading) {
                handle(.leading, .leading).frame(width: thickness).padding(.vertical, corner)
            }
            .overlay(alignment: .trailing) {
                handle(.trailing, .trailing).frame(width: thickness).padding(.vertical, corner)
            }
            .overlay(alignment: .top) { handle(.topEdge, .top).frame(height: thickness).padding(.horizontal, corner) }
            .overlay(alignment: .bottom) {
                handle(.bottomEdge, .bottom).frame(height: thickness).padding(.horizontal, corner)
            }
            .overlay(alignment: .topLeading) { handle(.topLeading, .topLeading).frame(width: corner, height: corner) }
            .overlay(alignment: .topTrailing) { handle(.topTrailing, .topTrailing).frame(width: corner, height: thickness) }
            .overlay(alignment: .bottomLeading) {
                handle(.bottomLeading, .bottomLeading).frame(width: corner, height: corner)
            }
            .overlay(alignment: .bottomTrailing) {
                handle(.bottomTrailing, .bottomTrailing).frame(width: corner, height: corner)
            }
    }

    private func handle(_ edge: SessionBrowserEdge, _ position: FrameResizePosition) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: position))
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { resize(edge, $0.translation) }
                .onEnded { _ in ended() })
            .onTapGesture(count: 2, perform: reset)
            .accessibilityLabel(tr("browser.popup.resize"))
    }
}

/// The tools that work alongside the agents: terminals, the browser and worktrees.
enum WorkbenchTool: String, CaseIterable, Identifiable {
    case terminals, browser, worktrees
    var id: String { rawValue }
    var title: String { tr("workbench." + rawValue) }
    var symbol: String {
        switch self {
        case .terminals: return "terminal"
        case .browser: return "safari"
        case .worktrees: return "arrow.triangle.branch"
        }
    }
}
