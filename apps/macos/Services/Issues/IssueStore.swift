import Foundation

/// The issues of every source that is set up, for the Issues page, the phone, and the notice when one is assigned to you.
/// Reads all sources at once (see IssueSources), keeps the last list on disk so the page shows at once, and keeps the
/// filter and saved views across launches. A source that fails keeps its issues from before and says why.
@MainActor
final class IssueStore: ObservableObject {
    static let shared = IssueStore()

    /// Every issue, each once, open first and newest change first.
    @Published private(set) var issues: [TrackedIssue] = []
    /// One entry per source that is set up, with its error when the last read failed.
    @Published private(set) var statuses: [IssueRead] = []
    @Published private(set) var loaded = false
    /// Whether any source is set up.
    @Published private(set) var available = false
    /// A spinner for a refresh you asked for, or while there is nothing to show yet; the quiet reads show none.
    @Published private(set) var showsProgress = false
    @Published private(set) var lastRead: Date?
    @Published var filter: IssueFilter { didSet { if filter != oldValue { defaults.setEncoded(filter, forKey: Self.filterKey) } } }
    @Published var savedViews: [IssueSavedView] {
        didSet { if savedViews != oldValue { defaults.setEncoded(savedViews, forKey: Self.viewsKey) } }
    }

    /// An issue to open on the page (a notice's View): the page takes it and clears it.
    @Published var requestedIssueID: String?

    /// Issues newly assigned to you, after a read that found them (`IssueAssignments`). Set by the app.
    var onNewlyAssigned: (([TrackedIssue]) -> Void)?

    /// Whether an issue newly assigned to you raises a notice (Settings › Pull requests › Issues). On by default.
    static let notifyKey = "issues.notifyAssigned"
    static var notifiesAssigned: Bool { UserDefaults.standard.object(forKey: notifyKey) as? Bool ?? true }

    private var loading = false
    private var again = false
    private var fetchedAt = Date.distantPast
    private var byTarget: [String: [TrackedIssue]] = [:]
    private var quietLoop: Task<Void, Never>?
    private let defaults: UserDefaults
    private let file = NookPaths.supportDirectory.appendingPathComponent("issues.json")
    private static let filterKey = "issues.filter.v1"
    private static let viewsKey = "issues.views.v1"
    private static let knownKey = "issues.knownAssigned.v1"
    private static let staleAfter: TimeInterval = 60
    /// While the page is closed: a read every ten minutes at most, for the notice.
    private static let backgroundInterval: TimeInterval = 600

    private struct Saved: Codable {
        var byTarget: [String: [TrackedIssue]]
        var read: Date?
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func decoded<Value: Decodable>(_ type: Value.Type, _ key: String) -> Value? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        filter = decoded(IssueFilter.self, Self.filterKey) ?? IssueFilter()
        savedViews = decoded([IssueSavedView].self, Self.viewsKey) ?? []
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            byTarget = saved.byTarget
            issues = TrackedIssue.sorted(TrackedIssue.merged(saved.byTarget.keys.sorted().flatMap { saved.byTarget[$0] ?? [] }))
            lastRead = saved.read
            loaded = !issues.isEmpty
        }
    }

    /// The issue with this id, if the list has it.
    func issue(id: String) -> TrackedIssue? { issues.first { $0.id == id } }

    /// Reads now and then while the page is closed, from launch on, so an issue assigned to you is noticed. Sleeps the
    /// whole interval in between: one wake-up and one request per source every ten minutes at most, and none without a
    /// source.
    func followInBackground() {
        guard quietLoop == nil else { return }
        quietLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.backgroundInterval * EnergyMonitor.shared.plan.slowdown))
                guard let self, EnergyMonitor.shared.plan.pace != .paused else { continue }
                await self.refresh(quiet: true)
            }
        }
    }

    /// Reads every source when the list is stale (or always with `force`). A `quiet` read changes nothing that is shown
    /// unless the answer did.
    func refresh(force: Bool = false, quiet: Bool = false) async {
        let targets = IssueSources.targets
        let isAvailable = !targets.isEmpty
        if available != isAvailable { available = isAvailable }
        guard isAvailable else {
            if !loaded { loaded = true }
            if !issues.isEmpty || !statuses.isEmpty {
                issues = []
                statuses = []
                byTarget = [:]
                try? FileManager.default.removeItem(at: file)
            }
            return
        }
        if loading {
            if force { again = true }
            return
        }
        guard force || Date().timeIntervalSince(fetchedAt) > Self.staleAfter else { return }
        loading = true
        let progress = !quiet && (force || issues.isEmpty)
        if showsProgress != progress { showsProgress = progress }
        let reads = await IssueSources.readAll(targets)
        loading = false
        fetchedAt = Date()
        if !loaded { loaded = true }
        apply(reads, targets: targets)
        if showsProgress { showsProgress = false }
        if again {
            again = false
            await refresh(force: true)
        }
    }

    private func apply(_ reads: [IssueRead], targets: [IssueReadTarget]) {
        let ids = Set(targets.map(\.id))
        var next = byTarget.filter { ids.contains($0.key) }
        for read in reads where read.error == nil { next[read.targetID] = read.issues }
        let statusList = reads.map { read -> IssueRead in
            var status = read
            status.issues = []
            return status
        }
        if statusList != statuses { statuses = statusList }
        let merged = TrackedIssue.sorted(TrackedIssue.merged(targets.flatMap { next[$0.id] ?? [] }))
        if reads.contains(where: { $0.error == nil }) { lastRead = Date() }
        noticeAssignments(merged, failed: Set(reads.filter { $0.error != nil }.map(\.source)))
        guard next != byTarget || merged != issues else { return }
        byTarget = next
        issues = merged
        save()
    }

    /// Compares the issues assigned to you with the last read, and hands the new ones on (when the setting is on).
    private func noticeAssignments(_ current: [TrackedIssue], failed: Set<IssueSource>) {
        let known = defaults.stringArray(forKey: Self.knownKey).map(Set.init)
        let fresh = IssueAssignments.newlyAssigned(current, known: known).filter { !failed.contains($0.source) }
        let remembered = IssueAssignments.remembered(current, known: known, failedSources: failed)
        if remembered != known { defaults.set(remembered.sorted(), forKey: Self.knownKey) }
        if !fresh.isEmpty, Self.notifiesAssigned { onNewlyAssigned?(fresh) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Saved(byTarget: byTarget, read: lastRead)) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Keeps the current filter under a name; one of the same name is replaced.
    func saveView(named name: String) {
        savedViews = IssueSavedView.adding(IssueSavedView(name: name, filter: filter), to: savedViews)
    }

    func deleteView(_ id: UUID) {
        savedViews.removeAll { $0.id == id }
    }
}
