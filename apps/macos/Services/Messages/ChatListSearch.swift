import Foundation

// Fast, incremental search for the Chats list (`ChatsTab` and `CompanionServer.inboxSearch`): folds each chat's name,
// preview, members and messages once into lowercase, diacritic-free UTF-8 bytes so keystrokes search every message with
// a single `memmem` pass instead of re-parsing markup and running ICU collation over every message on every key.
// Foundation-only, so it runs off the main thread and is tested directly in `ChatListSearchTests`.

enum ChatListSearch {
    /// Lowercase, accent-free, width-insensitive UTF-8 bytes, without NUL (`0x00` is the field separator in the index).
    /// Plain ASCII takes a zero-ICU fast path.
    static func foldBytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        appendFolded(text, to: &bytes)
        return bytes
    }

    static func appendFolded(_ text: String, to buffer: inout [UInt8]) {
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            for byte in text.utf8 {
                if byte >= 0x41 && byte <= 0x5A {
                    buffer.append(byte + 32)
                } else if byte == 0x00 {
                    buffer.append(0x20)
                } else {
                    buffer.append(byte)
                }
            }
            return
        }
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        for byte in folded.utf8 {
            buffer.append(byte == 0x00 ? 0x20 : byte)
        }
    }

    /// The first byte offset where `needle` occurs in `haystack`, or nil.
    static func firstMatch(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty else { return 0 }
        guard needle.count <= haystack.count else { return nil }
        return haystack.withUnsafeBufferPointer { text in
            needle.withUnsafeBufferPointer { wanted in
                guard let base = text.baseAddress, let pattern = wanted.baseAddress else { return nil }
                guard let found = memmem(base, text.count, pattern, wanted.count) else { return nil }
                return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
            }
        }
    }

    /// Byte offsets where each alphanumeric word starts in `folded`.
    static func wordStarts(in folded: [UInt8]) -> [Int] {
        guard !folded.isEmpty else { return [] }
        if folded.allSatisfy({ $0 < 0x80 }) {
            var starts: [Int] = []
            var inWord = false
            for (index, byte) in folded.enumerated() {
                let alnum = (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
                if alnum {
                    if !inWord { starts.append(index) }
                    inWord = true
                } else {
                    inWord = false
                }
            }
            return starts
        }
        let text = String(decoding: folded, as: UTF8.self)
        var starts: [Int] = []
        var inWord = false
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            let alnum = char.isLetter || char.isNumber
            if alnum {
                if !inWord { starts.append(text.utf8.distance(from: text.startIndex, to: index)) }
                inWord = true
            } else {
                inWord = false
            }
            index = text.index(after: index)
        }
        return starts
    }

    /// Whether `haystack` has `needle` starting at `offset`.
    static func startsWith(_ haystack: [UInt8], at offset: Int, needle: [UInt8]) -> Bool {
        guard offset >= 0, offset + needle.count <= haystack.count else { return false }
        for i in 0..<needle.count where haystack[offset + i] != needle[i] { return false }
        return true
    }

    /// How well a chat's name or members answer `needle`, best first: exact name (0), name or word prefix (1), anywhere
    /// in the name (2), or anywhere in a member's name (3); nil when none matches.
    static func nameRank(foldedName: [UInt8], wordStarts: [Int], foldedMembers: [UInt8], needle: [UInt8]) -> Int? {
        guard !needle.isEmpty else { return nil }
        if foldedName == needle { return 0 }
        if startsWith(foldedName, at: 0, needle: needle) { return 1 }
        for start in wordStarts where start > 0 {
            if startsWith(foldedName, at: start, needle: needle) { return 1 }
        }
        if firstMatch(of: needle, in: foldedName) != nil { return 2 }
        if !foldedMembers.isEmpty, firstMatch(of: needle, in: foldedMembers) != nil { return 3 }
        return nil
    }

    /// Stateless `nameRank` for a single chat entry.
    static func nameRank(name: String, members: [String]?, needle: String) -> Int? {
        let trimmed = needle.trimmingCharacters(in: .whitespaces)
        let needleBytes = foldBytes(trimmed)
        guard !needleBytes.isEmpty else { return nil }
        let foldedName = foldBytes(name)
        let starts = wordStarts(in: foldedName)
        var foldedMembers: [UInt8] = []
        if let members, !members.isEmpty {
            for member in members {
                if !foldedMembers.isEmpty { foldedMembers.append(0x00) }
                appendFolded(member, to: &foldedMembers)
            }
        }
        return nameRank(foldedName: foldedName, wordStarts: starts, foldedMembers: foldedMembers, needle: needleBytes)
    }
}

/// Incremental pre-folded search index across chats and their message histories.
/// Unchanged threads keep their folded UTF-8 buffer across inbox updates via O(1) array-storage checks, so typing
/// scans only bytes with `memmem` instead of calling `InboxMessage.summary` and ICU collation on every message.
struct ChatListSearchIndex: Sendable {
    struct Item: Equatable, Sendable {
        var id: String
        var name: String
        var preview: String
        var members: [String]?
    }

    struct Match: Equatable, Sendable {
        var id: String
        /// `0…3` when the chat's own name or one of its members matched; nil when only its preview or a message did.
        var nameRank: Int?
        /// The newest message that matched, when the chat matched through its message history rather than name/preview.
        var message: InboxMessage?
    }

    private struct CachedMeta: Sendable {
        var name: String
        var preview: String
        var members: [String]?
        var foldedName: [UInt8]
        var wordStarts: [Int]
        var foldedPreview: [UInt8]
        var foldedMembers: [UInt8]

        init(_ item: Item) {
            name = item.name
            preview = item.preview
            members = item.members
            foldedName = ChatListSearch.foldBytes(item.name)
            wordStarts = ChatListSearch.wordStarts(in: foldedName)
            foldedPreview = ChatListSearch.foldBytes(item.preview)
            var bytes: [UInt8] = []
            if let members = item.members, !members.isEmpty {
                for member in members {
                    if !bytes.isEmpty { bytes.append(0x00) }
                    ChatListSearch.appendFolded(member, to: &bytes)
                }
            }
            foldedMembers = bytes
        }

        func matches(_ item: Item) -> Bool {
            name == item.name && preview == item.preview && members == item.members
        }
    }

    private struct CachedThread: Sendable {
        /// The exact array this buffer was folded from, checked by storage address first (O(1) when unchanged).
        var messages: [InboxMessage]
        var language: AppLanguage
        /// Folded `<summary>\0<sender>\0` for every message, newest first, so `memmem` finds the newest hit directly.
        var blob: [UInt8]
        /// Byte offset where each reversed message begins (`starts[k]` is `messages[count - 1 - k]`).
        var starts: [Int]

        init(messages: [InboxMessage], language: AppLanguage) {
            self.messages = messages
            self.language = language
            var blob: [UInt8] = []
            var starts: [Int] = []
            starts.reserveCapacity(messages.count)
            blob.reserveCapacity(messages.count * 48)
            for message in messages.reversed() {
                starts.append(blob.count)
                ChatListSearch.appendFolded(message.summary, to: &blob)
                blob.append(0x00)
                if !message.sender.isEmpty {
                    ChatListSearch.appendFolded(message.sender, to: &blob)
                }
                blob.append(0x00)
            }
            self.blob = blob
            self.starts = starts
        }

        func newestMatch(_ needle: [UInt8]) -> InboxMessage? {
            guard !blob.isEmpty, let offset = ChatListSearch.firstMatch(of: needle, in: blob) else { return nil }
            var low = 0
            var high = starts.count - 1
            while low < high {
                let mid = (low + high + 1) >> 1
                if starts[mid] <= offset { low = mid } else { high = mid - 1 }
            }
            return messages[messages.count - 1 - low]
        }
    }

    private var metas: [String: CachedMeta] = [:]
    private var threads: [String: CachedThread] = [:]

    /// Every item whose name, members, preview or message history holds `needle`, preserving `items`' order.
    mutating func search(_ needle: String, items: [Item], threads: [String: InboxThread],
                         language: AppLanguage = I18n.shared.currentLanguage) -> [Match] {
        let trimmed = needle.trimmingCharacters(in: .whitespaces)
        let needleBytes = ChatListSearch.foldBytes(trimmed)
        guard !needleBytes.isEmpty else { return [] }

        let activeItems = Set(items.map(\.id))
        if metas.count > activeItems.count {
            metas = metas.filter { activeItems.contains($0.key) }
        }
        if self.threads.count > threads.count {
            self.threads = self.threads.filter { threads[$0.key] != nil }
        }

        var found: [Match] = []
        found.reserveCapacity(min(items.count, 64))
        for item in items {
            let meta = cachedMeta(for: item)
            if let rank = ChatListSearch.nameRank(foldedName: meta.foldedName, wordStarts: meta.wordStarts,
                                                  foldedMembers: meta.foldedMembers, needle: needleBytes) {
                found.append(Match(id: item.id, nameRank: rank, message: nil))
                continue
            }
            if ChatListSearch.firstMatch(of: needleBytes, in: meta.foldedPreview) != nil {
                found.append(Match(id: item.id, nameRank: nil, message: nil))
                continue
            }
            guard let thread = threads[item.id], !thread.messages.isEmpty else { continue }
            let indexed = cachedThread(for: thread, language: language)
            if let message = indexed.newestMatch(needleBytes) {
                found.append(Match(id: item.id, nameRank: nil, message: message))
            }
        }
        return found
    }

    /// Releases cached folded buffers when search is idle.
    mutating func removeAll() {
        metas.removeAll()
        threads.removeAll()
    }

    private mutating func cachedMeta(for item: Item) -> CachedMeta {
        if let kept = metas[item.id], kept.matches(item) { return kept }
        let made = CachedMeta(item)
        metas[item.id] = made
        return made
    }

    private mutating func cachedThread(for thread: InboxThread, language: AppLanguage) -> CachedThread {
        if let kept = threads[thread.id], kept.language == language, Self.sameStorage(kept.messages, thread.messages) {
            return kept
        }
        let made = CachedThread(messages: thread.messages, language: language)
        threads[thread.id] = made
        return made
    }

    private static func sameStorage(_ a: [InboxMessage], _ b: [InboxMessage]) -> Bool {
        a.withUnsafeBufferPointer { lhs in
            b.withUnsafeBufferPointer { rhs in
                lhs.baseAddress == rhs.baseAddress && lhs.count == rhs.count
            }
        }
    }
}
