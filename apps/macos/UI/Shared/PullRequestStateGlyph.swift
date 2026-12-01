import SwiftUI

/// The states a pull request mark can show, the Mac's `PullRequestBadge.Glyph`, shared with the iPhone so a pull request
/// looks the same on both.
enum PullRequestMark: String, CaseIterable, Sendable {
    case draft, open, conflict, merged, closed, stack

    /// The one color of each state (`PullRequestIcon.tint` on the Mac): mint is good to go, grey a draft, coral a
    /// conflict, violet merged, the softer coral closed, amber a stack with work left.
    var tint: Color {
        switch self {
        case .open: return NookTheme.mint
        case .draft: return NookTheme.textSecondary
        case .conflict: return NookTheme.coral
        case .merged: return NookTheme.violet
        case .closed: return NookTheme.coralSoft
        case .stack: return NookTheme.amber
        }
    }

    /// Its custom symbol for `Image(icon:)` (`NookIcon`): `nook.pr.open` and so on.
    static let symbolPrefix = "nook.pr."
    var symbol: String { Self.symbolPrefix + rawValue }
    /// Pull requests in general (a tab, a menu row, an empty state): the open mark without a state color.
    static let generic = PullRequestMark.open.symbol
    /// A branch behind its base, and the Update branch and Rebase actions (`PullRequestIcon.behind` on the Mac).
    static let behind = "arrow.triangle.2.circlepath"

    /// The mark of a pull request as the companion protocol says it (`PullDigest.state`: open, draft, merged or closed),
    /// a conflict shown only while it is still open.
    init(state: String, conflict: Bool) {
        let open = state == "open" || state == "draft"
        self = conflict && open ? .conflict : PullRequestMark(rawValue: state) ?? .open
    }
}

/// The pull request marks GitHub uses, drawn on a 16-point grid so they stay crisp at any size: open (a node, a line,
/// and a second line that bends back with an arrow), draft (the bend replaced by dots), merged (a branch curving back
/// into the main line), closed (the arrow replaced by a cross), a conflict (a branch bending into the main line, a cross
/// beside it in the free corner) and a stack (three nodes in a chain). Views show a state through `PullRequestStateIcon`,
/// which picks the size, line weight and color; the iPhone draws the same marks (`PullStateMark`).
struct PullRequestStateGlyph: View {
    let mark: PullRequestMark
    var size: CGFloat = 16
    /// In grid units; a small glyph wants a heavier line to read as the same weight.
    var lineWidth: CGFloat = 1.3
    var nodeRadius: CGFloat = 1.6

    var body: some View {
        Canvas { context, canvas in
            let unit = min(canvas.width, canvas.height) / 16
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * unit, y: y * unit) }
            let style = StrokeStyle(lineWidth: lineWidth * unit, lineCap: .round, lineJoin: .round)
            let r = nodeRadius
            var lines = Path()
            var nodes: [CGPoint] = []
            var dots: [CGPoint] = []

            func trunk() {
                lines.move(to: point(4, 3.6 + r)); lines.addLine(to: point(4, 12.4 - r))
                nodes += [point(4, 3.6), point(4, 12.4)]
            }

            switch mark {
            case .open:
                trunk()
                lines.move(to: point(12, 12.4 - r)); lines.addLine(to: point(12, 7))
                lines.addQuadCurve(to: point(10, 4.8), control: point(12, 4.8))
                lines.addLine(to: point(8.6, 4.8))
                lines.move(to: point(10.2, 3.2)); lines.addLine(to: point(8.6, 4.8)); lines.addLine(to: point(10.2, 6.4))
                nodes.append(point(12, 12.4))
            case .draft:
                trunk()
                lines.move(to: point(12, 12.4 - r)); lines.addLine(to: point(12, 8.6))
                nodes.append(point(12, 12.4))
                dots += [point(12, 6), point(12, 3.4)]
            case .closed:
                trunk()
                lines.move(to: point(12, 12.4 - r)); lines.addLine(to: point(12, 8.2))
                lines.move(to: point(10.2, 2.8)); lines.addLine(to: point(13.8, 6.4))
                lines.move(to: point(13.8, 2.8)); lines.addLine(to: point(10.2, 6.4))
                nodes.append(point(12, 12.4))
            case .conflict:
                // A branch from the top right bending into the main line, and a cross in the bottom right corner, clear
                // of both lines so it stays readable at 12 points.
                trunk()
                lines.move(to: point(12, 5.2 + r))
                lines.addCurve(to: point(4, 10.4), control1: point(12, 8.8), control2: point(4, 7.8))
                lines.move(to: point(10.9, 10.9)); lines.addLine(to: point(14.3, 14.3))
                lines.move(to: point(14.3, 10.9)); lines.addLine(to: point(10.9, 14.3))
                nodes.append(point(12, 5.2))
            case .merged:
                trunk()
                lines.move(to: point(4, 3.6 + r))
                lines.addQuadCurve(to: point(12 - r, 9.6), control: point(4, 9.6))
                nodes.append(point(12, 9.6))
            case .stack:
                nodes += [point(3.6, 12.4), point(8, 8), point(12.4, 3.6)]
                let step = r * 0.7071
                lines.move(to: point(3.6 + step, 12.4 - step)); lines.addLine(to: point(8 - step, 8 + step))
                lines.move(to: point(8 + step, 8 - step)); lines.addLine(to: point(12.4 - step, 3.6 + step))
            }

            context.stroke(lines, with: .foreground, style: style)
            for center in nodes {
                let node = Path(ellipseIn: CGRect(x: center.x - r * unit, y: center.y - r * unit, width: 2 * r * unit, height: 2 * r * unit))
                context.stroke(node, with: .foreground, style: style)
            }
            let dot = lineWidth * 0.75
            for center in dots {
                context.fill(Path(ellipseIn: CGRect(x: center.x - dot * unit, y: center.y - dot * unit, width: 2 * dot * unit, height: 2 * dot * unit)),
                             with: .foreground)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

