import XCTest

/// What Nook's browser remembers: visited pages for the address bar, saved passwords, and Chrome Web Store packages.
final class BrowserMemoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Bookmarks

    func testStarringAPageTwiceRemovesItAgain() {
        let bookmarks = BrowserBookmarks(file: nil)
        let page = URL(string: "https://www.example.com/docs/")!
        XCTAssertTrue(bookmarks.toggle(url: page, title: "Docs"))
        XCTAssertTrue(bookmarks.contains(URL(string: "https://example.com/docs")!))
        XCTAssertFalse(bookmarks.toggle(url: page, title: "Docs"))
        XCTAssertTrue(bookmarks.all.isEmpty)
    }

    func testOnlyWebPagesCanBeStarred() {
        let bookmarks = BrowserBookmarks(file: nil)
        XCTAssertFalse(bookmarks.toggle(url: URL(string: "about:blank")!, title: ""))
        XCTAssertTrue(bookmarks.all.isEmpty)
    }

    func testBookmarksComeBeforeVisitedPagesWithoutDoubles() {
        let bookmarks = BrowserBookmarks(file: nil)
        bookmarks.toggle(url: URL(string: "https://github.com/apple/swift")!, title: "Swift")
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "https://github.com/")!, title: "GitHub", at: now)
        history.record(url: URL(string: "https://github.com/apple/swift")!, title: "Swift", at: now)
        let merged = BrowserBookmarks.merged(bookmarks: bookmarks.suggestions(for: "git", now: now),
                                             history: history.suggestions(for: "git", now: now), limit: 6)
        XCTAssertEqual(merged.map(\.url), ["https://github.com/apple/swift", "https://github.com/"])
        XCTAssertEqual(merged.map(\.isBookmark), [true, false])
    }

    func testFoldersHoldBookmarksAndLetThemGoWhenRemoved() {
        let bookmarks = BrowserBookmarks(file: nil)
        let page = URL(string: "https://example.com/a")!
        bookmarks.toggle(url: page, title: "A")
        let work = bookmarks.addFolder("Work")
        XCTAssertEqual(bookmarks.addFolder("Work").name, "Work 2")
        bookmarks.move(url: page.absoluteString, to: work.id)
        XCTAssertEqual(bookmarks.all.first?.folder, work.id)
        bookmarks.renameFolder(work.id, to: "Job")
        XCTAssertEqual(bookmarks.folders.map(\.name), ["Job", "Work 2"])
        XCTAssertEqual(bookmarks.all.first?.folder, work.id)
        bookmarks.removeFolder(work.id)
        XCTAssertNil(bookmarks.all.first?.folder)
        XCTAssertEqual(bookmarks.all.count, 1)
    }

    func testSubfoldersNestMoveAndReparentWhenRemoved() {
        let bookmarks = BrowserBookmarks(file: nil)
        let infaris = bookmarks.addFolder("Infaris")
        let infra = bookmarks.addFolder("Servers", in: infaris.id)
        let hosting = bookmarks.addFolder("Hosting", in: infra.id)
        let other = bookmarks.addFolder("Personal")
        // Same subfolder name is allowed under a different parent, but deduplicated among siblings.
        XCTAssertEqual(bookmarks.addFolder("Servers", in: other.id).name, "Servers")
        XCTAssertEqual(bookmarks.addFolder("Servers", in: infaris.id).name, "Servers 2")

        let page = URL(string: "https://console.hetzner.com/")!
        bookmarks.toggle(url: page, title: "Hetzner")
        bookmarks.move(url: page.absoluteString, to: hosting.id)
        XCTAssertEqual(BrowserBookmarks.displayPath(for: hosting.id, in: bookmarks.folders), "Infaris › Servers › Hosting")

        // Moving a folder into itself or a descendant is refused.
        XCTAssertFalse(BrowserBookmarks.canMoveFolder(infaris.id, to: infaris.id, in: bookmarks.folders))
        XCTAssertFalse(BrowserBookmarks.canMoveFolder(infaris.id, to: hosting.id, in: bookmarks.folders))
        bookmarks.moveFolder(infaris.id, to: hosting.id)
        XCTAssertNil(bookmarks.folders.first(where: { $0.id == infaris.id })?.parent)

        // Removing a middle folder moves its bookmarks and child folders up to its parent.
        let infraPage = URL(string: "https://dash.cloudflare.com/")!
        bookmarks.toggle(url: infraPage, title: "Cloudflare")
        bookmarks.move(url: infraPage.absoluteString, to: infra.id)
        bookmarks.removeFolder(infra.id)
        XCTAssertEqual(bookmarks.folders.first(where: { $0.id == hosting.id })?.parent, infaris.id)
        XCTAssertEqual(bookmarks.all.first(where: { $0.url == infraPage.absoluteString })?.folder, infaris.id)
        XCTAssertEqual(bookmarks.all.first(where: { $0.url == page.absoluteString })?.folder, hosting.id)

        // Moving a subfolder to another parent and back to top level works.
        bookmarks.moveFolder(hosting.id, to: other.id)
        XCTAssertEqual(bookmarks.folders.first(where: { $0.id == hosting.id })?.parent, other.id)
        bookmarks.moveFolder(hosting.id, to: nil)
        XCTAssertNil(bookmarks.folders.first(where: { $0.id == hosting.id })?.parent)
    }

    func testFoldersSurviveSaving() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = BrowserBookmarks(file: file)
        first.toggle(url: URL(string: "https://example.com/")!, title: "Example")
        let reading = first.addFolder("Reading")
        let tech = first.addFolder("Tech", in: reading.id)
        first.move(url: "https://example.com/", to: tech.id)
        let again = BrowserBookmarks(file: file)
        XCTAssertEqual(again.folders.map(\.name), ["Reading", "Tech"])
        XCTAssertEqual(again.folders.last?.parent, reading.id)
        XCTAssertEqual(again.all.map(\.folder), [tech.id])
    }

    func testLegacyStringFoldersDecodeAndNormalizeCycles() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-legacy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let legacyJSON = """
        {"bookmarks":[{"url":"https://infaris.com/","title":"Infaris","folder":"Infaris"}],"folders":["Infaris"]}
        """
        try Data(legacyJSON.utf8).write(to: file)
        let loaded = BrowserBookmarks(file: file)
        XCTAssertEqual(loaded.folders, [BrowserBookmarks.Folder(id: "Infaris", name: "Infaris", parent: nil)])
        XCTAssertEqual(loaded.all.map(\.folder), ["Infaris"])

        let cyclicFile = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-cyclic-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cyclicFile) }
        let cyclicJSON = """
        {"bookmarks":[],"folders":[{"id":"a","name":"A","parent":"b"},{"id":"b","name":"B","parent":"a"},{"id":"c","name":"C","parent":"missing"}]}
        """
        try Data(cyclicJSON.utf8).write(to: cyclicFile)
        let normalized = BrowserBookmarks(file: cyclicFile)
        XCTAssertNil(normalized.folders.first(where: { $0.id == "c" })?.parent)
        XCTAssertEqual(BrowserBookmarks.orderedFolders(from: normalized.folders).count, 3)
    }

    func testTreeRowsCountSubtreesCollapseAndSearchByFolderPath() {
        let bookmarks = BrowserBookmarks(file: nil)
        let topURL = URL(string: "https://top.example.com/")!
        let guardURL = URL(string: "https://guard.infaris.com/")!
        let hetznerURL = URL(string: "https://console.hetzner.com/")!
        bookmarks.toggle(url: hetznerURL, title: "Hetzner Console")
        bookmarks.toggle(url: guardURL, title: "Guard")
        bookmarks.toggle(url: topURL, title: "Top")
        let infaris = bookmarks.addFolder("Infaris")
        let services = bookmarks.addFolder("Eigen diensten", in: infaris.id)
        let servers = bookmarks.addFolder("Servers en infrastructuur", in: infaris.id)
        bookmarks.move(url: guardURL.absoluteString, to: services.id)
        bookmarks.move(url: hetznerURL.absoluteString, to: servers.id)

        let expanded = BrowserBookmarks.rows(bookmarks: bookmarks.all, folders: bookmarks.folders)
        XCTAssertEqual(expanded.map(\.id), [
            "bookmark:\(topURL.absoluteString)",
            "folder:\(infaris.id)",
            "folder:\(services.id)",
            "bookmark:\(guardURL.absoluteString)",
            "folder:\(servers.id)",
            "bookmark:\(hetznerURL.absoluteString)",
        ])
        if case let .folder(_, depth, count, collapsed) = expanded[1] {
            XCTAssertEqual(depth, 0)
            XCTAssertEqual(count, 2)
            XCTAssertFalse(collapsed)
        } else {
            XCTFail("Expected Infaris folder row")
        }
        if case let .bookmark(_, depth) = expanded[3] {
            XCTAssertEqual(depth, 2)
        } else {
            XCTFail("Expected nested bookmark row")
        }

        // Collapsing the parent hides its subfolders and bookmarks.
        let folded = BrowserBookmarks.rows(bookmarks: bookmarks.all, folders: bookmarks.folders, collapsed: [infaris.id])
        XCTAssertEqual(folded.map(\.id), ["bookmark:\(topURL.absoluteString)", "folder:\(infaris.id)"])

        // Searching matches folder names too and auto-expands collapsed ancestors.
        let searched = BrowserBookmarks.rows(bookmarks: bookmarks.all, folders: bookmarks.folders,
                                             query: "servers", collapsed: [infaris.id, servers.id])
        XCTAssertEqual(searched.map(\.id), [
            "folder:\(infaris.id)",
            "folder:\(servers.id)",
            "bookmark:\(hetznerURL.absoluteString)",
        ])
    }

    // MARK: History window

    func testHistoryWindowListsNewestVisitFirstAndFilters() {
        let entries = [
            BrowserHistoryEntry(url: "https://a.example.com/", title: "Old news", visits: 9, lastVisit: now.addingTimeInterval(-3600)),
            BrowserHistoryEntry(url: "https://b.example.com/", title: "Fresh news", visits: 1, lastVisit: now),
            BrowserHistoryEntry(url: "https://c.example.com/", title: "Weather", visits: 1, lastVisit: now.addingTimeInterval(-60)),
        ]
        XCTAssertEqual(BrowserHistory.recent(entries, matching: "", limit: 10).map(\.title), ["Fresh news", "Weather", "Old news"])
        XCTAssertEqual(BrowserHistory.recent(entries, matching: "news", limit: 10).map(\.title), ["Fresh news", "Old news"])
        XCTAssertEqual(BrowserHistory.recent(entries, matching: "", limit: 1).count, 1)
    }

    // MARK: Site permissions

    func testASiteAsksUntilEverythingItWantsWasAnswered() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "BrowserSitePermissionsTests-\(UUID().uuidString)"))
        let permissions = BrowserSitePermissions(defaults: defaults)
        XCTAssertNil(permissions.decision(host: "meet.example.com", kinds: [.camera]))
        permissions.remember(host: "Meet.Example.com", kinds: [.camera], allowed: true)
        XCTAssertEqual(permissions.decision(host: "meet.example.com", kinds: [.camera]), true)
        XCTAssertNil(permissions.decision(host: "meet.example.com", kinds: [.camera, .microphone]))
        permissions.remember(host: "meet.example.com", kinds: [.microphone], allowed: false)
        XCTAssertNil(permissions.decision(host: "meet.example.com", kinds: [.camera, .microphone]))
        XCTAssertEqual(permissions.entries.map(\.kind), [.camera, .microphone])
        permissions.forget(permissions.entries[0])
        XCTAssertNil(permissions.decision(host: "meet.example.com", kinds: [.camera]))
    }

    // MARK: Downloads

    func testADownloadTakesTheNextFreeName() {
        let folder = URL(fileURLWithPath: "/Users/me/Downloads")
        let taken: Set<String> = ["report.pdf", "report 2.pdf"]
        let file = BrowserDownloadName.destination(for: "report.pdf", in: folder) { taken.contains($0.lastPathComponent) }
        XCTAssertEqual(file.lastPathComponent, "report 3.pdf")
        let plain = BrowserDownloadName.destination(for: "notes", in: folder) { $0.lastPathComponent == "notes" }
        XCTAssertEqual(plain.lastPathComponent, "notes 2")
    }

    func testADownloadStaysInTheDownloadsFolder() {
        let folder = URL(fileURLWithPath: "/Users/me/Downloads")
        let file = BrowserDownloadName.destination(for: "../../etc/passwd", in: folder) { _ in false }
        XCTAssertEqual(file.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(BrowserDownloadName.destination(for: "", in: folder) { _ in false }.lastPathComponent, "download")
        XCTAssertEqual(BrowserDownloadName.destination(for: ".env", in: folder) { _ in false }.lastPathComponent, "download.env")
    }

    // MARK: History

    func testTypingFindsVisitedPagesBySiteFirst() {
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "https://github.com/")!, title: "GitHub", at: now)
        history.record(url: URL(string: "https://github.com/apple/swift")!, title: "apple/swift", at: now)
        history.record(url: URL(string: "https://docs.example.com/git-guide")!, title: "A git guide", at: now)
        let found = history.suggestions(for: "git", now: now)
        XCTAssertEqual(found.first?.url, "https://github.com/")
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found.last?.url, "https://docs.example.com/git-guide")
    }

    func testEveryWordMustMatchAddressOrTitle() {
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "https://news.example.com/a")!, title: "Weather in Utrecht", at: now)
        history.record(url: URL(string: "https://news.example.com/b")!, title: "Football results", at: now)
        XCTAssertEqual(history.suggestions(for: "news utrecht", now: now).map(\.url), ["https://news.example.com/a"])
        XCTAssertTrue(history.suggestions(for: "nothing here", now: now).isEmpty)
    }

    func testOftenAndRecentlyVisitedComeFirst() {
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "https://mail.example.com/old")!, title: "", at: now.addingTimeInterval(-90 * 86_400))
        for minute in 0..<5 {
            history.record(url: URL(string: "https://mail.example.com/new")!, title: "", at: now.addingTimeInterval(Double(minute) * 120))
        }
        XCTAssertEqual(history.suggestions(for: "mail", now: now).first?.url, "https://mail.example.com/new")
    }

    func testSamePageWithOrWithoutWwwIsOneEntry() {
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "https://www.example.com/")!, title: "Example", at: now)
        history.record(url: URL(string: "https://example.com")!, title: "Example", at: now.addingTimeInterval(3600))
        XCTAssertEqual(history.count, 1)
    }

    func testOnlyWebPagesAreRecorded() {
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "about:blank")!, title: "", at: now)
        history.record(url: URL(fileURLWithPath: "/tmp/page.html"), title: "", at: now)
        XCTAssertEqual(history.count, 0)
    }

    func testRemoveAndClear() {
        let history = BrowserHistory(file: nil)
        history.record(url: URL(string: "https://a.example.com")!, title: "", at: now)
        history.record(url: URL(string: "https://b.example.com")!, title: "", at: now)
        history.remove(url: "https://a.example.com")
        XCTAssertEqual(history.count, 1)
        history.clear()
        XCTAssertEqual(history.count, 0)
    }

    func testCompletionFinishesTheSiteYouStartedTyping() {
        let best = BrowserSuggestion(url: "https://github.com/apple/swift", title: "")
        XCTAssertEqual(BrowserHistory.completion(for: "git", best: best), "github.com")
        XCTAssertEqual(BrowserHistory.completion(for: "Git", best: best), "Github.com")
        XCTAssertNil(BrowserHistory.completion(for: "swift", best: best))
        XCTAssertNil(BrowserHistory.completion(for: "git hub", best: best))
    }

    func testHistoryIsSavedAndReadBack() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("history.json")
        let first = BrowserHistory(file: file)
        first.record(url: URL(string: "https://example.com/page")!, title: "A page", at: now)
        first.save()
        let second = BrowserHistory(file: file)
        XCTAssertEqual(second.suggestions(for: "exa", now: now).map(\.title), ["A page"])
    }

    // MARK: Passwords

    func testPasswordsBelongToHttpsSitesWithoutWww() {
        XCTAssertEqual(BrowserPasswordBook.site(scheme: "https", host: "www.Example.com"), "example.com")
        XCTAssertNil(BrowserPasswordBook.site(scheme: "http", host: "example.com"))
        XCTAssertEqual(BrowserPasswordBook.site(scheme: "http", host: "localhost"), "localhost")
        XCTAssertNil(BrowserPasswordBook.site(scheme: "https", host: ""))
    }

    func testOfferSavesNewUpdatesChangedAndSkipsKnown() {
        var book = BrowserPasswordBook()
        XCTAssertEqual(book.offer(site: "example.com", username: "me", password: "one"), .save)
        book.save(BrowserCredential(site: "example.com", username: "me", password: "one", lastUsed: now))
        XCTAssertEqual(book.offer(site: "example.com", username: "me", password: "one"), .none)
        XCTAssertEqual(book.offer(site: "example.com", username: "me", password: "two"), .update)
        XCTAssertEqual(book.offer(site: "example.com", username: "", password: "one"), .none)
        XCTAssertEqual(book.offer(site: "example.com", username: "me", password: ""), .none)
        book.never("other.com")
        XCTAssertEqual(book.offer(site: "other.com", username: "me", password: "x"), .none)
    }

    func testCredentialsForASiteLastUsedFirst() {
        var book = BrowserPasswordBook()
        book.save(BrowserCredential(site: "example.com", username: "a", password: "1", lastUsed: now))
        book.save(BrowserCredential(site: "example.com", username: "b", password: "2", lastUsed: now.addingTimeInterval(-60)))
        book.save(BrowserCredential(site: "elsewhere.com", username: "c", password: "3", lastUsed: now))
        XCTAssertEqual(book.credentials(for: "example.com").map(\.username), ["a", "b"])
        book.used("example.com\u{1F}b", at: now.addingTimeInterval(60))
        XCTAssertEqual(book.credentials(for: "example.com").first?.username, "b")
        book.remove("example.com\u{1F}b")
        XCTAssertEqual(book.credentials(for: "example.com").map(\.username), ["a"])
    }

    func testSavingASiteAllowsItAgain() {
        var book = BrowserPasswordBook()
        book.never("example.com")
        book.save(BrowserCredential(site: "example.com", username: "me", password: "1", lastUsed: now))
        XCTAssertFalse(book.isNever("example.com"))
    }

    // MARK: Chrome Web Store

    func testExtensionIDFromStoreLinks() {
        let id = "cjpalhdlnbpafiamejdnhcphjbkeiagm"
        XCTAssertEqual(ChromeWebStore.extensionID(from: "https://chromewebstore.google.com/detail/ublock-origin/\(id)"), id)
        XCTAssertEqual(ChromeWebStore.extensionID(from: "https://chromewebstore.google.com/detail/\(id)?hl=nl"), id)
        XCTAssertEqual(ChromeWebStore.extensionID(from: "chrome.google.com/webstore/detail/ublock/\(id)"), id)
        XCTAssertEqual(ChromeWebStore.extensionID(from: id.uppercased()), id)
        XCTAssertNil(ChromeWebStore.extensionID(from: "https://example.com/detail/x/\(id)"))
        XCTAssertNil(ChromeWebStore.extensionID(from: "https://chromewebstore.google.com/category/extensions"))
    }

    func testDownloadAddressAsksForTheExtension() throws {
        let url = try XCTUnwrap(ChromeWebStore.downloadURL(id: "cjpalhdlnbpafiamejdnhcphjbkeiagm"))
        XCTAssertEqual(url.host, "clients2.google.com")
        XCTAssertTrue(url.absoluteString.contains("cjpalhdlnbpafiamejdnhcphjbkeiagm"))
    }

    func testZipComesOutOfCrx3AndCrx2() throws {
        let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 1, 2, 3]
        let magic: [UInt8] = Array("Cr24".utf8)
        // Spelled out piece by piece: one long chain of `+` takes older compilers too long to type-check.
        var crx3: [UInt8] = magic
        crx3 += Self.littleEndian(3)
        crx3 += Self.littleEndian(5)
        crx3 += [9, 9, 9, 9, 9]
        crx3 += zip
        XCTAssertEqual(try ChromeWebStore.zip(fromPackage: Data(crx3)), Data(zip))
        var crx2: [UInt8] = magic
        crx2 += Self.littleEndian(2)
        crx2 += Self.littleEndian(2)
        crx2 += Self.littleEndian(3)
        crx2 += [7, 7, 8, 8, 8]
        crx2 += zip
        XCTAssertEqual(try ChromeWebStore.zip(fromPackage: Data(crx2)), Data(zip))
        XCTAssertEqual(try ChromeWebStore.zip(fromPackage: Data(zip)), Data(zip))
        XCTAssertThrowsError(try ChromeWebStore.zip(fromPackage: Data("hello".utf8)))
        var truncated: [UInt8] = magic
        truncated += Self.littleEndian(3)
        truncated += Self.littleEndian(500)
        truncated += zip
        XCTAssertThrowsError(try ChromeWebStore.zip(fromPackage: Data(truncated)))
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]
    }
}
