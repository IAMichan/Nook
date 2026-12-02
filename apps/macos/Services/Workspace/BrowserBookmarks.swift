import Foundation

/// The pages you starred in Nook's browser: the star in the address bar adds or removes the page, an empty tab and the
/// bookmarks menu list them, and they come first under the address bar when they fit what you type. A bookmark sits at
/// the top or in one of your folders, which can be nested (⌥⌘B arranges them). Newest first. Foundation only, so tests
/// can use it.
final class BrowserBookmarks: @unchecked Sendable {
    struct Bookmark: Codable, Equatable, Identifiable, Sendable {
        var url: String
        var title: String
        /// The folder id it is in; nil at the top.
        var folder: String?
        var id: String { url }
    }

    /// A bookmark folder: at the top (`parent == nil`) or inside another folder. Plain string entries from older
    /// libraries decode as top-level folders whose `id` is their name so existing bookmarks keep matching.
    struct Folder: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        /// The parent folder's id; nil at the top.
        var parent: String?

        init(id: String = UUID().uuidString, name: String, parent: String? = nil) {
            self.id = id
            self.name = name
            self.parent = parent
        }

        private enum CodingKeys: String, CodingKey { case id, name, parent }

        init(from decoder: Decoder) throws {
            if let legacy = try? decoder.singleValueContainer().decode(String.self) {
                id = legacy
                name = legacy
                parent = nil
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            parent = try container.decodeIfPresent(String.self, forKey: .parent)
        }
    }

    /// One row in a flattened bookmark tree: either a folder header or a bookmark at its nesting depth.
    enum TreeRow: Equatable, Identifiable, Sendable {
        case folder(Folder, depth: Int, count: Int, collapsed: Bool)
        case bookmark(Bookmark, depth: Int)

        var id: String {
            switch self {
            case let .folder(folder, _, _, _): "folder:\(folder.id)"
            case let .bookmark(bookmark, _): "bookmark:\(bookmark.id)"
            }
        }
    }

    /// What is saved: the bookmarks, and the folders in your order (also empty ones).
    private struct Library: Codable {
        var bookmarks: [Bookmark] = []
        var folders: [Folder] = []
    }

    static let shared = BrowserBookmarks(file: NookPaths.supportDirectory.appendingPathComponent("browser-bookmarks.json"))
    /// Posted on the main queue after a bookmark was added or removed, so the star and the empty tab update.
    static let changed = Notification.Name("BrowserBookmarks.changed")

    private let file: URL?
    private let lock = NSLock()
    private var items: [Bookmark] = []
    private var folderItems: [Folder] = []
    private var loaded = false

    /// `file` nil keeps everything in memory (tests).
    init(file: URL?) {
        self.file = file
    }

    /// Every bookmark, newest first.
    var all: [Bookmark] {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return items
    }

    /// Your folders, in your order.
    var folders: [Folder] {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return folderItems
    }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        let key = BrowserHistory.key(url.absoluteString)
        return all.contains { BrowserHistory.key($0.url) == key }
    }

    /// Adds the page, or removes it when it is already there; true when it is a bookmark afterwards.
    @discardableResult
    func toggle(url: URL, title: String) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return false }
        let key = BrowserHistory.key(url.absoluteString)
        lock.lock()
        loadIfNeeded()
        let had = items.contains { BrowserHistory.key($0.url) == key }
        if had {
            items.removeAll { BrowserHistory.key($0.url) == key }
        } else {
            items.insert(Bookmark(url: url.absoluteString, title: title), at: 0)
        }
        lock.unlock()
        saveAndAnnounce()
        return !had
    }

    func remove(url: String) {
        let key = BrowserHistory.key(url)
        lock.lock()
        loadIfNeeded()
        items.removeAll { BrowserHistory.key($0.url) == key }
        lock.unlock()
        saveAndAnnounce()
    }

    /// Gives a bookmark another name; an empty name shows its address instead.
    func rename(url: String, to title: String) {
        change { library in
            let key = BrowserHistory.key(url)
            for index in library.items.indices where BrowserHistory.key(library.items[index].url) == key {
                library.items[index].title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    /// Puts a bookmark in a folder (by id), or at the top for nil.
    func move(url: String, to folder: String?) {
        change { library in
            if let folder, !library.folders.contains(where: { $0.id == folder }) { return }
            let key = BrowserHistory.key(url)
            for index in library.items.indices where BrowserHistory.key(library.items[index].url) == key {
                library.items[index].folder = folder
            }
        }
    }

    /// Adds a folder (optionally inside `parent`) under a name not taken among its siblings ("Work", "Work 2", …).
    @discardableResult
    func addFolder(_ name: String, in parent: String? = nil) -> Folder {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = wanted.isEmpty ? tr("browser.bookmarks.folder") : wanted
        var made = Folder(name: baseName)
        change { library in
            let validParent = parent.flatMap { id in library.folders.contains(where: { $0.id == id }) ? id : nil }
            let taken = library.folders.filter { $0.parent == validParent }.map(\.name)
            let free = Self.freeName(baseName, taken: taken)
            made = Folder(name: free, parent: validParent)
            library.folders.append(made)
        }
        return made
    }

    /// Gives a folder another name; its bookmarks and subfolders stay inside it. A sibling name already taken gets a number.
    func renameFolder(_ id: String, to name: String) {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return }
        change { library in
            guard let index = library.folders.firstIndex(where: { $0.id == id }) else { return }
            let current = library.folders[index]
            guard wanted != current.name else { return }
            let taken = library.folders.filter { $0.parent == current.parent && $0.id != id }.map(\.name)
            library.folders[index].name = Self.freeName(wanted, taken: taken)
        }
    }

    /// Moves a folder under another folder (or to the top for nil), refusing to place it inside itself or a descendant.
    func moveFolder(_ id: String, to parent: String?) {
        change { library in
            guard Self.canMoveFolder(id, to: parent, in: library.folders),
                  let index = library.folders.firstIndex(where: { $0.id == id }) else { return }
            let taken = library.folders.filter { $0.parent == parent && $0.id != id }.map(\.name)
            library.folders[index].parent = parent
            library.folders[index].name = Self.freeName(library.folders[index].name, taken: taken)
        }
    }

    /// Removes a folder; its bookmarks and subfolders move up to its parent (or to the top for a top-level folder).
    func removeFolder(_ id: String) {
        change { library in
            guard let index = library.folders.firstIndex(where: { $0.id == id }) else { return }
            let targetParent = library.folders[index].parent
            library.folders.remove(at: index)
            for item in library.items.indices where library.items[item].folder == id {
                library.items[item].folder = targetParent
            }
            for child in library.folders.indices where library.folders[child].parent == id {
                let taken = library.folders.enumerated()
                    .filter { $0.offset != child && $0.element.parent == targetParent }
                    .map(\.element.name)
                library.folders[child].parent = targetParent
                library.folders[child].name = Self.freeName(library.folders[child].name, taken: taken)
            }
        }
    }

    /// `name`, or `name 2`, `name 3`, … when it is taken.
    static func freeName(_ name: String, taken: [String]) -> String {
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }

    /// True when `folderId` is `ancestorId` itself or sits anywhere inside it.
    static func isSameOrDescendant(_ folderId: String, of ancestorId: String, in folders: [Folder]) -> Bool {
        let byId = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var current: String? = folderId
        var seen: Set<String> = []
        while let id = current, seen.insert(id).inserted {
            if id == ancestorId { return true }
            current = byId[id]?.parent
        }
        return false
    }

    /// Whether `id` can move under `parent` (not already there, target exists if non-nil, and no cycle).
    static func canMoveFolder(_ id: String, to parent: String?, in folders: [Folder]) -> Bool {
        guard let folder = folders.first(where: { $0.id == id }), folder.parent != parent else { return false }
        if let parent {
            guard folders.contains(where: { $0.id == parent }),
                  !isSameOrDescendant(parent, of: id, in: folders) else { return false }
        }
        return true
    }

    /// All folders in depth-first tree order with their nesting depth (0 at the top).
    static func orderedFolders(from folders: [Folder]) -> [(folder: Folder, depth: Int)] {
        let byId = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [String?: [Folder]] = [:]
        for folder in folders {
            let parentKey = folder.parent.flatMap { byId[$0] != nil ? $0 : nil }
            children[parentKey, default: []].append(folder)
        }
        var result: [(Folder, Int)] = []
        var visited: Set<String> = []
        func walk(_ parent: String?, depth: Int) {
            for folder in children[parent] ?? [] where visited.insert(folder.id).inserted {
                result.append((folder, depth))
                walk(folder.id, depth: depth + 1)
            }
        }
        walk(nil, depth: 0)
        return result
    }

    /// Breadcrumb name for a folder, e.g. `"Infaris › Eigen diensten"`.
    static func displayPath(for folderId: String, in folders: [Folder]) -> String {
        let byId = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return displayPath(for: folderId, byId: byId)
    }

    private static func displayPath(for folderId: String, byId: [String: Folder]) -> String {
        var parts: [String] = []
        var current: String? = folderId
        var seen: Set<String> = []
        while let id = current, seen.insert(id).inserted, let folder = byId[id] {
            parts.append(folder.name)
            current = folder.parent
        }
        return parts.reversed().joined(separator: " › ")
    }

    /// Flattens the visible bookmark tree for display: top-level bookmarks first, then folders with their direct
    /// bookmarks and nested subfolders. While searching (`query` non-empty), matching checks title, address, and folder
    /// path, empty folders hide, and matching folders expand automatically.
    static func rows(bookmarks: [Bookmark], folders: [Folder], query: String = "", collapsed: Set<String> = []) -> [TreeRow] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let byId = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let matched: [Bookmark]
        if words.isEmpty {
            matched = bookmarks
        } else {
            let pathById = Dictionary(folders.map { ($0.id, displayPath(for: $0.id, byId: byId).lowercased()) },
                                      uniquingKeysWith: { first, _ in first })
            matched = bookmarks.filter { bookmark in
                let url = bookmark.url.lowercased()
                let title = bookmark.title.lowercased()
                let folderPath = bookmark.folder.flatMap { pathById[$0] } ?? ""
                return words.allSatisfy { url.contains($0) || title.contains($0) || folderPath.contains($0) }
            }
        }

        var bookmarksByFolder: [String?: [Bookmark]] = [:]
        for bookmark in matched {
            let folderKey = bookmark.folder.flatMap { byId[$0] != nil ? $0 : nil }
            bookmarksByFolder[folderKey, default: []].append(bookmark)
        }

        var childrenByParent: [String?: [Folder]] = [:]
        for folder in folders {
            let parentKey = folder.parent.flatMap { byId[$0] != nil ? $0 : nil }
            childrenByParent[parentKey, default: []].append(folder)
        }

        var countMemo: [String: Int] = [:]
        func subtreeCount(_ folderId: String, stack: Set<String>) -> Int {
            if let cached = countMemo[folderId] { return cached }
            guard !stack.contains(folderId) else { return 0 }
            var next = stack
            next.insert(folderId)
            var total = bookmarksByFolder[folderId]?.count ?? 0
            for child in childrenByParent[folderId] ?? [] {
                total += subtreeCount(child.id, stack: next)
            }
            countMemo[folderId] = total
            return total
        }

        var result: [TreeRow] = (bookmarksByFolder[nil] ?? []).map { .bookmark($0, depth: 0) }
        var visited: Set<String> = []
        func walk(_ parent: String?, depth: Int) {
            for folder in childrenByParent[parent] ?? [] where visited.insert(folder.id).inserted {
                let count = subtreeCount(folder.id, stack: [])
                if !words.isEmpty && count == 0 { continue }
                let isCollapsed = words.isEmpty && collapsed.contains(folder.id)
                result.append(.folder(folder, depth: depth, count: count, collapsed: isCollapsed))
                if !isCollapsed {
                    for bookmark in bookmarksByFolder[folder.id] ?? [] {
                        result.append(.bookmark(bookmark, depth: depth + 1))
                    }
                    walk(folder.id, depth: depth + 1)
                }
            }
        }
        walk(nil, depth: 0)
        return result
    }

    private func change(_ body: (inout (items: [Bookmark], folders: [Folder])) -> Void) {
        lock.lock()
        loadIfNeeded()
        var library = (items: items, folders: folderItems)
        body(&library)
        items = library.items
        folderItems = library.folders
        lock.unlock()
        saveAndAnnounce()
    }

    /// The bookmarks that fit what you typed, ranked as the history ranks pages (`BrowserHistory.rank`).
    func suggestions(for input: String, limit: Int = 3, now: Date = Date()) -> [BrowserSuggestion] {
        let entries = all.map { BrowserHistoryEntry(url: $0.url, title: $0.title, visits: 1, lastVisit: now) }
        return BrowserHistory.rank(entries, for: input, limit: limit, now: now).map {
            BrowserSuggestion(url: $0.url, title: $0.title, isBookmark: true)
        }
    }

    /// Bookmarks first, then the visited pages that are not bookmarks, at most `limit` together.
    static func merged(bookmarks: [BrowserSuggestion], history: [BrowserSuggestion], limit: Int) -> [BrowserSuggestion] {
        let starred = Set(bookmarks.map { BrowserHistory.key($0.url) })
        let rest = history.filter { !starred.contains(BrowserHistory.key($0.url)) }
        return Array((bookmarks + rest).prefix(limit))
    }

    // MARK: Storage

    /// Called with the lock held.
    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let file, let data = try? Data(contentsOf: file),
              let library = try? JSONDecoder().decode(Library.self, from: data) else { return }
        items = library.bookmarks
        folderItems = Self.normalizedFolders(library.folders, referencedBy: library.bookmarks)
    }

    /// Deduplicates folder ids, restores missing folders referenced by bookmarks, and clears dangling or cyclic parents.
    private static func normalizedFolders(_ raw: [Folder], referencedBy bookmarks: [Bookmark]) -> [Folder] {
        var seenIds: Set<String> = []
        var folders: [Folder] = []
        for folder in raw where seenIds.insert(folder.id).inserted {
            folders.append(folder)
        }
        // A folder a bookmark names that went missing from the list still shows.
        for missing in Set(bookmarks.compactMap(\.folder)).subtracting(seenIds).sorted() {
            folders.append(Folder(id: missing, name: missing, parent: nil))
            seenIds.insert(missing)
        }
        // Drop parents that do not exist.
        for index in folders.indices {
            if let parent = folders[index].parent, !seenIds.contains(parent) {
                folders[index].parent = nil
            }
        }
        // Break any parent cycles so tree walks always terminate.
        var byId = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        for index in folders.indices {
            var current = folders[index].parent
            var visited: Set<String> = [folders[index].id]
            while let parentId = current {
                if !visited.insert(parentId).inserted {
                    folders[index].parent = nil
                    byId[folders[index].id] = folders[index]
                    break
                }
                current = byId[parentId]?.parent
            }
        }
        return folders
    }

    private func saveAndAnnounce() {
        if let file {
            lock.lock()
            let library = Library(bookmarks: items, folders: folderItems)
            lock.unlock()
            if let data = try? JSONEncoder().encode(library) {
                try? data.write(to: file, options: [.atomic])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }
}

/// Where a download is saved: in the Downloads folder under the name the site gave, with " 2", " 3", … before the
/// extension when that name is taken, as Safari does. Foundation only, so tests can use it.
enum BrowserDownloadName {
    static func destination(for suggested: String, in folder: URL, exists: (URL) -> Bool) -> URL {
        // The site's name, without folders of its own (a name like "../x" must not leave the Downloads folder).
        var name = (suggested as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.replacingOccurrences(of: ":", with: "-")
        if name.isEmpty || name == "." || name == ".." {
            name = "download"
        } else if name.hasPrefix(".") {
            // Not hidden in the Downloads folder: ".config" becomes "download.config".
            name = "download" + name
        }
        let first = folder.appendingPathComponent(name)
        guard exists(first) else { return first }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var number = 2
        while true {
            let candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !exists(candidate) { return candidate }
            number += 1
        }
    }
}
