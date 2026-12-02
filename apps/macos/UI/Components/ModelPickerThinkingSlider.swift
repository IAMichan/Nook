import SwiftUI

// "Thinking power" above the models in the model picker: one stepped slider over every model of the shown place with
// every reasoning level it takes, light to heavy (`ThinkingPower`). Drag anywhere on the track, or click a step or a
// band's name; the model and effort follow at once and the panel stays open, so the list and the reasoning column move
// with it. On "Auto" it has two thumbs: the lightest and the heaviest band Auto may pick from.

enum ModelPickerThinkingStyle {
    static let trackHeight: CGFloat = 6
    static let thumbSize: CGFloat = 14
    /// The room between two bands on the track.
    static let bandGap: CGFloat = 4
    static let modelTick: CGFloat = 6
    static let effortTick: CGFloat = 3
    /// Track, ticks and band names.
    static let height: CGFloat = 46
    static let meterSegment: CGFloat = 3
}

struct ModelPickerThinkingSlider: View {
    enum Value {
        /// One thumb: the step in use, and what picking another does.
        case single(Int?, (Int) -> Void)
        /// Two thumbs (Auto): the steps the allowed bands span, and what moving them does.
        case range(ClosedRange<Int>, (ClosedRange<Int>) -> Void)
    }

    let steps: [ThinkingPower.Step]
    let value: Value
    /// How a level reads ("High", or the agent's own word for it).
    let levelTitle: (String) -> String
    /// A drag picks at every step it crosses, so the list and the reasoning column follow. Off for a place not in use:
    /// picking there moves the session to another agent or account, so a drag picks once, where it is let go.
    var live = true

    /// The step or range under the pointer while dragging; nil at rest, when the value comes from the caller.
    @State private var dragIndex: Int?
    @State private var dragRange: ClosedRange<Int>?
    @State private var dragThumb: ThinkingPower.Thumb?

    private var isRange: Bool { if case .range = value { return true } else { return false } }

    private var shownIndex: Int? {
        if let dragIndex { return dragIndex }
        if case .single(let index, _) = value { return index }
        return nil
    }

    private var shownRange: ClosedRange<Int> {
        if let dragRange { return dragRange }
        if case .range(let range, _) = value { return ThinkingPower.clampRange(lower: range.lowerBound, upper: range.upperBound, count: steps.count) }
        return 0...0
    }

    private var dragging: Bool { dragIndex != nil || dragRange != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.sm) {
            header
            track
            meters
        }
        .padding(.horizontal, NookTheme.Spacing.md)
        .padding(.top, NookTheme.Spacing.xs)
        .padding(.bottom, NookTheme.Spacing.md)
    }

    // MARK: Header

    private var header: some View {
        let focus = isRange ? shownRange.upperBound : shownIndex
        let tier = focus.flatMap { steps.indices.contains($0) ? steps[$0].tier : nil }
        return HStack(spacing: NookTheme.Spacing.sm) {
            ThinkingSignalBars(tier: tier)
            if isRange {
                Text(rangeTitle)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(1)
            } else if let focus, steps.indices.contains(focus) {
                Text(steps[focus].name)
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.paper)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: NookTheme.Spacing.xs)
                Text(level(of: steps[focus]))
                    .font(NookTheme.TextStyle.detail)
                    .foregroundStyle(NookTheme.textSecondary)
                    .lineLimit(1)
            } else {
                Text(tr("thinking.title"))
                    .font(NookTheme.TextStyle.label)
                    .foregroundStyle(NookTheme.textSecondary)
            }
            if isRange || focus == nil { Spacer(minLength: 0) }
        }
        .nookTip(tr(isRange ? "thinking.autoHint" : "thinking.hint"))
    }

    /// "Fast → Heavy" on Auto.
    private var rangeTitle: String {
        let range = shownRange
        guard steps.indices.contains(range.lowerBound), steps.indices.contains(range.upperBound) else { return tr("thinking.title") }
        let lo = tr(ThinkingPower.tierKey(steps[range.lowerBound].tier)), hi = tr(ThinkingPower.tierKey(steps[range.upperBound].tier))
        return lo == hi ? lo : "\(lo) → \(hi)"
    }

    private func level(of step: ThinkingPower.Step) -> String {
        step.shownLevel.map(levelTitle) ?? tr("thinking.default")
    }

    // MARK: Track

    private var track: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let bands = ThinkingPower.bands(steps)
            let modelStarts = Set(ThinkingPower.modelStarts(steps))
            let fill = fillSpan(width: width)
            ZStack(alignment: .topLeading) {
                // The bands, with a small gap between them.
                ForEach(bands, id: \.tier) { band in
                    let span = bandSpan(band.range, width: width)
                    Capsule()
                        .fill(NookTheme.line2)
                        .frame(width: max(span.upperBound - span.lowerBound, ModelPickerThinkingStyle.trackHeight),
                               height: ModelPickerThinkingStyle.trackHeight)
                        .overlay(alignment: .leading) {
                            // The filled part of this band.
                            let from = max(fill.lowerBound, span.lowerBound), to = min(fill.upperBound, span.upperBound)
                            Capsule()
                                .fill(NookTheme.iris)
                                .frame(width: max(0, to - from))
                                .offset(x: from - span.lowerBound)
                                .opacity(to > from ? 1 : 0)
                        }
                        .offset(x: span.lowerBound, y: thumbCenter - ModelPickerThinkingStyle.trackHeight / 2)
                }
                // A tick per step: longer where a model begins.
                ForEach(steps.indices, id: \.self) { index in
                    let start = modelStarts.contains(index)
                    Rectangle()
                        .fill(start ? NookTheme.textTertiary : NookTheme.line2)
                        .frame(width: 1, height: start ? ModelPickerThinkingStyle.modelTick : ModelPickerThinkingStyle.effortTick)
                        .offset(x: x(of: index, width: width) - 0.5,
                                y: thumbCenter + ModelPickerThinkingStyle.thumbSize / 2 + NookTheme.Spacing.xxs)
                }
                // The band names, centred under their steps; a click jumps to the middle of the band.
                ForEach(bands, id: \.tier) { band in
                    let span = bandSpan(band.range, width: width)
                    let active = isActive(band.range)
                    Button { jump(to: band.tier) } label: {
                        Text(tr(ThinkingPower.tierKey(band.tier)))
                            .font(NookTheme.TextStyle.caption)
                            .foregroundStyle(active ? NookTheme.paper : NookTheme.textTertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(width: max(span.upperBound - span.lowerBound, 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.nookPlain)
                    .disabled(isRange)
                    .offset(x: span.lowerBound, y: ModelPickerThinkingStyle.height - 14)
                }
                thumbs(width: width)
            }
            .frame(width: width, height: ModelPickerThinkingStyle.height, alignment: .topLeading)
            .contentShape(Rectangle().size(width: width, height: thumbCenter * 2 + ModelPickerThinkingStyle.modelTick))
            .gesture(drag(width: width))
            .animation(dragging ? nil : NookTheme.hover, value: shownIndex)
            .animation(dragging ? nil : NookTheme.hover, value: shownRange)
        }
        .frame(height: ModelPickerThinkingStyle.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("thinking.title"))
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            step(by: direction == .increment ? 1 : -1)
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(by: -1); return .handled }
        .onKeyPress(.rightArrow) { step(by: 1); return .handled }
        .onKeyPress(.home) { set(0); return .handled }
        .onKeyPress(.end) { set(steps.count - 1); return .handled }
    }

    @ViewBuilder
    private func thumbs(width: CGFloat) -> some View {
        if isRange {
            thumb(at: shownRange.lowerBound, width: width)
            thumb(at: shownRange.upperBound, width: width)
        } else if let index = shownIndex {
            thumb(at: index, width: width)
        }
    }

    private func thumb(at index: Int, width: CGFloat) -> some View {
        Circle()
            .fill(NookTheme.paper)
            .overlay(Circle().strokeBorder(DropdownStyle.panel, lineWidth: 2))
            .frame(width: ModelPickerThinkingStyle.thumbSize, height: ModelPickerThinkingStyle.thumbSize)
            .scaleEffect(dragging ? 1.15 : 1)
            .offset(x: x(of: index, width: width) - ModelPickerThinkingStyle.thumbSize / 2, y: 0)
            .allowsHitTesting(false)
    }

    private var thumbCenter: CGFloat { ModelPickerThinkingStyle.thumbSize / 2 }

    /// The room at each end, so a thumb on the first or last step stays on the track.
    private var inset: CGFloat { ModelPickerThinkingStyle.thumbSize / 2 }

    private func x(of index: Int, width: CGFloat) -> CGFloat {
        guard steps.count > 1 else { return width / 2 }
        return inset + CGFloat(index) / CGFloat(steps.count - 1) * (width - 2 * inset)
    }

    private func index(at x: CGFloat, width: CGFloat) -> Int {
        guard steps.count > 1 else { return 0 }
        let fraction = (x - inset) / max(width - 2 * inset, 1)
        return min(steps.count - 1, max(0, Int((fraction * CGFloat(steps.count - 1)).rounded())))
    }

    /// Where a band's part of the track runs: halfway to its neighbours' steps, less half the gap between bands.
    private func bandSpan(_ range: ClosedRange<Int>, width: CGFloat) -> ClosedRange<CGFloat> {
        let half = steps.count > 1 ? (width - 2 * inset) / CGFloat(steps.count - 1) / 2 : width / 2
        let gap = ModelPickerThinkingStyle.bandGap / 2
        let lo = range.lowerBound == 0 ? 0 : x(of: range.lowerBound, width: width) - half + gap
        let hi = range.upperBound == steps.count - 1 ? width : x(of: range.upperBound, width: width) + half - gap
        return lo...max(lo, hi)
    }

    /// The filled part of the track: up to the thumb, or between the two.
    private func fillSpan(width: CGFloat) -> ClosedRange<CGFloat> {
        if isRange {
            return x(of: shownRange.lowerBound, width: width) - inset...x(of: shownRange.upperBound, width: width) + inset
        }
        guard let index = shownIndex else { return 0...0 }
        return 0...x(of: index, width: width) + inset
    }

    private func isActive(_ range: ClosedRange<Int>) -> Bool {
        if isRange { return range.overlaps(shownRange) }
        return shownIndex.map(range.contains) ?? false
    }

    // MARK: Picking

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { event in
                let index = index(at: event.location.x, width: width)
                switch value {
                case .single(_, let pick):
                    guard index != shownIndex || dragIndex == nil else { return }
                    let changed = index != shownIndex
                    dragIndex = index
                    if changed && live { pick(index) }
                case .range(_, let pick):
                    let range = shownRange
                    let thumb = dragThumb ?? ThinkingPower.nearestThumb(index, in: range)
                    dragThumb = thumb
                    // A thumb stops at the other one.
                    let next = thumb == .lower ? min(index, range.upperBound)...range.upperBound
                        : range.lowerBound...max(index, range.lowerBound)
                    guard next != dragRange else { return }
                    let changed = next != range
                    dragRange = next
                    if changed { pick(next) }
                }
            }
            .onEnded { _ in
                if !live, let index = dragIndex, case .single(let current, let pick) = value, index != current { pick(index) }
                dragIndex = nil
                dragRange = nil
                dragThumb = nil
            }
    }

    /// A click on a band's name: the middle of that band.
    private func jump(to tier: AutoModel.Tier) {
        guard let index = ThinkingPower.middle(of: tier, in: steps) else { return }
        set(index)
    }

    private func set(_ index: Int) {
        guard steps.indices.contains(index) else { return }
        switch value {
        case .single(let current, let pick): if index != current { pick(index) }
        case .range(let range, let pick):
            let thumb = ThinkingPower.nearestThumb(index, in: range)
            let next = thumb == .lower ? min(index, range.upperBound)...range.upperBound : range.lowerBound...max(index, range.lowerBound)
            if next != range { pick(next) }
        }
    }

    /// The arrow keys and VoiceOver: one step lighter or heavier (on Auto, the heavier end).
    private func step(by delta: Int) {
        switch value {
        case .single(let current, let pick):
            let next = min(steps.count - 1, max(0, (current ?? steps.count / 2) + delta))
            if next != current { pick(next) }
        case .range(let range, let pick):
            let upper = min(steps.count - 1, max(range.lowerBound, range.upperBound + delta))
            if upper != range.upperBound { pick(range.lowerBound...upper) }
        }
    }

    private var accessibilityValue: String {
        if isRange { return rangeTitle }
        guard let index = shownIndex, steps.indices.contains(index) else { return "" }
        return tr("thinking.value", steps[index].name, level(of: steps[index]))
    }

    // MARK: Meters

    @ViewBuilder
    private var meters: some View {
        let focus = isRange ? shownRange.upperBound : shownIndex
        if let focus, steps.indices.contains(focus) {
            let meters = ThinkingPower.meters(at: focus, in: steps)
            HStack(alignment: .top, spacing: NookTheme.Spacing.md) {
                ThinkingMeter(title: tr("thinking.speed"), value: meters.speed, word: tr(ThinkingPower.speedKey(meters.speed)))
                ThinkingMeter(title: tr("thinking.depth"), value: meters.depth, word: tr(ThinkingPower.depthKey(meters.depth)))
                ThinkingMeter(title: tr("thinking.usage"), value: meters.usage, word: tr(ThinkingPower.usageKey(meters.usage)))
            }
        }
    }
}

/// One meter under the slider: its name, five segments filled up to its value, and a word for it.
private struct ThinkingMeter: View {
    let title: String
    let value: Int
    let word: String

    var body: some View {
        VStack(alignment: .leading, spacing: NookTheme.Spacing.xxs) {
            Text(title)
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.textTertiary)
                .lineLimit(1)
            HStack(spacing: NookTheme.Spacing.xxs) {
                ForEach(1...5, id: \.self) { segment in
                    Capsule()
                        .fill(segment <= value ? NookTheme.paper : NookTheme.line2)
                        .frame(height: ModelPickerThinkingStyle.meterSegment)
                }
            }
            .animation(NookTheme.hover, value: value)
            Text(word)
                .font(NookTheme.TextStyle.caption)
                .foregroundStyle(NookTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Four bars like a signal: filled up to the band in use (fast two, balanced three, heavy four).
struct ThinkingSignalBars: View {
    let tier: AutoModel.Tier?

    private var filled: Int {
        switch tier {
        case .light: return 2
        case .standard: return 3
        case .strong: return 4
        case nil: return 0
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<4, id: \.self) { bar in
                Capsule()
                    .fill(bar < filled ? NookTheme.paper : NookTheme.line2)
                    .frame(width: 2.5, height: 4 + CGFloat(bar) * 2.5)
            }
        }
        .frame(height: 12, alignment: .bottom)
        .animation(NookTheme.hover, value: filled)
        .accessibilityHidden(true)
    }
}
