import SwiftUI

/// The one icon and color each pull request status gets, wherever it shows: list rows, tabs, the side panel, the pull
/// request page, its timeline, the filters, menus and actions. Ask here instead of naming a symbol or a color by hand,
/// so a status never looks different in two places.
///
/// Colors carry one meaning each: mint is good to go, amber waits on you, coral is broken (closed takes the softer
/// coral), violet is merged, grey has nothing to do yet. A state uses Nook's own drawn marks (`PullRequestStateGlyph`,
/// as `nook.pr.<glyph>` names that `NookSymbol` draws); checks are filled circles and reviews a seal or a speech bubble,
/// so a review never looks like a check.
enum PullRequestIcon {
    // MARK: State

    /// The state's mark by name, for views that take a symbol name (`NookSymbol`, `DropdownRow`, the timeline).
    static func symbol(_ glyph: PullRequestBadge.Glyph) -> String { "nook.pr." + glyph.rawValue }

    static func tint(_ glyph: PullRequestBadge.Glyph) -> Color {
        switch glyph {
        case .open: return NookTheme.mint
        case .draft: return NookTheme.textSecondary
        case .conflict: return NookTheme.coral
        case .merged: return NookTheme.violet
        case .closed: return NookTheme.coralSoft
        case .stack: return NookTheme.amber
        }
    }

    /// Pull requests in general (navigation, Create PR, a `#` suggestion, a link whose state is unknown): the open mark
    /// without a state color.
    static let generic = "nook.pr.open"

    // MARK: Checks

    static func symbol(_ outcome: PullRequestCheck.Outcome) -> String {
        switch outcome {
        case .passing: return "checkmark.circle.fill"
        case .failing: return "xmark.circle.fill"
        case .pending: return "smallcircle.filled.circle"
        case .skipped: return "minus.circle.fill"
        }
    }

    /// Running checks wait on CI, not on you: grey, never amber.
    static func tint(_ outcome: PullRequestCheck.Outcome) -> Color {
        switch outcome {
        case .passing: return NookTheme.mint
        case .failing: return NookTheme.coral
        case .pending: return NookTheme.textSecondary
        case .skipped: return NookTheme.textTertiary
        }
    }

    // MARK: Reviews

    enum Review {
        case approved, changesRequested, required, noReviews, commented, dismissed
    }

    static func symbol(_ review: Review) -> String {
        switch review {
        case .approved: return "checkmark.seal.fill"
        case .changesRequested: return "exclamationmark.bubble.fill"
        case .required: return "eye"
        case .noReviews: return "circle.slash"
        case .commented: return "text.bubble"
        case .dismissed: return "xmark.bubble"
        }
    }

    static func tint(_ review: Review) -> Color {
        switch review {
        case .approved: return NookTheme.mint
        case .changesRequested: return NookTheme.amber
        case .required, .commented: return NookTheme.textSecondary
        case .noReviews, .dismissed: return NookTheme.textTertiary
        }
    }

    // MARK: What holds the merge back

    /// Branch protection blocks the merge.
    static let blocked = "lock.fill"
    /// The branch is behind its base; also the Update branch action.
    static let behind = "arrow.triangle.2.circlepath"
    /// Both wait on you.
    static let blockerTint = NookTheme.amber
}

extension PullRequestIcon {
    // MARK: Merge status

    /// A merge status wears the mark of what it stands for: a state's own, a check's, or what holds the merge back.
    static func symbol(status: PullRequestMergeStatus) -> String {
        switch status {
        case .open, .ready: return symbol(PullRequestBadge.Glyph.open)
        case .draft: return symbol(PullRequestBadge.Glyph.draft)
        case .conflict: return symbol(PullRequestBadge.Glyph.conflict)
        case .merged: return symbol(PullRequestBadge.Glyph.merged)
        case .closed: return symbol(PullRequestBadge.Glyph.closed)
        case .checking, .checksRunning: return symbol(PullRequestCheck.Outcome.pending)
        case .checksFailing: return symbol(PullRequestCheck.Outcome.failing)
        case .blocked: return blocked
        case .behind: return behind
        case .autoMerge: return "bolt.fill"
        }
    }

    static func tint(status: PullRequestMergeStatus) -> Color {
        switch status {
        case .open, .ready, .autoMerge: return NookTheme.mint
        case .draft, .checking, .checksRunning: return NookTheme.textSecondary
        case .blocked, .behind: return blockerTint
        case .conflict, .checksFailing: return NookTheme.coral
        case .merged: return NookTheme.violet
        case .closed: return NookTheme.coralSoft
        }
    }
}

extension PullRequestMergeStatus {
    /// A few words ("Ready to merge", "Behind main", "Checks failing").
    var word: String {
        switch self {
        case .open: return tr("agents.pr.state.open")
        case .ready: return tr("agents.pr.status.ready")
        case .checking: return tr("agents.pr.blocker.checking")
        case .checksRunning: return tr("agents.pr.blocker.checksRunning")
        case .checksFailing: return tr("agents.pr.blocker.unstable")
        case .blocked: return tr("agents.pr.blocker.blocked")
        case .behind(let base): return tr("agents.pr.blocker.behind", base)
        case .autoMerge: return tr("agents.pr.status.autoMerge")
        case .conflict: return tr("inbox.pr.state.conflict")
        case .draft: return tr("agents.pr.state.draft")
        case .merged: return tr("agents.pr.state.merged")
        case .closed: return tr("agents.pr.state.closed")
        }
    }
}

extension PullRequestBadge.Glyph {
    /// The mark for a pull request page's state: an open one that conflicts with its base wears the conflict mark.
    init(_ state: PullRequestDetail.State, conflicted: Bool) {
        switch state {
        case .open: self = conflicted ? .conflict : .open
        case .draft: self = .draft
        case .merged: self = .merged
        case .closed: self = .closed
        }
    }
}

extension PullRequestItem {
    /// The mark for this pull request's state, as its tab and row show it: a conflict wears the conflict mark.
    var stateGlyph: PullRequestBadge.Glyph {
        switch state {
        case .merged: return .merged
        case .closed: return .closed
        case .open: return conflict ? .conflict : draft ? .draft : .open
        }
    }

    /// The review decision as its icon shows it; nil when there is none to show.
    var reviewIcon: PullRequestIcon.Review? {
        switch review {
        case .approved: return .approved
        case .changesRequested: return .changesRequested
        case .required: return .required
        case .none: return nil
        }
    }

    /// The checks as their icon shows them; nil while unknown.
    var checkOutcome: PullRequestCheck.Outcome? { PullRequestCheck.Outcome(ci) }
}

extension PullRequestCheck.Outcome {
    /// A list row's checks as their icon shows them; nil while unknown.
    init?(_ ci: PullRequestItem.CI) {
        switch ci {
        case .passing: self = .passing
        case .failing: self = .failing
        case .pending: self = .pending
        case .unknown: return nil
        }
    }
}

/// A pull request's state mark in the state's color. `.inline` (12 pt) for rows, pills, tabs and menus; `.header`
/// (16 pt) for a list row's lead and a page header. `tinted: false` takes the color around it (a section title).
struct PullRequestStateIcon: View {
    enum Size {
        case inline, header

        var points: CGFloat { self == .inline ? 12 : 16 }
        /// A small mark wants a heavier line to read as the same weight.
        var lineWidth: CGFloat { self == .inline ? 1.6 : 1.4 }
        var nodeRadius: CGFloat { self == .inline ? 1.8 : 1.7 }
    }

    let glyph: PullRequestBadge.Glyph
    var size: Size = .inline
    var tinted = true

    var body: some View {
        if tinted {
            mark.foregroundStyle(PullRequestIcon.tint(glyph))
        } else {
            mark
        }
    }

    private var mark: some View {
        PullRequestStateGlyph(glyph: glyph, size: size.points, lineWidth: size.lineWidth, nodeRadius: size.nodeRadius)
            .frame(width: size.points, height: size.points)
    }
}

/// A review's verdict, or what a pull request still waits for, in its color.
struct PullRequestReviewIcon: View {
    let review: PullRequestIcon.Review
    var size: CGFloat = 12

    var body: some View {
        Image(icon: PullRequestIcon.symbol(review))
            .font(NookTheme.font(size, .medium))
            .foregroundStyle(PullRequestIcon.tint(review))
    }
}

/// The outcome of a CI check or one of its steps, or of a pull request's checks together. The list rows, the pull
/// request page, the checks popover and the CI of a watched pull request all use it.
struct CheckOutcomeGlyph: View {
    let outcome: PullRequestCheck.Outcome
    var size: CGFloat = 12
    /// A pending check or step that runs right now turns, so it reads apart from one that still waits.
    var running = false

    var body: some View {
        if running && outcome == .pending {
            LayerSymbol(name: "circle.dashed", size: size, weight: .semibold, color: NookTheme.paper, motion: .rotate)
        } else {
            Image(icon: PullRequestIcon.symbol(outcome))
                .font(NookTheme.font(size, .medium))
                .foregroundStyle(PullRequestIcon.tint(outcome))
        }
    }
}

/// A pull request's state mark with its project's icon pinned to the lower right, so a list of several repositories
/// says at a glance which project each one belongs to: the icon you set, else the project's favicon or app icon, else
/// its initials (`ProjectIconView`). The state stays the main mark; the icon cuts a thin gap out of it so the two read
/// apart on any row fill. Without a clone of the repository on this Mac it is the plain mark.
struct PullRequestProjectMark: View {
    let glyph: PullRequestBadge.Glyph
    /// The repository's path as the pull request names it (`owner/name`).
    let repository: String
    var size: PullRequestStateIcon.Size = .header
    @ObservedObject private var projects = RepositoryProjects.shared

    /// The badge's side, and the gap it cuts around itself.
    private static let badge: CGFloat = 11
    private static let gap: CGFloat = 1.5
    /// How far the badge hangs past the mark's corner: down into the row's second line's height, and only a little to
    /// the right, so it keeps clear of the text beside it.
    private static let overhang = CGSize(width: 3, height: 4)

    var body: some View {
        if let folder = projects.folder(for: repository) {
            let settings = AppModel.shared.workspace.settings
            let name = settings.projectDisplayName(folder)
            let radius = NookTheme.Radius.chip * Self.badge / 24
            PullRequestStateIcon(glyph: glyph, size: size)
                .mask {
                    Rectangle()
                        .overlay(alignment: .bottomTrailing) {
                            NookTheme.shape(radius + Self.gap)
                                .frame(width: Self.badge + Self.gap * 2, height: Self.badge + Self.gap * 2)
                                .offset(x: Self.overhang.width + Self.gap, y: Self.overhang.height + Self.gap)
                                .blendMode(.destinationOut)
                        }
                        .compositingGroup()
                }
                .overlay(alignment: .bottomTrailing) {
                    ProjectIconView(icon: settings.projectIcon(folder), size: Self.badge, folder: folder,
                                    fallback: .monogram(ProjectIcon.initials(name),
                                                        ProjectIcon.defaultTint((folder as NSString).lastPathComponent)))
                        .offset(Self.overhang)
                }
        } else {
            PullRequestStateIcon(glyph: glyph, size: size)
        }
    }
}
