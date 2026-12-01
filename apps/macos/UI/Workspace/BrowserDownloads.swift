import AppKit
import SwiftUI
import WebKit

/// The files you download in Nook's browser. They go to the Downloads folder (`BrowserDownloadName`). While one runs,
/// and for a while after it ended, a button in the browser's toolbar shows it; the list is always under the toolbar's
/// "…" menu, where a finished one opens with a click.
@MainActor
final class BrowserDownloads: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = BrowserDownloads()

    struct Item: Identifiable, Equatable {
        enum State: Equatable { case running, finished, failed, cancelled }
        let id: UUID
        var name: String
        var file: URL?
        var fraction: Double?
        var state: State
    }

    @Published private(set) var items: [Item] = []
    private var downloads: [ObjectIdentifier: (id: UUID, download: WKDownload, watch: NSKeyValueObservation)] = [:]

    /// A download ended (finished or failed) that you have not looked at yet: the toolbar keeps its button until you
    /// open its menu, or for `newsLasts` once nothing runs, so you can open the file right away.
    @Published private(set) var news: Item.State?
    private var newsTimer: Task<Void, Never>?
    static let newsLasts: Duration = .seconds(60)

    var running: Bool { items.contains { $0.state == .running } }

    /// How far the running downloads are together (0...1), nil while none of them knows its size.
    var progress: Double? {
        let fractions = items.filter { $0.state == .running }.compactMap(\.fraction)
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0, +) / Double(fractions.count)
    }

    /// The toolbar shows its downloads button: something runs, or just ended.
    var showsButton: Bool { running || news != nil }

    /// You looked at the downloads: the ended ones are no news anymore.
    func seen() {
        newsTimer?.cancel()
        news = nil
    }

    /// How a page's answer is shown: a file the browser cannot show, or one the site sends as an attachment, downloads.
    static func policy(for response: WKNavigationResponse) -> WKNavigationResponsePolicy {
        if !response.canShowMIMEType { return .download }
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            return .download
        }
        return .allow
    }

    /// A download started in a tab or a page's window: from here on it is followed here.
    func track(_ download: WKDownload) {
        let id = UUID()
        download.delegate = self
        let name = download.originalRequest?.url?.lastPathComponent ?? ""
        items.insert(Item(id: id, name: name, file: nil, fraction: nil, state: .running), at: 0)
        let watch = download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.totalUnitCount > 0 ? progress.fractionCompleted : nil
            Task { @MainActor in self?.update(id) { $0.fraction = fraction } }
        }
        downloads[ObjectIdentifier(download)] = (id, download, watch)
    }

    func cancel(_ id: UUID) {
        guard let entry = downloads.values.first(where: { $0.id == id }) else { return }
        entry.download.cancel { _ in }
        finish(entry.download, as: .cancelled)
    }

    func open(_ item: Item) {
        guard let file = item.file else { return }
        NSWorkspace.shared.open(file)
    }

    func reveal(_ item: Item) {
        guard let file = item.file else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    func openFolder() {
        if let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            NSWorkspace.shared.open(folder)
        }
    }

    /// Takes the finished, failed and stopped downloads off the list; the files stay.
    func clearFinished() {
        items.removeAll { $0.state != .running }
    }

    // MARK: WKDownloadDelegate

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return nil }
        let file = BrowserDownloadName.destination(for: suggestedFilename, in: folder) {
            FileManager.default.fileExists(atPath: $0.path)
        }
        if let id = downloads[ObjectIdentifier(download)]?.id {
            update(id) {
                $0.name = file.lastPathComponent
                $0.file = file
            }
        }
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        if let file = downloads[ObjectIdentifier(download)].flatMap({ entry in items.first { $0.id == entry.id }?.file }) {
            // The Downloads stack in the Dock bounces, as it does for Safari's downloads.
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: file.path)
        }
        finish(download, as: .finished)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let cancelled = (error as NSError).code == NSURLErrorCancelled
        finish(download, as: cancelled ? .cancelled : .failed)
    }

    private func finish(_ download: WKDownload, as state: Item.State) {
        guard let entry = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        entry.watch.invalidate()
        update(entry.id) {
            $0.state = state
            if state == .finished { $0.fraction = 1 }
        }
        // A stopped download is your own doing and no news; a failure outweighs a success.
        guard state != .cancelled else { return }
        if news != .failed { news = state }
        newsTimer?.cancel()
        newsTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.newsLasts)
            guard !Task.isCancelled, let self, !self.running else { return }
            self.news = nil
        }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }
}

/// The downloads button in the browser's toolbar, there only when it has something to say: while a download runs (a ring
/// that fills with its progress), and after one ended (a check, or a warning when it failed) until you open its menu or
/// a minute passed. At other times the downloads are under the toolbar's "…" menu (`BrowserMoreMenu`).
struct BrowserDownloadsButton: View {
    @ObservedObject private var downloads = BrowserDownloads.shared
    @State private var hovering = false

    var body: some View {
        Group { button }
            .animation(NookTheme.reveal, value: downloads.showsButton)
    }

    @ViewBuilder
    private var button: some View {
        if downloads.showsButton {
            ComposerDropdown(width: 320) {
                icon
                    .frame(width: 24, height: 24)
                    .roundedBackground(hovering ? WS.subtle : Color.clear, radius: NookTheme.Radius.control)
                    .contentShape(Rectangle())
                    .onHover { hovering = $0 }
                    .nookTip(tr("browser.downloads.title"))
                    .accessibilityLabel(tr("browser.downloads.title"))
            } content: {
                DropdownHeader(title: tr("browser.downloads.title"))
                BrowserDownloadsList()
                    // Closing the menu is looking at them: the button goes once nothing runs.
                    .onDisappear { downloads.seen() }
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var icon: some View {
        if downloads.running {
            ZStack {
                Circle().stroke(NookTheme.iris.opacity(0.25), lineWidth: 1.5)
                Circle()
                    .trim(from: 0, to: downloads.progress ?? 0.1)
                    .stroke(NookTheme.iris, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(icon: "arrow.down")
                    .font(NookTheme.font(8, .bold))
                    .foregroundStyle(NookTheme.iris)
            }
            .frame(width: 14, height: 14)
            .animation(NookTheme.hover, value: downloads.progress)
        } else {
            let failed = downloads.news == .failed
            Image(icon: failed ? "exclamationmark.circle" : "checkmark.circle")
                .font(NookTheme.font(11, .medium))
                .foregroundStyle(failed ? NookTheme.coral : NookTheme.iris)
        }
    }
}

/// The downloads, newest first, then the way to their folder and to clear the finished ones: in the downloads button's
/// menu and in the toolbar's "…" menu.
struct BrowserDownloadsList: View {
    @ObservedObject private var downloads = BrowserDownloads.shared

    var body: some View {
        ForEach(downloads.items) { item in
            BrowserDownloadRow(item: item)
        }
        DropdownDivider()
        DropdownRow(symbol: "folder", title: tr("browser.downloads.openFolder")) { downloads.openFolder() }
        if downloads.items.contains(where: { $0.state != .running }) {
            DropdownRow(symbol: "xmark.circle", title: tr("browser.downloads.clear"), staysOpen: true) {
                downloads.clearFinished()
            }
        }
    }
}

/// One download: its name and how far it is. A click opens a finished file; the button at the end stops a running
/// download or shows a finished one in the Finder.
private struct BrowserDownloadRow: View {
    let item: BrowserDownloads.Item
    @Environment(\.closeDropdown) private var close
    @State private var hovering = false

    private var status: String {
        switch item.state {
        case .running:
            return item.fraction.map { tr("browser.downloads.progress", Int(($0 * 100).rounded())) } ?? tr("browser.downloads.running")
        case .finished: return tr("browser.downloads.finished")
        case .failed: return tr("browser.downloads.failed")
        case .cancelled: return tr("browser.downloads.cancelled")
        }
    }

    var body: some View {
        HStack(spacing: NookTheme.Spacing.sm) {
            Button {
                guard item.state == .finished else { return }
                close()
                BrowserDownloads.shared.open(item)
            } label: {
                HStack(spacing: NookTheme.Spacing.sm) {
                    Image(icon: item.state == .failed ? "exclamationmark.triangle" : "doc")
                        .font(NookTheme.TextStyle.detail)
                        .foregroundStyle(item.state == .failed ? NookTheme.coral : NookTheme.textTertiary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: item.name.isEmpty ? tr("browser.downloads.untitled") : item.name)
                            .font(NookTheme.TextStyle.body)
                            .foregroundStyle(item.state == .finished || item.state == .running ? NookTheme.paper : NookTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(status)
                            .font(NookTheme.TextStyle.detail)
                            .foregroundStyle(NookTheme.textTertiary)
                    }
                    Spacer(minLength: NookTheme.Spacing.xs)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.nookPlain)
            if item.state == .running {
                ToolbarIconButton("xmark", tr("browser.downloads.stop"), height: 22, width: 22) {
                    BrowserDownloads.shared.cancel(item.id)
                }
            } else if item.state == .finished {
                ToolbarIconButton("magnifyingglass", tr("browser.downloads.reveal"), height: 22, width: 22) {
                    close()
                    BrowserDownloads.shared.reveal(item)
                }
            }
        }
        .padding(.leading, NookTheme.Spacing.md)
        .padding(.trailing, NookTheme.Spacing.xs)
        .frame(minHeight: 36)
        .roundedBackground(hovering ? DropdownStyle.hover : .clear, radius: NookTheme.Radius.chip)
        .onHover { hovering = $0 }
    }
}
