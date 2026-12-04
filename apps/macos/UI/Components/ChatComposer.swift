import SwiftUI
import AppKit
import AVFoundation
import Combine
import Contacts
import MapKit
import UniformTypeIdentifiers

/// What a chat's answer field holds besides text, as a chat app's composer does: files waiting to go (photos, videos,
/// GIFs, stickers, documents, a recorded voice message) and the panel open above the field to make a poll, pick a place,
/// pick a contact or a sticker. `ChatsDetail` owns one per open chat and sends what it makes; nothing goes without your
/// own click.
@MainActor
final class ChatComposerModel: ObservableObject {
    enum Panel: Equatable {
        case poll, place, contact, stickers, gifs
    }

    /// Files waiting to go, in the order they were added.
    @Published var files: [ChatAttachment] = []
    @Published var panel: Panel?
    /// Why the last file could not be added (too large, not a file, not for this chat).
    @Published var problem: String?
    /// The files on their way to the chat, one after another ("Sending 2 of 5").
    @Published var batch = ChatSendBatch()
    /// What the open chat takes besides text, and which files its app takes as they are; set by the chat as it shows.
    /// A file it does not take as what it is waits as the nearest it does, or is not added (`add`).
    var sends: Set<ChatOutgoing.Kind>?
    var rules: ChatFileRules?

    @Published var poll = ChatPollDraft()
    @Published var placeQuery = ""
    @Published var places: [ChatPlace] = []
    @Published var lookingUp = false
    @Published var contactQuery = ""
    @Published var contacts: [ChatContactCard] = []
    @Published var contactsDenied = false
    @Published var gifQuery = ""
    @Published var gifs: [GiphyGIF] = []
    @Published var gifsLoading = false
    /// Why GIPHY gave nothing (no key yet, a wrong key, no connection); nil while it answers.
    @Published var gifProblem: String?
    /// The GIF being fetched to send, to show it is on its way.
    @Published var fetchingGIF: String?

    /// What was done to the pictures waiting (`ChatAttachmentReview`).
    let edits = ChatAttachmentEdits()
    let recorder = ChatVoiceRecorder()
    private var choosing = false
    private var bag = Set<AnyCancellable>()

    init() {
        // The field turns into the recording bar and back as the recorder starts and stops. Only that: its level changes
        // ten times a second while you record, and the bar that shows it observes the recorder itself; passed on, it
        // redrew the whole open chat each time.
        recorder.$recording.removeDuplicates().map { _ in () }
            .merge(with: recorder.$started.removeDuplicates().map { _ in () })
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)
    }

    /// The open chat's app as it shows (`sends`, `rules`); held without publishing, as it is read only when files come.
    func accept(sends: Set<ChatOutgoing.Kind>, rules: ChatFileRules?) {
        self.sends = sends
        self.rules = rules
    }

    /// At most this many files wait at once, as in WhatsApp's own picker.
    static let maxFiles = 10

    var hasFiles: Bool { !files.isEmpty }

    /// Adds files chosen, dropped or pasted: each as what it looks like (or as `kind`), the oldest first.
    func add(_ urls: [URL], as kind: ChatMedia.Kind? = nil) {
        problem = nil
        for url in urls {
            guard files.count < Self.maxFiles else { problem = tr("chat.compose.tooMany", Self.maxFiles); break }
            guard let found = ChatAttachment(url: url, as: kind) else { problem = tr("chat.compose.notAFile", url.lastPathComponent); continue }
            guard !found.tooLarge else { problem = tr("chat.compose.tooLarge", found.name); continue }
            // A kind the chat does not take waits as the nearest it does (a sticker as a photo, a video as a document).
            guard let file = sends.map(found.fitting) ?? found else {
                problem = tr("chat.compose.cannotTake", found.name)
                continue
            }
            files.append(file)
            edits.select(file.id)
        }
        if !files.isEmpty, panel != .stickers { panel = nil }
    }

    /// A file or picture dragged over the chat: the tray shows the place it lands in.
    @Published var drop = ComposerDrop()

    /// Pictures still being written to disk: each waits for the one before, so they join `files` in the order they came.
    private var savingPictures: Task<Void, Never>?
    /// Moves on when the chat changes, so a picture still being written does not land in the next chat.
    private(set) var pictureGeneration = 0
    /// How many pictures are still being written: a send waits for them (`picturesSaved`), or it would go without them.
    private(set) var pendingPictures = 0

    /// Returns once every picture added so far is written and in `files`.
    func picturesSaved() async {
        await savingPictures?.value
    }

    /// A picture without a file of its own (a screenshot on the pasteboard, a picture dragged from a browser).
    func add(_ image: NSImage) {
        let previous = savingPictures
        let generation = pictureGeneration
        pendingPictures += 1
        savingPictures = Task { [weak self] in
            await previous?.value
            defer { self?.pendingPictures -= 1 }
            let saved: Result<URL, Error>
            do {
                saved = .success(try await ChatSendPrep.saveOffMain(image))
            } catch {
                saved = .failure(error)
            }
            guard let self, self.pictureGeneration == generation else { return }
            switch saved {
            case .success(let url): self.add([url], as: .photo)
            case .failure(let error): self.problem = error.localizedDescription
            }
        }
    }

    func remove(_ id: String) {
        edits.removing(id, from: files)
        files.removeAll { $0.id == id }
        edits.forget(id)
    }

    /// The preview's cross, and Escape: the files stay out of this message, with what was done to them.
    func discardFiles() {
        files = []
        edits.reset()
    }

    /// Whether a waiting picture was edited and has yet to be made into the picture that goes.
    var hasEdits: Bool { edits.hasChanges(in: files) }

    private var applyingEdits: Task<Bool, Never>?

    /// Makes the edited pictures, each in its file's place. False with the reason in `problem` when one fails: it keeps
    /// its edit, and nothing goes, because the file itself may hold what you just cropped away.
    func applyEdits() async -> Bool {
        if let applyingEdits { return await applyingEdits.value }
        let waiting = files.compactMap { file in edits.change(of: file).map { (file, $0) } }
        let applying = Task { @MainActor [weak self] () -> Bool in
            for (file, edit) in waiting {
                do {
                    let made = try await ChatSendPrep.edited(file, edit: edit)
                    guard let self, let index = self.files.firstIndex(where: { $0.id == file.id }) else { continue }
                    self.files[index] = made.sent(as: self.files[index].kind)
                    self.edits.forget(file.id)
                } catch {
                    self?.problem = error.localizedDescription
                    return false
                }
            }
            return true
        }
        applyingEdits = applying
        defer { applyingEdits = nil }
        return await applying.value
    }

    /// One waiting file goes as another kind (a picture as a sticker, a video as a GIF, anything as a document).
    func change(_ id: String, to kind: ChatMedia.Kind) {
        guard let index = files.firstIndex(where: { $0.id == id }) else { return }
        files[index] = files[index].sent(as: kind)
    }

    func open(_ panel: Panel) {
        problem = nil
        // Contacts may have changed since the panel was last open.
        if panel == .contact { contactsIndexed = nil }
        self.panel = self.panel == panel ? nil : panel
        if panel == .poll, poll.options.isEmpty { poll = ChatPollDraft() }
    }

    func closePanel() {
        panel = nil
    }

    /// After sending: the files and the form that went are gone; a poll's form starts empty again.
    func sent(_ outgoing: ChatOutgoing) {
        switch outgoing {
        case .file(let file): remove(file.id)
        case .poll: poll = ChatPollDraft(); panel = nil
        case .location: placeQuery = ""; places = []; panel = nil
        case .contact: contactQuery = ""; panel = nil
        }
    }

    /// A send failed: the files that did not go wait again, before any added since, up to the most that may wait.
    func restore(_ unsent: [ChatAttachment]) {
        guard !unsent.isEmpty else { return }
        files = Array((unsent + files.filter { file in !unsent.contains { $0.id == file.id } }).prefix(Self.maxFiles))
    }

    /// The chat changed: nothing waiting for the old one goes to the new one.
    func reset() {
        discardFiles()
        batch = ChatSendBatch()
        panel = nil
        problem = nil
        poll = ChatPollDraft()
        placeQuery = ""
        places = []
        contactQuery = ""
        gifQuery = ""
        pictureGeneration += 1
        recorder.cancel()
    }

    // MARK: Files from elsewhere

    /// Files and pictures dropped on the chat. True when there was one to take.
    func accept(_ providers: [NSItemProvider]) -> Bool {
        var took = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                took = true
                _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in self?.add([url]) }
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                took = true
                _ = provider.loadObject(ofClass: NSImage.self) { [weak self] image, _ in
                    guard let image = image as? NSImage else { return }
                    Task { @MainActor in self?.add(image) }
                }
            }
        }
        return took
    }

    /// Cmd-V with files or a picture on the pasteboard (and no text, which the field pastes itself). True when taken.
    func paste() -> Bool {
        let board = NSPasteboard.general
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(urls)
            return true
        }
        guard board.string(forType: .string) == nil, let image = NSImage(pasteboard: board) else { return false }
        add(image)
        return true
    }

    /// Whether the pasteboard holds a picture to send, for "Paste picture" in the "+" menu.
    var canPastePicture: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    /// Picks files in the Mac's own panel, opened in front of the notch.
    func choose(_ kind: ChatMedia.Kind?, types: [UTType]) {
        // One picker at a time: a second click while one is open would stack a modal on top of it.
        guard !choosing else { return }
        choosing = true
        defer { choosing = false }
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = kind != .sticker
        if !types.isEmpty { picker.allowedContentTypes = types }
        guard picker.runAboveNotch() == .OK else { return }
        add(picker.urls, as: kind)
    }

    // MARK: Places

    /// Coordinates or a map link are taken as they are; anything else is looked up in Apple Maps (a café, an address).
    func lookUpPlace() async {
        let query = placeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if let point = ChatPlace.coordinates(in: query) {
            places = [ChatPlace(latitude: point.latitude, longitude: point.longitude)]
            return
        }
        lookingUp = true
        defer { lookingUp = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        guard let response = try? await MKLocalSearch(request: request).start() else {
            places = []
            return
        }
        places = response.mapItems.prefix(6).compactMap { item in
            let coordinate = item.placemark.coordinate
            let place = ChatPlace(latitude: coordinate.latitude, longitude: coordinate.longitude, name: item.name ?? "",
                                  address: item.placemark.title ?? "")
            return place.isValid ? place : nil
        }
    }

    // MARK: GIFs

    /// GIPHY's trending GIFs while nothing is typed, else the ones matching the words. A newer search wins: the answer to
    /// words that were since changed is dropped.
    func lookUpGIFs() async {
        guard let key = Giphy.key else {
            gifs = []
            gifProblem = tr("chat.compose.gifs.noKey")
            return
        }
        let query = gifQuery
        guard let url = Giphy.request(query: query, key: key, language: I18n.shared.currentLanguage.rawValue) else { return }
        gifsLoading = true
        defer { gifsLoading = false }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard query == gifQuery else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                gifs = []
                gifProblem = tr("chat.compose.gifs.refused", Giphy.problem(data) ?? "HTTP \(status)")
                return
            }
            gifs = Giphy.gifs(data)
            gifProblem = gifs.isEmpty ? tr("chat.compose.gifs.none") : nil
        } catch {
            guard query == gifQuery else { return }
            gifs = []
            gifProblem = error.localizedDescription
        }
    }

    /// The GIF's small moving preview, fetched once into Nook's caches; nil while it cannot be.
    static func preview(_ gif: GiphyGIF) async -> URL? {
        try? await fetch(gif.preview, to: ChatMedia.destination(key: "giphy-" + gif.id, name: Giphy.fileName(gif, preview: true)))
    }

    /// Fetches the GIF you picked and hands it over as a GIF to send; nil (with the reason in `problem`) when it fails.
    func file(for gif: GiphyGIF) async -> ChatAttachment? {
        fetchingGIF = gif.id
        defer { fetchingGIF = nil }
        do {
            let url = try await Self.fetch(gif.file, to: ChatMedia.destination(key: "giphy-" + gif.id, name: Giphy.fileName(gif)))
            guard let file = ChatAttachment(url: url, as: .gif), !file.tooLarge else { throw NookError(tr("chat.compose.notSent")) }
            return file
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// A GIPHY file into `target`, or the copy already there.
    private static func fetch(_ source: URL, to target: URL) async throws -> URL {
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let (temporary, response) = try await URLSession.shared.download(from: source)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw NookError(tr("chat.compose.notSent"))
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }

    // MARK: Contacts

    /// Your contacts with a phone number whose name or number holds what is typed, each number its own card. Asks for
    /// Contacts once, when you open this panel.
    func lookUpContacts() async {
        if !(await ChatContactsAccess.granted()) {
            contactsDenied = true
            contacts = []
            return
        }
        contactsDenied = false
        let query = Research.fold(contactQuery.trimmingCharacters(in: .whitespacesAndNewlines))
        let index = await contactIndex()
        guard !Task.isCancelled else { return }
        var cards: [ChatContactCard] = []
        for entry in index {
            for phone in entry.phones where query.isEmpty || entry.folded.contains(query) || phone.digits.contains(query) {
                cards.append(ChatContactCard(name: entry.name, phone: phone.number))
            }
            if cards.count >= 40 { break }
        }
        contacts = cards.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Your contacts with a phone number, their names folded once per opening of the panel and not on every key typed.
    private var contactsIndexed: [ContactIndexEntry]?

    struct ContactIndexEntry {
        let name: String
        let folded: String
        let phones: [(number: String, digits: String)]
    }

    private func contactIndex() async -> [ContactIndexEntry] {
        if let contactsIndexed { return contactsIndexed }
        var index: [ContactIndexEntry] = []
        for entry in await ContactDirectory.entries() {
            let phones = entry.handles.filter { !$0.contains("@") }
                .map { (number: $0, digits: $0.filter(\.isNumber)) }
                .filter { $0.digits.count >= 6 }
            guard !phones.isEmpty else { continue }
            index.append(ContactIndexEntry(name: entry.name, folded: Research.fold(entry.name), phones: phones))
        }
        contactsIndexed = index
        return index
    }
}

/// Contacts may be read for the contact panel: asked once, the first time it opens.
@MainActor
enum ChatContactsAccess {
    static func granted() async -> Bool {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return true
        case .notDetermined: return (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
        default: return false
        }
    }
}

/// A voice message recorded on this Mac's microphone, as AAC in an .m4a file, and handed over as Ogg Opus, WhatsApp's own
/// voice note format (`ChatVoiceOpus`), so no gateway needs ffmpeg to send it.
@MainActor
final class ChatVoiceRecorder: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var started: Date?
    /// How loud it is now, 0…1, for the bars while recording.
    @Published private(set) var level: Double = 0

    private var recorder: AVAudioRecorder?
    private var meter: Timer?

    /// Starts recording; asks for the microphone the first time. Throws with a sentence you can act on.
    func start() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw NookError(tr("chat.compose.voice.noMic")) }
        default: throw NookError(tr("chat.compose.voice.noMic"))
        }
        let url = try ChatSendPrep.destination(name: tr("chat.compose.voice.fileName") + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: ChatVoiceOpus.sampleRate, AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else { throw NookError(tr("chat.compose.voice.failed")) }
        self.recorder = recorder
        recording = true
        started = Date()
        meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.measure() }
        }
    }

    private func measure() {
        guard let recorder, recorder.isRecording else { return }
        recorder.updateMeters()
        // -50 dB and below is silence.
        level = max(0, min(1, (Double(recorder.averagePower(forChannel: 0)) + 50) / 50))
    }

    /// Stops and hands over the recording as a voice message; nil when it was too short to send.
    func finish() async -> ChatAttachment? {
        guard let recorder else { return nil }
        let seconds = recorder.currentTime
        recorder.stop()
        clear()
        guard seconds >= 0.6 else {
            try? FileManager.default.removeItem(at: recorder.url)
            return nil
        }
        // The .m4a still goes when the Opus encoder is not there: a gateway with ffmpeg can turn it into a voice note.
        // Encoded off the main thread: a long note took long enough to freeze the chat.
        let source = recorder.url
        guard let ogg = await Task.detached(priority: .userInitiated, operation: { ChatVoiceOpus.convert(source) }).value else {
            return ChatAttachment(url: recorder.url, as: .voice, seconds: seconds)
        }
        try? FileManager.default.removeItem(at: recorder.url)
        return ChatAttachment(url: ogg, as: .voice, seconds: seconds)
    }

    /// Stops and throws the recording away.
    func cancel() {
        guard let recorder else { return }
        recorder.stop()
        recorder.deleteRecording()
        clear()
    }

    private func clear() {
        meter?.invalidate()
        meter = nil
        recorder = nil
        recording = false
        started = nil
        level = 0
    }
}

/// A recorded voice message turned into Ogg Opus: Core Audio's own Opus encoder makes the packets, `OggOpus` the file.
enum ChatVoiceOpus {
    /// Opus runs at 48 kHz; the recording is made at the same rate so it needs no resampling.
    static let sampleRate = 48_000.0

    /// The .ogg next to `source`, or nil when it cannot be made (no Opus encoder, an unreadable recording).
    static func convert(_ source: URL) -> URL? {
        guard let packets = encode(source), !packets.isEmpty else { return nil }
        let target = source.deletingPathExtension().appendingPathExtension("ogg")
        do {
            try OggOpus.file(packets: packets).write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    private static func encode(_ source: URL) -> [Data]? {
        guard let input = try? AVAudioFile(forReading: source), input.processingFormat.sampleRate == sampleRate,
              input.processingFormat.channelCount == 1, input.length > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)),
              (try? input.read(into: pcm)) != nil else { return nil }
        var description = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                                      mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
                                                      mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: input.processingFormat, to: opus) else { return nil }
        let output = AVAudioCompressedBuffer(format: opus, packetCapacity: 64,
                                             maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
        var packets: [Data] = []
        var fed = false
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return pcm
            }
            if status == .error { return nil }
            if let descriptions = output.packetDescriptions {
                for index in 0..<Int(output.packetCount) {
                    let packet = descriptions[index]
                    packets.append(Data(bytes: output.data.advanced(by: Int(packet.mStartOffset)), count: Int(packet.mDataByteSize)))
                }
            }
            if status != .haveData || output.packetCount == 0 { break }
        }
        return packets
    }
}

// MARK: - The buttons beside the field

/// "+" before the field: everything a chat can take besides text, as far as this chat's app can send it, in Nook's own
/// dropdown. Files and media on top as big tiles, then what you share from a form with a line on what it is, the
/// picture on the clipboard with its preview, and at the foot the reminder that files can also be dropped on the chat.
struct ChatAttachMenu: View {
    @ObservedObject var model: ChatComposerModel
    let sends: Set<ChatOutgoing.Kind>
    @State private var hovering = false

    var body: some View {
        ComposerDropdown(width: 288) {
            Image(icon: "plus")
                .font(NookTheme.font(13, .semibold))
                .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textSecondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(hovering ? NookTheme.smoke : .clear))
                .contentShape(Circle())
                .onHover { hovering = $0 }
                .animation(NookTheme.hover, value: hovering)
        } content: {
            ChatAttachPanel(model: model, sends: sends)
        }
        .composerTip(tr("chat.compose.attach"))
        .accessibilityLabel(tr("chat.compose.attach"))
    }
}

/// What the "+" opens, in its dropdown.
struct ChatAttachPanel: View {
    @ObservedObject var model: ChatComposerModel
    let sends: Set<ChatOutgoing.Kind>

    /// How many tiles there are: photo and video share one.
    private var tileCount: Int {
        [sends.contains(.photo) || sends.contains(.video), sends.contains(.file), sends.contains(.audio),
         sends.contains(.gif), sends.contains(.sticker)].count(where: { $0 })
    }

    private var hasMedia: Bool { tileCount > 0 }

    /// Rows that come out even: two tiles side by side, four as two by two, otherwise three to a row.
    private var tileColumns: Int { tileCount == 4 ? 2 : min(3, max(1, tileCount)) }

    private var hasShare: Bool {
        !sends.isDisjoint(with: [.poll, .location, .contact])
    }

    /// Files can be dropped on the chat (and pasted) whenever it takes any of them.
    private var takesFiles: Bool {
        !sends.isDisjoint(with: [.photo, .video, .file, .audio])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasMedia {
                DropdownHeader(title: tr("chat.compose.header"))
                DropdownTileGrid(columns: tileColumns) { mediaTiles }
                    .padding(.horizontal, NookTheme.Spacing.xs)
                    .padding(.bottom, NookTheme.Spacing.xs)
            }
            if hasShare {
                if hasMedia { DropdownDivider() }
                DropdownHeader(title: tr("chat.compose.shareHeader"))
                shareRows
            }
            if sends.contains(.photo), let picture = clipboardPicture {
                DropdownDivider()
                DropdownRow(title: tr("chat.compose.pastePicture"), detail: tr("chat.compose.pastePicture.detail"),
                            trailing: "⌘V", thumbnail: picture) {
                    _ = model.paste()
                }
            }
            if takesFiles {
                DropdownDivider()
                DropdownNote(symbol: "square.and.arrow.down", text: tr("chat.compose.dropHint", ChatComposerModel.maxFiles))
            }
        }
    }

    @ViewBuilder
    private var mediaTiles: some View {
        if sends.contains(.photo) || sends.contains(.video) {
            DropdownTile(symbol: "photo.on.rectangle.angled", title: tr("chat.compose.tile.photoVideo"), tint: NookTheme.textStrong) {
                pick(nil, [.image, .movie])
            }
        }
        if sends.contains(.file) {
            DropdownTile(symbol: "doc.fill", title: tr("chat.compose.tile.file"), tint: NookTheme.textStrong) {
                pick(.file, [])
            }
        }
        if sends.contains(.audio) {
            DropdownTile(symbol: "headphones", title: tr("chat.media.audio"), tint: NookTheme.textStrong) {
                pick(.audio, [.audio])
            }
        }
        if sends.contains(.gif) {
            DropdownTile(symbol: "play.square.stack.fill", title: tr("chat.media.gif"), tint: NookTheme.textStrong) {
                model.open(.gifs)
            }
        }
        if sends.contains(.sticker) {
            DropdownTile(symbol: "face.smiling.inverse", title: tr("chat.compose.tile.stickers"), tint: NookTheme.textStrong) {
                model.open(.stickers)
            }
        }
    }

    @ViewBuilder
    private var shareRows: some View {
        if sends.contains(.poll) {
            DropdownRow(symbol: "chart.bar.fill", title: tr("chat.compose.poll"), detail: tr("chat.compose.poll.detail"),
                        tile: NookTheme.textStrong) {
                model.open(.poll)
            }
        }
        if sends.contains(.location) {
            DropdownRow(symbol: "mappin.and.ellipse", title: tr("chat.compose.place"), detail: tr("chat.compose.place.detail"),
                        tile: NookTheme.textStrong) {
                model.open(.place)
            }
        }
        if sends.contains(.contact) {
            DropdownRow(symbol: "person.crop.circle.fill", title: tr("chat.compose.contact"),
                        detail: tr("chat.compose.contact.detail"), tile: NookTheme.textStrong) {
                // The panel looks them up itself as it opens (`ChatContactForm`).
                model.open(.contact)
            }
        }
    }

    /// The picture on the clipboard, read as the panel draws: only when there is one to paste.
    private var clipboardPicture: NSImage? {
        guard model.canPastePicture else { return nil }
        return NSImage(pasteboard: NSPasteboard.general)
    }

    /// The file picker opens once the dropdown has closed: run from inside the open popover, its modal loop hangs it.
    private func pick(_ kind: ChatMedia.Kind?, _ types: [UTType]) {
        DispatchQueue.main.async { model.choose(kind, types: types) }
    }
}

/// The smiley before the field: every emoji, put where you type.
struct ChatEmojiButton: View {
    @Binding var text: String
    @State private var picking = false
    /// Where the caret was when the picker opened, so an emoji goes in at the cursor and not at the end.
    @State private var anchor = CaretAnchor()

    /// The text view that had the caret and its selection; the picker takes the keyboard while it is open.
    final class CaretAnchor {
        weak var editor: NSTextView?
        var range = NSRange(location: NSNotFound, length: 0)
    }

    var body: some View {
        ToolbarIconButton("face.smiling", tr("chat.compose.emoji"), height: 26, width: 26, inComposer: true) {
            let editor = NSApp.keyWindow?.firstResponder as? NSTextView
            anchor.editor = editor
            anchor.range = editor?.selectedRange() ?? NSRange(location: NSNotFound, length: 0)
            picking = true
        }
        .popover(isPresented: $picking, arrowEdge: .top) {
            EmojiBrowser { emoji in insert(emoji) }
        }
    }

    private func insert(_ emoji: String) {
        let current = text as NSString
        guard let editor = anchor.editor, editor.string == text, anchor.range.location != NSNotFound,
              NSMaxRange(anchor.range) <= current.length else {
            text += emoji
            return
        }
        text = current.replacingCharacters(in: anchor.range, with: emoji)
        let caret = NSRange(location: anchor.range.location + (emoji as NSString).length, length: 0)
        anchor.range = caret
        DispatchQueue.main.async { editor.setSelectedRange(caret) }
    }
}

/// The microphone in place of send while nothing is typed, as in WhatsApp: a click starts a voice message.
struct ChatMicButton: View {
    @ObservedObject var recorder: ChatVoiceRecorder
    let failed: (Error) -> Void

    var body: some View {
        NookIconButton(systemName: "mic.fill", label: tr("chat.compose.voice"), size: ChatReplyField.buttonSide, inComposer: true) {
            Task { @MainActor in
                do { try await recorder.start() } catch { failed(error) }
            }
        }
    }
}

/// Stands in for the field while a voice message records: throw it away, how long it is and how loud, and send.
struct ChatRecordingBar: View {
    @ObservedObject var recorder: ChatVoiceRecorder
    let send: (ChatAttachment) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: NookTheme.Spacing.md) {
            ToolbarIconButton("trash", tr("chat.compose.voice.discard"), height: 28, width: 28) { recorder.cancel() }
            TimelineView(.nookTicks(every: 0.5)) { context in
                HStack(spacing: NookTheme.Spacing.sm) {
                    Circle()
                        .fill(NookTheme.coral)
                        .frame(width: 8, height: 8)
                        .opacity(reduceMotion ? 1 : 0.5 + 0.5 * recorder.level)
                    Text(clock(context.date))
                        .font(NookTheme.TextStyle.label.monospacedDigit())
                        .foregroundStyle(NookTheme.paper)
                }
            }
            LevelBars(level: recorder.level)
                .frame(maxWidth: .infinity, alignment: .leading)
            NookIconButton(systemName: "arrow.up", label: tr("chats.send"), filled: true, size: ChatReplyField.buttonSide) {
                Task { if let voice = await recorder.finish() { send(voice) } }
            }
        }
        .padding(.leading, NookTheme.Spacing.xs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tr("chat.compose.voice.recording"))
    }

    private func clock(_ now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(recorder.started ?? now))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// How loud the voice is: a row of bars that rise with it.
private struct LevelBars: View {
    let level: Double

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<18, id: \.self) { index in
                let wave = 0.35 + 0.65 * abs(sin(Double(index) * 1.7))
                Capsule()
                    .fill(NookTheme.textSecondary)
                    .frame(width: 3, height: 4 + 14 * CGFloat(level * wave))
            }
        }
        .frame(height: 18)
        .animation(NookTheme.hover, value: level)
        .accessibilityHidden(true)
    }
}

// MARK: - Above the field

/// A sticker or GIF the sticker panel offers: from this chat, or one you sent before.
struct ChatShelfItem: Equatable {
    var url: URL
    var gif: Bool
}

/// What waits above the field: the files about to go, and the panel that is open (a poll, a place, a contact, a
/// sticker). `send` sends one thing at once (a poll, a place, a contact, a sticker); the files go with the send button.
struct ChatComposerPanels: View {
    @ObservedObject var model: ChatComposerModel
    let sends: Set<ChatOutgoing.Kind>
    /// Stickers and GIFs from this chat, newest first, to send again.
    let chatStickers: [ChatShelfItem]
    let send: (ChatOutgoing) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            if model.batch.isActive {
                ChatSendBatchLine(batch: model.batch)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if let problem = model.problem {
                Text(problem)
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.coralSoft)
                    .lineLimit(2)
                    .padding(.horizontal, NookTheme.Spacing.xs)
            }
            switch model.panel {
            case .poll: ChatPollForm(model: model, send: send)
            case .place: ChatPlaceForm(model: model, send: send)
            case .contact: ChatContactForm(model: model, send: send)
            case .stickers: ChatStickerShelf(model: model, chatStickers: chatStickers, sends: sends, send: send)
            case .gifs: ChatGIFShelf(model: model, send: send)
            case nil: EmptyView()
            }
            // One file shows all there is to it in the preview over the chat; more are picked and removed here.
            if model.files.count > 1 || model.drop.open {
                ChatAttachmentTray(model: model, edits: model.edits, sends: sends)
            }
        }
        .animation(NookTheme.reveal, value: model.panel)
        .animation(NookTheme.reveal, value: model.batch)
        .animation(NookTheme.reveal, value: model.files)
        .animation(NookTheme.reveal, value: model.drop)
    }
}

/// Files on their way, one after another: how many of how many, the one going now, and a bar that fills as they go.
private struct ChatSendBatchLine: View {
    let batch: ChatSendBatch

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            HStack(spacing: NookTheme.Spacing.xs) {
                ProgressView().controlSize(.mini)
                Text(tr("chat.compose.sending", min(batch.done + 1, batch.total), batch.total))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textSecondary)
                    .monospacedDigit()
                if let converting = batch.converting {
                    Text(tr("chat.compose.converting", Int((converting * 100).rounded())))
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .monospacedDigit()
                } else if let current = batch.current {
                    Text(current)
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            ProgressView(value: batch.fraction)
                .progressViewStyle(.linear)
                .tint(NookTheme.iris)
                .controlSize(.mini)
        }
        .padding(.horizontal, NookTheme.Spacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tr("chat.compose.sending", min(batch.done + 1, batch.total), batch.total))
    }
}

/// The files about to go, as a row of thumbnails: a click shows one in the preview over the chat (`ChatAttachmentReview`),
/// whose header says what it is and what it goes as. The arrow keys in an empty field walk the row, too.
private struct ChatAttachmentTray: View {
    @ObservedObject var model: ChatComposerModel
    @ObservedObject var edits: ChatAttachmentEdits
    let sends: Set<ChatOutgoing.Kind>

    private static let slotID = "drop-slot"
    private static let side: CGFloat = 48

    var body: some View {
        let shown = edits.shown(in: model.files)?.id
        ScrollViewReader { proxy in
            GeometryReader { room in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: NookTheme.Spacing.sm) {
                        ForEach(model.files) { file in
                            ChatAttachmentThumb(file: file, side: Self.side, shown: shown == file.id,
                                                select: { edits.select(file.id) }, remove: { model.remove(file.id) })
                                .id(file.id)
                        }
                        if model.drop.hovering {
                            ComposerDropSlot(side: Self.side).id(Self.slotID)
                        }
                    }
                    .padding(.horizontal, NookTheme.Spacing.xs)
                    .frame(minWidth: room.size.width, minHeight: Self.side)
                }
            }
            .frame(height: Self.side)
            // With a full row the empty place, or the file the arrow keys went to, would be out of sight.
            .onChange(of: model.drop.hovering) { _, shown in
                if shown { proxy.scrollTo(Self.slotID, anchor: .trailing) }
            }
            .onChange(of: shown) { _, shown in
                if let shown { withAnimation(NookTheme.reveal) { proxy.scrollTo(shown) } }
            }
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

/// One file in the row. On the file already shown the pointer brings up a bin; the same spot picks any other file. A file that
/// just came to show keeps its bin back for a moment, so the second click of a double click, or a click too many after a
/// removal, does not throw it away.
private struct ChatAttachmentThumb: View {
    let file: ChatAttachment
    let side: CGFloat
    /// This is the file the preview shows.
    let shown: Bool
    let select: () -> Void
    let remove: () -> Void
    @State private var thumbnail: NSImage?
    @State private var hovering = false
    @State private var binReady = false

    private var bin: Bool { shown && hovering && binReady }
    private var shape: RoundedRectangle { NookTheme.shape(NookTheme.Radius.chip) }

    var body: some View {
        Button(action: bin ? remove : select) {
            preview
                .frame(width: side, height: side)
                .overlay {
                    if bin {
                        ZStack {
                            NookTheme.ink.opacity(0.6)
                            Image(icon: "trash")
                                .font(NookTheme.font(16, .medium))
                                .foregroundStyle(NookTheme.paper)
                        }
                        .transition(.opacity)
                    }
                }
                .clipShape(shape)
                .overlay { shape.strokeBorder(shown ? NookTheme.iris : .clear, lineWidth: 1.5) }
                .contentShape(shape)
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: bin)
        .nookTip(bin ? tr("chat.compose.remove") : file.name)
        .contextMenu { Button(tr("chat.compose.remove"), role: .destructive, action: remove) }
        .accessibilityLabel(file.name)
        .accessibilityAddTraits(shown ? .isSelected : [])
        .accessibilityAction(named: tr("chat.compose.remove"), remove)
        .task(id: file.path) { thumbnail = await ChatAttachmentThumbnail.make(file) }
        .task(id: shown) {
            binReady = false
            guard shown else { return }
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            if !Task.isCancelled { binReady = true }
        }
    }

    @ViewBuilder private var preview: some View {
        if let thumbnail {
            Image(nsImage: thumbnail).resizable().interpolation(.high).scaledToFill()
                .overlay(alignment: .bottomLeading) {
                    // A still of a video looks like a photo without this.
                    if file.kind == .video || file.kind == .gif {
                        Image(icon: ChatAttachmentThumbnail.symbol(file.kind))
                            .font(NookTheme.font(10, .semibold))
                            .foregroundStyle(NookTheme.paper)
                            .padding(NookTheme.Spacing.xxs)
                            .background(NookTheme.ink.opacity(0.6), in: shape)
                            .padding(NookTheme.Spacing.xxs)
                    }
                }
        } else {
            Image(icon: ChatAttachmentThumbnail.symbol(file.kind))
                .font(NookTheme.font(16, .medium))
                .foregroundStyle(NookTheme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(NookTheme.graphite)
        }
    }
}

/// What a file about to go goes as: a click offers the other kinds it can go as.
struct ChatAttachmentKindMenu: View {
    let file: ChatAttachment
    let kinds: [ChatMedia.Kind]
    let change: (ChatMedia.Kind) -> Void

    var body: some View {
        if kinds.count > 1 {
            Menu {
                ForEach(kinds, id: \.self) { kind in
                    Button { change(kind) } label: {
                        if kind == file.kind { Label(Self.title(kind), icon: "checkmark") } else { Text(Self.title(kind)) }
                    }
                }
            } label: {
                HStack(spacing: NookTheme.Spacing.xxs) {
                    Text(Self.title(file.kind))
                    Image(icon: "chevron.down").font(NookTheme.font(8, .bold))
                }
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.textSecondary)
            }
            .composerMenu()
        } else {
            Text(Self.title(file.kind))
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.textSecondary)
        }
    }

    static func title(_ kind: ChatMedia.Kind) -> String {
        switch kind {
        case .photo: return tr("whatsapp.file.photo")
        case .video: return tr("whatsapp.file.video")
        case .gif: return tr("chat.media.gif")
        case .sticker: return tr("chat.media.sticker")
        case .audio: return tr("chat.media.audio")
        case .voice: return tr("whatsapp.file.voice")
        case .file: return tr("whatsapp.file.document")
        }
    }
}

/// A small picture of a file about to go: the photo, a video's first frame, a document's first page.
@MainActor
enum ChatAttachmentThumbnail {
    static func make(_ file: ChatAttachment) async -> NSImage? {
        switch file.kind {
        case .photo, .sticker:
            return ChatMediaImages.image(file.url, side: 120)
        case .gif where ChatMediaImages.isPicture(file.url):
            return ChatMediaImages.image(file.url, side: 120)
        case .video, .gif:
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            guard let frame = try? await generator.image(at: .zero).image else { return nil }
            return NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        case .file:
            return NSWorkspace.shared.icon(forFile: file.path)
        default:
            return nil
        }
    }

    static func symbol(_ kind: ChatMedia.Kind) -> String { kind.symbol }
}

/// The frame of every panel above the field: what it is, a cross to close it, and its content.
private struct ChatComposePanel<Content: View>: View {
    let symbol: String
    let title: String
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.md) {
            HStack(spacing: NookTheme.Spacing.sm) {
                Image(icon: symbol)
                    .font(NookTheme.font(11, .semibold))
                    .foregroundStyle(NookTheme.textSecondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.paper)
                Spacer(minLength: NookTheme.Spacing.sm)
                ToolbarIconButton("xmark", tr("chat.compose.close"), close)
            }
            content
        }
        .padding(NookTheme.Spacing.md)
        .panelCard()
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .accessibilityElement(children: .contain)
    }
}

/// A one-line field inside a panel, as the draft panel's own.
private struct ChatPanelField: View {
    let prompt: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding? = nil
    var submit: () -> Void = {}

    var body: some View {
        Group {
            if let focused {
                field.focused(focused)
            } else {
                field
            }
        }
        .padding(.horizontal, NookTheme.Spacing.sm)
        .frame(minHeight: 28)
        .cardBackground(NookTheme.field, stroke: NookTheme.fieldStroke, radius: NookTheme.Radius.control)
    }

    private var field: some View {
        TextField("", text: $text, prompt: Text(prompt).foregroundStyle(NookTheme.textTertiary))
            .textFieldStyle(.plain)
            .font(NookTheme.TextStyle.detail)
            .foregroundStyle(NookTheme.paper)
            .onSubmit(submit)
    }
}

// MARK: Poll

private struct ChatPollForm: View {
    @ObservedObject var model: ChatComposerModel
    let send: (ChatOutgoing) -> Void
    @FocusState private var questionFocused: Bool

    var body: some View {
        ChatComposePanel(symbol: "chart.bar.xaxis", title: tr("chat.compose.poll"), close: { model.closePanel() }) {
            ChatPanelField(prompt: tr("chat.compose.poll.question"), text: $model.poll.question, focused: $questionFocused)
            ForEach(model.poll.options.indices, id: \.self) { index in
                HStack(spacing: NookTheme.Spacing.xs) {
                    ChatPanelField(prompt: tr("chat.compose.poll.option", index + 1), text: option(index))
                    if model.poll.options.count > ChatPollDraft.minOptions {
                        ToolbarIconButton("minus.circle", tr("chat.compose.remove")) { model.poll.options.remove(at: index) }
                    }
                }
            }
            Toggle(tr("chat.compose.poll.multiple"), isOn: $model.poll.multiple)
                .compactSwitch(.mini)
                .font(NookTheme.TextStyle.detail)
                .foregroundStyle(NookTheme.textSecondary)
            HStack(spacing: NookTheme.Spacing.sm) {
                if let problem = model.poll.problem, !model.poll.cleanQuestion.isEmpty {
                    Text(tr(problem, ChatPollDraft.maxOptions))
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(2)
                }
                Spacer(minLength: NookTheme.Spacing.sm)
                SmallPrimaryButton(title: tr("chats.send"), systemName: "arrow.up") { send(.poll(model.poll)) }
                    .disabled(model.poll.problem != nil)
            }
        }
        .onAppear { questionFocused = true }
    }

    /// An option's field: typing in the last one adds an empty one under it, up to twelve.
    private func option(_ index: Int) -> Binding<String> {
        Binding(get: { model.poll.options.indices.contains(index) ? model.poll.options[index] : "" },
                set: { value in
                    guard model.poll.options.indices.contains(index) else { return }
                    model.poll.options[index] = value
                    model.poll = model.poll.withSpareOption()
                })
    }
}

// MARK: Place

private struct ChatPlaceForm: View {
    @ObservedObject var model: ChatComposerModel
    let send: (ChatOutgoing) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        ChatComposePanel(symbol: "mappin.and.ellipse", title: tr("chat.compose.place"), close: { model.closePanel() }) {
            HStack(spacing: NookTheme.Spacing.xs) {
                ChatPanelField(prompt: tr("chat.compose.place.prompt"), text: $model.placeQuery, focused: $focused) { lookUp() }
                if model.lookingUp {
                    ProgressView().controlSize(.small)
                } else {
                    ToolbarIconButton("return", tr("chat.compose.place.search")) { lookUp() }
                }
            }
            if model.places.isEmpty {
                Text(tr("chat.compose.place.hint"))
                    .font(NookTheme.TextStyle.caption)
                    .foregroundStyle(NookTheme.textTertiary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.places.enumerated()), id: \.offset) { index, place in
                        if index > 0 { NookRowSeparator() }
                        ChatPickRow(symbol: "mappin.circle.fill", title: place.title,
                                    detail: place.address.isEmpty || place.address == place.title ? place.coordinates : place.address) {
                            send(.location(place))
                        }
                    }
                }
            }
        }
        .onAppear { focused = true }
    }

    private func lookUp() {
        Task { await model.lookUpPlace() }
    }
}

// MARK: Contact

private struct ChatContactForm: View {
    @ObservedObject var model: ChatComposerModel
    let send: (ChatOutgoing) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        ChatComposePanel(symbol: "person.crop.circle", title: tr("chat.compose.contact"), close: { model.closePanel() }) {
            NookSearchField(prompt: tr("chat.compose.contact.search"), text: $model.contactQuery, style: .inline, focus: $focused)
            if model.contactsDenied {
                Text(tr("chat.compose.contact.denied"))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.contacts.isEmpty {
                ListEmptyNote(tr("chat.compose.contact.none"))
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(model.contacts.enumerated()), id: \.offset) { index, card in
                            if index > 0 { NookRowSeparator() }
                            ChatPickRow(symbol: "person.crop.circle.fill", title: card.name, detail: card.phone) {
                                send(.contact(card))
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
        }
        .onAppear { focused = true }
        // Typing waits a moment before looking up, as the GIF panel does; opening lists them at once. A newer query
        // cancels the one before, so an older answer never lands after a newer one.
        .task(id: model.contactQuery) {
            if !model.contactQuery.isEmpty { try? await Task.sleep(nanoseconds: 150_000_000) }
            guard !Task.isCancelled else { return }
            await model.lookUpContacts()
        }
    }
}

/// A row to pick in a panel (a place, a contact): a click sends it.
private struct ChatPickRow: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: NookTheme.Spacing.md) {
                Image(icon: symbol)
                    .font(NookTheme.font(16))
                    .foregroundStyle(NookTheme.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(NookTheme.TextStyle.label)
                        .foregroundStyle(NookTheme.paper)
                        .lineLimit(1)
                    Text(detail)
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: NookTheme.Spacing.sm)
                Image(icon: "arrow.up.circle.fill")
                    .font(NookTheme.font(15))
                    .foregroundStyle(hovering ? NookTheme.paper : NookTheme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, NookTheme.Spacing.sm)
            .padding(.horizontal, NookTheme.Spacing.xs)
            .roundedBackground(NookTheme.rowFill(selected: false, hovering: hovering, rest: .clear), radius: NookTheme.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .accessibilityLabel(tr("chat.compose.sendThis", title))
    }
}

// MARK: Stickers and GIFs

/// Stickers and GIFs to send with one click: the ones in this chat and the ones you sent before, and a picture or GIF
/// of your own from a file.
private struct ChatStickerShelf: View {
    @ObservedObject var model: ChatComposerModel
    let chatStickers: [ChatShelfItem]
    let sends: Set<ChatOutgoing.Kind>
    let send: (ChatOutgoing) -> Void

    private static let cell: CGFloat = 64
    private let columns = [GridItem(.adaptive(minimum: ChatStickerShelf.cell, maximum: ChatStickerShelf.cell), spacing: NookTheme.Spacing.sm)]

    /// The ones you sent first, then this chat's; a GIF only where this app can send one.
    private var items: [ChatShelfItem] {
        var seen = Set<String>()
        let sent = ChatStickers.recent().map { ChatShelfItem(url: $0, gif: ChatStickers.isGIF($0)) }
        return (sent + chatStickers).filter { (!$0.gif || sends.contains(.gif)) && seen.insert($0.url.path).inserted }
    }

    var body: some View {
        ChatComposePanel(symbol: "face.smiling.inverse", title: tr("chat.compose.stickers"), close: { model.closePanel() }) {
            if items.isEmpty {
                ListEmptyNote(tr("chat.compose.stickers.none"))
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: NookTheme.Spacing.sm) {
                        ForEach(items, id: \.url.path) { item in
                            ChatStickerCell(url: item.url, side: Self.cell) { pick(item) }
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
            HStack(spacing: NookTheme.Spacing.sm) {
                if sends.contains(.sticker) {
                    SmallGhostButton(title: tr("chat.compose.stickers.fromFile")) {
                        model.choose(.sticker, types: [.image])
                    }
                }
                if sends.contains(.gif) {
                    SmallGhostButton(title: tr("chat.compose.stickers.gifFromFile")) {
                        model.choose(.gif, types: [.gif, .mpeg4Movie, .quickTimeMovie])
                    }
                }
            }
        }
    }

    /// One click sends it: a sticker as a sticker, a GIF as a GIF.
    private func pick(_ item: ChatShelfItem) {
        guard let file = ChatAttachment(url: item.url, as: item.gif ? .gif : .sticker) else { return }
        send(.file(file))
    }
}

// MARK: GIFs from GIPHY

extension Giphy {
    /// Your own GIPHY API key from Settings › Connections, else Nook's.
    static var key: String? { key(own: ownKey) }
    /// The key you added yourself in Settings › Connections; nil when Nook's own is used.
    static var ownKey: String? { CloudHelp.secret(keyAccount) }
}

/// GIFs to send with one click, as in WhatsApp: GIPHY's trending ones, or the ones matching what you type. Without a GIPHY
/// key it says where to add one; a GIF from a file can go either way.
private struct ChatGIFShelf: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var model: ChatComposerModel
    let send: (ChatOutgoing) -> Void
    @FocusState private var focused: Bool

    private static let cell = CGSize(width: 96, height: 72)
    private let columns = [GridItem(.adaptive(minimum: ChatGIFShelf.cell.width, maximum: ChatGIFShelf.cell.width),
                                    spacing: NookTheme.Spacing.sm)]

    var body: some View {
        ChatComposePanel(symbol: "play.square.stack", title: tr("chat.media.gif"), close: { model.closePanel() }) {
            if Giphy.key == nil {
                Text(tr("chat.compose.gifs.noKey"))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                SmallPrimaryButton(title: tr("chat.compose.gifs.addKey")) { app.openSettings(section: .chats) }
            } else {
                NookSearchField(prompt: tr("chat.compose.gifs.search"), text: $model.gifQuery, style: .inline, focus: $focused)
                results
            }
            HStack(spacing: NookTheme.Spacing.sm) {
                SmallGhostButton(title: tr("chat.compose.stickers.gifFromFile")) {
                    model.choose(.gif, types: [.gif, .mpeg4Movie, .quickTimeMovie])
                }
                Spacer(minLength: NookTheme.Spacing.sm)
                if Giphy.key != nil {
                    Text(tr("chat.compose.gifs.poweredBy"))
                        .font(NookTheme.TextStyle.caption)
                        .foregroundStyle(NookTheme.textTertiary)
                }
            }
        }
        .onAppear { focused = true }
        // Typing waits a moment before searching, so each word does not ask GIPHY again; opening loads the trending ones.
        .task(id: model.gifQuery) {
            if !model.gifQuery.isEmpty { try? await Task.sleep(nanoseconds: 350_000_000) }
            guard !Task.isCancelled else { return }
            await model.lookUpGIFs()
        }
    }

    @ViewBuilder private var results: some View {
        if model.gifs.isEmpty {
            if model.gifsLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if let problem = model.gifProblem {
                ListEmptyNote(problem)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: NookTheme.Spacing.sm) {
                    ForEach(model.gifs) { gif in
                        ChatGIFCell(gif: gif, size: Self.cell, fetching: model.fetchingGIF == gif.id) { pick(gif) }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
    }

    /// One click fetches the GIF and sends it as a GIF.
    private func pick(_ gif: GiphyGIF) {
        guard model.fetchingGIF == nil else { return }
        Task { @MainActor in
            if let file = await model.file(for: gif) { send(.file(file)) }
        }
    }
}

private struct ChatGIFCell: View {
    let gif: GiphyGIF
    let size: CGSize
    let fetching: Bool
    let action: () -> Void
    @State private var preview: URL?
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                NookTheme.shape(NookTheme.Radius.card)
                    .fill(hovering ? NookTheme.smoke : NookTheme.graphite)
                if let preview {
                    AnimatedPicture(url: preview)
                }
                if fetching {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: size.width, height: size.height)
            .roundedClip(NookTheme.Radius.card)
            .hoverLift(hovering, scale: 1.04)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .task(id: gif.id) { preview = await ChatComposerModel.preview(gif) }
        .accessibilityLabel(gif.title.isEmpty ? tr("chat.media.gif") : gif.title)
    }
}

private struct ChatStickerCell: View {
    let url: URL
    let side: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if let image = ChatMediaImages.image(url, side: side * 2) {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                } else {
                    Image(icon: "play.square.stack")
                        .font(NookTheme.font(18))
                        .foregroundStyle(NookTheme.textSecondary)
                }
            }
            .frame(width: side, height: side)
            .roundedBackground(hovering ? NookTheme.smoke : NookTheme.graphite, radius: NookTheme.Radius.card)
            .hoverLift(hovering, scale: 1.04)
            .contentShape(Rectangle())
        }
        .buttonStyle(.nookPlain)
        .onHover { hovering = $0 }
        .animation(NookTheme.hover, value: hovering)
        .accessibilityLabel(tr("chat.compose.sendSticker"))
    }
}
