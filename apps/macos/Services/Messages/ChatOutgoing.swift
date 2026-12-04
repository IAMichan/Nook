import Foundation

/// What you send in a chat besides text, the same for every chat app: a file (a photo, a video, a GIF, a sticker, an
/// audio or voice message, any document) with an optional caption, a poll, a place, or a contact card. The Chats tab
/// builds it; each app's bridge turns it into that app's own request (`WASend` for the WhatsApp gateways and Nook's chat helper,
/// `TelegramData.content` for Telegram). Foundation only, so it can be tested anywhere.
enum ChatOutgoing: Equatable, Sendable {
    case file(ChatAttachment)
    case poll(ChatPollDraft)
    case location(ChatPlace)
    case contact(ChatContactCard)

    /// What can go out besides text; a chat app says which of these it can send (`ChatOutgoing.Kind.everything`…).
    enum Kind: String, CaseIterable, Sendable {
        case photo, video, gif, sticker, audio, voice, file, poll, location, contact

        init(_ media: ChatMedia.Kind) {
            switch media {
            case .photo: self = .photo
            case .video: self = .video
            case .gif: self = .gif
            case .sticker: self = .sticker
            case .audio: self = .audio
            case .voice: self = .voice
            case .file: self = .file
            }
        }

        /// Everything: what WhatsApp and Telegram send themselves, and what an app without polls, places or contacts
        /// of its own sends with a poll, a place or a contact as text (`ChatOutgoing.text`).
        static let everything = Set(allCases)
        /// The kinds that are a file, which a chat's network may take or not (`ChatServiceData.features`).
        static let files: Set<Kind> = [.photo, .video, .gif, .sticker, .audio, .voice, .file]
        /// Teams: pictures (photo, GIF, sticker) on its media service, a poll, a place or a contact as text. Videos,
        /// sound and documents live in SharePoint or OneDrive, which Nook does not reach.
        static let teams: Set<Kind> = [.photo, .gif, .sticker, .poll, .location, .contact]
        /// Snapchat for Web: a photo, GIF, sticker or video handed to the website, a poll, a place or a contact as
        /// text. The website takes no documents, sound files or voice notes.
        static let snapchat: Set<Kind> = [.photo, .gif, .sticker, .video, .poll, .location, .contact]
    }

    var kind: Kind {
        switch self {
        case .file(let attachment): return Kind(attachment.kind)
        case .poll: return .poll
        case .location: return .location
        case .contact: return .contact
        }
    }

    /// One line for the chat list and for Nook, as a received one reads ("📊 Lunch?", "📍 Café de Jaren").
    var line: String {
        switch self {
        case .file(let attachment):
            let caption = attachment.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = ChatMedia(kind: attachment.kind, name: attachment.name).label
            return caption.isEmpty ? label : "\(label): \(caption)"
        case .poll(let poll): return "📊 " + poll.question
        case .location(let place): return "📍 " + place.title
        case .contact(let card): return "👤 " + card.name
        }
    }

    /// The same as plain text, for an app that cannot send it as itself (a poll, a place or a contact in Slack, Teams,
    /// Messages, Snapchat, Mail or a chat the helper links). A poll's options are numbered, so people answer with the
    /// number or its emoji.
    var text: String {
        switch self {
        case .file(let attachment): return attachment.caption
        case .poll(let poll):
            let options = poll.cleanOptions.enumerated().map { Self.number($0.offset + 1) + " " + $0.element }
            return (["📊 " + poll.cleanQuestion] + options).joined(separator: "\n")
        case .location(let place): return ["📍 " + place.title, place.mapsLink].joined(separator: "\n")
        case .contact(let card): return ["👤 " + card.name, card.phone].joined(separator: "\n")
        }
    }

    /// "1️⃣" … "🔟", then "11." for a poll's option as text.
    static func number(_ n: Int) -> String {
        if n == 10 { return "🔟" }
        if (0...9).contains(n) { return "\(n)\u{FE0F}\u{20E3}" }
        return "\(n)."
    }
}

/// A file on this Mac to send: what it goes as (a photo, a sticker, a voice message…), its name and type, and the caption
/// typed with it.
struct ChatAttachment: Equatable, Sendable, Identifiable {
    var id = UUID().uuidString
    var path: String
    var kind: ChatMedia.Kind
    var name: String
    var mimeType: String
    var bytes: Int
    /// How long a recorded voice message lasts.
    var seconds: Double? = nil
    var caption = ""

    /// The largest file Nook sends: what the WhatsApp gateways accept for a document.
    static let maxBytes = 50_000_000

    var url: URL { URL(fileURLWithPath: path) }
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    /// A file chosen, dropped or recorded, sent as `kind`, or else as what it looks like (`ChatMedia.kind`). Nil when it
    /// is not a readable file.
    init?(url: URL, as kind: ChatMedia.Kind? = nil, seconds: Double? = nil) {
        guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let name = url.lastPathComponent
        let mime = Self.mimeType(forExtension: (name as NSString).pathExtension)
        self.init(path: url.path, kind: kind ?? ChatMedia.kind(mimeType: mime, name: name), name: name, mimeType: mime,
                  bytes: (attributes[.size] as? NSNumber)?.intValue ?? 0, seconds: seconds)
    }

    init(path: String, kind: ChatMedia.Kind, name: String, mimeType: String, bytes: Int, seconds: Double? = nil,
         caption: String = "") {
        self.path = path
        self.kind = kind
        self.name = name
        self.mimeType = mimeType
        self.bytes = bytes
        self.seconds = seconds
        self.caption = caption
    }

    var tooLarge: Bool { bytes > Self.maxBytes }

    /// What else this file can go as: a picture as a photo, a sticker or a document; a GIF as a GIF, a sticker or a
    /// document; a video as a video, a GIF or a document; audio as audio, a voice message or a document.
    var alternatives: [ChatMedia.Kind] {
        switch ChatMedia.kind(mimeType: mimeType, name: name) {
        case .photo, .sticker: return [.photo, .sticker, .file]
        case .gif: return [.gif, .sticker, .file]
        case .video: return [.video, .gif, .file]
        case .audio, .voice: return [.audio, .voice, .file]
        case .file: return [.file]
        }
    }

    /// The kinds this file can go as in a chat that takes `sends` with `rules`: its own first, then the others
    /// (`alternatives`) the chat takes. A video goes as a GIF only where the app loops a video as one.
    func alternatives(sends: Set<ChatOutgoing.Kind>, rules: ChatFileRules?) -> [ChatMedia.Kind] {
        alternatives.filter { kind in
            guard sends.contains(ChatOutgoing.Kind(kind)) else { return false }
            if kind == .gif, ChatMedia.kind(mimeType: mimeType, name: name) == .video { return rules?.videoAsGIF ?? true }
            return true
        }
    }

    /// The kind this file goes as in a chat that takes `sends`: its own when the chat takes it, else the nearest the
    /// chat does (a sticker as a photo, a voice message as audio, anything as a document). Nil when the chat takes none.
    func fitting(_ sends: Set<ChatOutgoing.Kind>) -> ChatAttachment? {
        if sends.contains(ChatOutgoing.Kind(kind)) { return self }
        return Self.fallbacks(kind).first { sends.contains(ChatOutgoing.Kind($0)) }.map(sent(as:))
    }

    /// What a kind goes as in a chat that does not take it, nearest first.
    static func fallbacks(_ kind: ChatMedia.Kind) -> [ChatMedia.Kind] {
        switch kind {
        case .sticker: return [.photo, .file]
        case .voice: return [.audio, .file]
        case .gif, .photo, .video, .audio: return [.file]
        case .file: return []
        }
    }

    /// The same file, sent as `kind` instead.
    func sent(as kind: ChatMedia.Kind) -> ChatAttachment {
        var copy = self
        copy.kind = kind
        return copy
    }

    /// A file's MIME type by its extension, for the gateways that ask for one; a file Nook does not know goes as bytes.
    static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "tif", "tiff": return "image/tiff"
        case "bmp": return "image/bmp"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "webm": return "video/webm"
        case "m4a": return "audio/m4a"
        case "mp3": return "audio/mpeg"
        case "aac": return "audio/aac"
        case "ogg", "opus", "oga": return "audio/ogg"
        case "wav": return "audio/wav"
        case "flac": return "audio/flac"
        case "amr": return "audio/amr"
        case "caf": return "audio/x-caf"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "txt", "md": return "text/plain"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "doc": return "application/msword"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls": return "application/vnd.ms-excel"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "ppt": return "application/vnd.ms-powerpoint"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "pages": return "application/vnd.apple.pages"
        case "numbers": return "application/vnd.apple.numbers"
        case "key": return "application/vnd.apple.keynote"
        case "vcf": return "text/vcard"
        default: return "application/octet-stream"
        }
    }

    /// "2.4 MB": a file's size as a chat shows it.
    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// What a chat app takes as it is, the same questions for every app; Nook makes the rest fit before it goes
/// (`ChatSendPrep.prepare`), as each app's own apps do: an iPhone's HEIC photo as a JPEG, a WebM or MKV video as an MP4,
/// a GIF as a looping MP4 where the app sends GIFs that way. Messages and Mail take every file as it is (nil rules).
struct ChatFileRules: Equatable, Sendable {
    /// Picture types a photo keeps; any other is written anew as a JPEG.
    var photoTypes: Set<String>
    /// The largest photo that goes as it is; a larger one goes as a JPEG of at most `photoSide` pixels.
    var photoBytes: Int
    var photoSide = 2560
    /// Picture types a sticker keeps; any other goes as a PNG of at most 512 pixels.
    var stickerTypes: Set<String>
    /// Video types that go as they are; any other is made an MP4.
    var videoTypes: Set<String>
    /// A GIF goes as the short looping MP4 the app shows as one (WhatsApp).
    var gifAsVideo = false
    /// A video may go as a GIF: the app loops a silent video (WhatsApp, Telegram).
    var videoAsGIF = false

    /// What is made of a file before it goes.
    enum Conversion: Equatable, Sendable {
        case jpeg, png, mp4, gifVideo
    }

    /// What `file` must become before it goes; nil when it goes as it is. A document always goes as it is.
    func conversion(for file: ChatAttachment) -> Conversion? {
        let looks = ChatMedia.kind(mimeType: file.mimeType, name: file.name)
        switch file.kind {
        case .photo where looks == .photo || looks == .sticker:
            return !photoTypes.contains(file.mimeType) || file.bytes > photoBytes ? .jpeg : nil
        case .sticker where looks == .photo || looks == .sticker:
            return stickerTypes.contains(file.mimeType) ? nil : .png
        case .gif where file.mimeType == "image/gif":
            return gifAsVideo ? .gifVideo : nil
        case .video, .gif:
            guard looks == .video else { return nil }
            return videoTypes.contains(file.mimeType) ? nil : .mp4
        default:
            return nil
        }
    }

    private static let pictures: Set<String> = ["image/jpeg", "image/png"]
    private static let webPictures: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp"]

    /// WhatsApp, through every gateway: JPEG or PNG photos, MP4 video, a GIF as a looping MP4.
    static let whatsApp = ChatFileRules(photoTypes: pictures, photoBytes: 16_000_000, stickerTypes: webPictures,
                                        videoTypes: ["video/mp4"], gifAsVideo: true, videoAsGIF: true)
    /// Telegram: a photo of at most 10 MB in JPEG, PNG or WebP, MP4 or QuickTime video; it loops a video as a GIF.
    static let telegram = ChatFileRules(photoTypes: ["image/jpeg", "image/png", "image/webp"], photoBytes: 10_000_000,
                                        stickerTypes: webPictures, videoTypes: ["video/mp4", "video/quicktime"],
                                        videoAsGIF: true)
    /// An app in the browser (Teams, Slack, Snapchat) or through Nook's chat helper (Signal, Instagram, Messenger…): the
    /// pictures a browser shows, MP4 or QuickTime video.
    static let web = ChatFileRules(photoTypes: webPictures, photoBytes: 20_000_000, stickerTypes: webPictures,
                                   videoTypes: ["video/mp4", "video/quicktime"])
    /// Snapchat for Web: as `web`, but only MP4 video.
    static let snapchat = ChatFileRules(photoTypes: webPictures, photoBytes: 20_000_000, stickerTypes: webPictures,
                                        videoTypes: ["video/mp4"])
}

/// Which files sent together go as one message (an album) in a chat app, the same question for every app: Telegram
/// groups photos and videos, or documents, or audio, as its own apps do; Slack shares several files of any kind in one
/// message, and Mail attaches them all to one answer; Teams puts several pictures in one message. Every other app gets each file as a message of its own (WhatsApp
/// and Messages show photos sent one after another as a grid themselves). Only files next to each other in the order
/// you added them group, so nothing changes order.
enum ChatGrouping: Equatable, Sendable {
    case single, telegram, anyFiles, pictures

    /// At most this many files in one album, as in Telegram and Slack.
    static let maxItems = 10

    /// What a file groups with; nil for one that always goes alone (a GIF, a sticker or a voice message in Telegram).
    func family(_ kind: ChatMedia.Kind) -> String? {
        switch self {
        case .single: return nil
        case .anyFiles: return "file"
        case .pictures: return [.photo, .gif, .sticker].contains(kind) ? "picture" : nil
        case .telegram:
            switch kind {
            case .photo, .video: return "media"
            case .file: return "document"
            case .audio: return "audio"
            case .gif, .sticker, .voice: return nil
            }
        }
    }

    /// The files in the order added, in runs that go as one message each.
    func groups(_ files: [ChatAttachment]) -> [[ChatAttachment]] {
        var groups: [[ChatAttachment]] = []
        for file in files {
            if let family = family(file.kind), let last = groups.last, last.count < Self.maxItems,
               let first = last.first, self.family(first.kind) == family {
                groups[groups.count - 1].append(file)
            } else {
                groups.append([file])
            }
        }
        return groups
    }
}

/// How a batch of files goes out, one after another: how many there are, how many went, which failed and why. The
/// composer shows it while they go ("Sending 2 of 5"); what failed waits again with the reason, and the others still go.
struct ChatSendBatch: Equatable, Sendable {
    var total = 0
    var done = 0
    /// The name of the file going now.
    var current: String?

    /// How far the file going now is made to fit its app (a video made an MP4), from 0 to 1; nil when it is not.
    var converting: Double?

    /// One step of a send, as `AppModel.sendChatFiles` tells it.
    enum Step: Equatable, Sendable {
        /// A file (or an album, by its first file's name) starts.
        case started(String)
        /// The file going now is this far made to fit its app.
        case converting(Double)
        /// This many files are done, sent or not.
        case finished(Int)
    }

    mutating func apply(_ step: Step) {
        switch step {
        case .started(let name): current = name; converting = nil
        case .converting(let fraction): converting = min(1, max(0, fraction))
        case .finished(let count): converting = nil; finish(count)
        }
    }

    var isActive: Bool { done < total }
    /// From 0 to 1, a file being converted counting for as far as it got.
    var fraction: Double {
        total == 0 ? 0 : min(1, (Double(done) + (converting ?? 0)) / Double(total))
    }

    mutating func add(_ count: Int) {
        if !isActive { self = ChatSendBatch() }
        total += count
    }

    mutating func finish(_ count: Int = 1) {
        done = min(total, done + count)
        if !isActive { current = nil }
    }
}

/// A poll you are about to send: its question, its options, and whether more than one may be chosen.
struct ChatPollDraft: Equatable, Sendable {
    var question = ""
    var options = ["", ""]
    var multiple = false

    /// What WhatsApp allows, and Telegram within it: 2 to 12 options of at most 100 characters, a question of 255.
    static let minOptions = 2
    static let maxOptions = 12
    static let maxQuestion = 255
    static let maxOption = 100

    /// The options as they go out: trimmed, empty ones left out, each once.
    var cleanOptions: [String] {
        var seen = Set<String>()
        return options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    var cleanQuestion: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why it cannot go yet, as the key of a sentence to show under it; nil when it can.
    var problem: String? {
        if cleanQuestion.isEmpty { return "chat.compose.poll.noQuestion" }
        if cleanQuestion.count > Self.maxQuestion { return "chat.compose.poll.questionTooLong" }
        let filled = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if filled.count != cleanOptions.count { return "chat.compose.poll.duplicate" }
        if cleanOptions.count < Self.minOptions { return "chat.compose.poll.tooFew" }
        if cleanOptions.count > Self.maxOptions { return "chat.compose.poll.tooMany" }
        if cleanOptions.contains(where: { $0.count > Self.maxOption }) { return "chat.compose.poll.optionTooLong" }
        return nil
    }

    /// The fields of the form: one empty option is always there to type the next in, up to the most allowed.
    func withSpareOption() -> ChatPollDraft {
        var draft = self
        if draft.options.count < Self.maxOptions,
           !(draft.options.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false) {
            draft.options.append("")
        }
        return draft
    }

    /// The poll as the chat shows it once sent: no votes yet.
    var chatPoll: ChatPoll {
        ChatPoll(question: cleanQuestion, options: cleanOptions.map { ChatPoll.Option(text: $0) }, multiple: multiple)
    }
}

/// A place to send: where it is, and what it is called.
struct ChatPlace: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var name = ""
    var address = ""

    var isValid: Bool { (-90...90).contains(latitude) && (-180...180).contains(longitude) && !(latitude == 0 && longitude == 0) }

    /// Its name, else its address, else its coordinates.
    var title: String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? coordinates : address
    }

    /// "52.37403, 4.88969".
    var coordinates: String { String(format: "%.5f, %.5f", latitude, longitude) }

    /// The place on Apple Maps, for an app that takes it as text.
    var mapsLink: String {
        var link = "https://maps.apple.com/?ll=" + String(format: "%.6f,%.6f", latitude, longitude)
        let label = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))) ?? ""
        if !label.isEmpty { link += "&q=" + label }
        return link
    }

    /// Coordinates typed or pasted ("52.374, 4.889"), or a map link that holds them (Apple Maps' `ll=`/`q=`, Google
    /// Maps' `@52.37,4.88` or `q=`). Nil when there are none, so the text is looked up as an address instead.
    static func coordinates(in text: String) -> (latitude: Double, longitude: Double)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let number = #"(-?\d{1,3}(?:\.\d+)?)"#
        let patterns = [
            #"^"# + number + #"\s*[,;\s]\s*"# + number + #"$"#,
            #"[?&](?:ll|q|query|sll|daddr|center)="# + number + #"(?:,|%2C)"# + number,
            #"@"# + number + #","# + number,
        ]
        for pattern in patterns {
            guard let regex = RegexCache.regex(pattern),
                  let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                  let latRange = Range(match.range(at: 1), in: trimmed), let lonRange = Range(match.range(at: 2), in: trimmed),
                  let latitude = Double(trimmed[latRange]), let longitude = Double(trimmed[lonRange]) else { continue }
            let place = ChatPlace(latitude: latitude, longitude: longitude)
            if place.isValid { return (latitude, longitude) }
        }
        return nil
    }
}

/// A contact card to send: a name and a phone number.
struct ChatContactCard: Equatable, Sendable {
    var name: String
    var phone: String

    /// The number as the gateways take it: its digits, with a leading "+" kept.
    var cleanPhone: String {
        let trimmed = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.filter(\.isNumber)
        return trimmed.hasPrefix("+") ? "+" + digits : digits
    }

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ChatHandle.digitCount.contains(ChatHandle.digits(cleanPhone).count)
    }

    /// The card as a vCard, for an app that takes one.
    var vCard: String {
        let safe = name.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: ";", with: ",")
        return ["BEGIN:VCARD", "VERSION:3.0", "FN:" + safe, "TEL;TYPE=CELL:" + cleanPhone, "END:VCARD"].joined(separator: "\n")
    }
}

extension Array where Element == ChatAttachment {
    /// The file `offset` places from this one; nil past either end.
    func id(_ offset: Int, from id: String) -> String? {
        guard let index = firstIndex(where: { $0.id == id }), indices.contains(index + offset) else { return nil }
        return self[index + offset].id
    }

    /// What shows once this file is gone: the one that takes its place, else the one before it.
    func heir(of id: String) -> String? {
        self.id(1, from: id) ?? self.id(-1, from: id)
    }
}
