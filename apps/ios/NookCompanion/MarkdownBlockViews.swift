import SwiftUI
import UIKit

// An agent's answer as blocks: headings, lists, quotes and call-outs as type, code
// and tables in a card of their own that scrolls sideways instead of wrapping, so a long answer reads as on the Mac. The
// blocks come from the Mac's own parser (`MarkdownBlock`, apps/macos/Brain/MarkdownBlock.swift, compiled into this app).

/// The blocks of one message, parsed once per text. `Equatable`: while an answer streams in, the messages above it keep
/// their text and are not laid out again (`.equatable()` where a conversation lists them).
struct MarkdownBlocksView: View, Equatable {
    let text: String
    var color: Color = Theme.textStrong

    var body: some View {
        let blocks = MarkdownParseCache.blocks(text)
        VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, color: color)
                    .padding(.top, Self.extraTop(block, first: index == 0))
                    .padding(.bottom, Self.isHeading(block) ? -Theme.Spacing.sm : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A heading gets room above it, so the sections of a long answer stand apart, and sits close to what it heads.
    private static func extraTop(_ block: MarkdownBlock, first: Bool) -> CGFloat {
        guard !first, case .heading(let level, _) = block else { return 0 }
        return level <= 2 ? Theme.Spacing.lg : Theme.Spacing.sm
    }

    private static func isHeading(_ block: MarkdownBlock) -> Bool {
        if case .heading = block { return true }
        return false
    }
}

/// Parsing is not free and a conversation redraws often: the blocks of the last texts are kept.
@MainActor
enum MarkdownParseCache {
    private static var cache: [String: [MarkdownBlock]] = [:]
    private static var order: [String] = []

    static func blocks(_ text: String) -> [MarkdownBlock] {
        if let hit = cache[text] { return hit }
        let blocks = MarkdownBlock.parse(text)
        cache[text] = blocks
        order.append(text)
        if order.count > 120 { cache[order.removeFirst()] = nil }
        return blocks
    }
}

/// One block.
struct MarkdownBlockView: View {
    let block: MarkdownBlock
    var color: Color = Theme.textStrong

    var body: some View {
        switch block {
        case .heading(let level, let text):
            // Three clear steps: a title, a section, and a quieter sub-section; deeper levels read as the sub-section.
            Markdown.text(text)
                .font(level <= 1 ? Theme.TextStyle.display : level == 2 ? Theme.TextStyle.heading : Theme.TextStyle.title)
                .foregroundStyle(level <= 2 ? Theme.paper : Theme.textStrong)
                .lineSpacing(Theme.Spacing.xxs)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            prose(text)
        case .list(let items):
            MarkdownListView(items: items, color: color)
        case .code(let language, let code, let title):
            if language.lowercased() == "mermaid" {
                RichMessageText(text: "```mermaid\n" + code + "\n```", color: color)
            } else {
                MarkdownCodeBlock(language: language, code: code, title: title)
            }
        case .quote(let text):
            if let callout = Callout.detect(text) {
                MarkdownCallout(callout: callout)
            } else {
                HStack(alignment: .top, spacing: Theme.Spacing.lg) {
                    Capsule().fill(Theme.separator).frame(width: 3)
                    RichMessageText(text: text, color: Theme.textSecondary)
                }
                .padding(.vertical, Theme.Spacing.xxs)
                .fixedSize(horizontal: false, vertical: true)
            }
        case .mail(let mail):
            // The phone has no mail card yet: the mail as the agent wrote it, in a card with a copy button.
            MarkdownCodeBlock(language: "mail", code: Self.mailText(mail))
        case .table(let header, let rows):
            MarkdownTableView(header: header, rows: rows)
        case .rule:
            NookDivider(tint: Theme.hairline).padding(.vertical, Theme.Spacing.xs)
        case .math(let tex):
            RichMessageText(text: "$$\n" + tex + "\n$$", color: color)
        case .details(let summary, let body):
            MarkdownDetails(summary: summary, text: body, color: color)
        case .question(let text, let options):
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                prose(text)
                MarkdownListView(items: options.enumerated().map { MarkdownListItem(level: 0, number: "\($0.offset + 1).", text: $0.element) },
                                 color: color)
            }
        case .pullRequest(let url):
            Link(destination: url) {
                Label(MarkdownBlock.pullRequestReference(url).map { "\($0.repo) #\($0.number)" } ?? url.absoluteString,
                      icon: PullRequestMark.generic)
                    .font(Theme.TextStyle.strong)
                    .foregroundStyle(Theme.blue)
            }
        case .image(let alt, let source):
            Self.image(alt: alt, source: source)
        case .images(let images):
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                    Self.image(alt: image.alt, source: image.link ?? image.source)
                }
            }
        case .chart(let chart):
            Label(chart.title.isEmpty ? String(localized: "Chart") : chart.title, systemImage: "chart.bar")
                .font(Theme.TextStyle.body)
                .foregroundStyle(Theme.textSecondary)
                .padding(Theme.Spacing.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .roundedBackground(Theme.surface, radius: Theme.Radius.card)
        }
    }

    private func prose(_ text: String) -> some View {
        RichMessageText(text: text, color: color)
    }

    /// An image as a link to it (the phone does not fetch pictures from an answer), or its name when it is a file.
    @ViewBuilder
    private static func image(alt: String, source: String) -> some View {
        if let url = URL(string: source), MarkdownBlock.isSafeLink(url) {
            Link(destination: url) {
                Label(alt.isEmpty ? url.lastPathComponent : alt, systemImage: "photo")
                    .font(Theme.TextStyle.body)
                    .foregroundStyle(Theme.blue)
            }
        } else {
            Label(alt.isEmpty ? source : alt, systemImage: "photo")
                .font(Theme.TextStyle.body)
                .foregroundStyle(Theme.textSecondary)
        }
    }
}

/// A list with its bullets or numbers in a column of their own, nested items indented, tasks with a box.
struct MarkdownListView: View {
    let items: [MarkdownListItem]
    var color: Color = Theme.textStrong

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let task = MarkdownBlock.task(item.text)
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    marker(item, task: task)
                        .frame(minWidth: item.number == nil ? 12 : 20, alignment: .trailing)
                    Markdown.text(task?.text ?? item.text)
                        .font(Theme.TextStyle.body)
                        .foregroundStyle(task?.done == true ? Theme.textTertiary : color)
                        .strikethrough(task?.done == true, color: Theme.textTertiary)
                        .lineSpacing(Markdown.readingSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(.leading, CGFloat(item.level) * Theme.Spacing.xxl)
            }
        }
    }

    @ViewBuilder
    private func marker(_ item: MarkdownListItem, task: (done: Bool, text: String)?) -> some View {
        if let task {
            Image(icon: task.done ? "checkmark.square.fill" : "square")
                .font(Theme.TextStyle.body)
                .foregroundStyle(task.done ? Theme.mint : Theme.textTertiary)
        } else if let number = item.number {
            Text(verbatim: number)
                .font(Theme.TextStyle.body)
                .monospacedDigit()
                .foregroundStyle(Theme.textTertiary)
        } else {
            Text(verbatim: item.level == 0 ? "•" : "◦")
                .font(Theme.TextStyle.body)
                .foregroundStyle(Theme.textTertiary)
        }
    }
}

/// Code in a card: its language and a copy button on top, then the lines in the code font, scrolling sideways so a long
/// line never wraps into an unreadable column.
struct MarkdownCodeBlock: View {
    let language: String
    let code: String
    var title: String? = nil
    @State private var copied = false
    /// Long lines wrap instead of scrolling sideways.
    @State private var wraps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Spacing.sm) {
                Text(verbatim: title ?? (language.isEmpty ? String(localized: "Code") : language))
                    .font(Theme.TextStyle.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    withAnimation(Theme.reveal) { wraps.toggle() }
                } label: {
                    Image(icon: "text.line.last.and.arrowtriangle.forward")
                        .font(Theme.TextStyle.caption)
                        .foregroundStyle(wraps ? Theme.paper : Theme.textTertiary)
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFade())
                .accessibilityLabel(Text("Wrap lines"))
                Button {
                    UIPasteboard.general.string = code
                    Haptics.tap()
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Image(icon: copied ? "checkmark" : "doc.on.doc")
                        .font(Theme.TextStyle.caption)
                        .foregroundStyle(copied ? Theme.mint : Theme.textTertiary)
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressFade())
                .accessibilityLabel(Text("Copy"))
            }
            .padding(.leading, Theme.Spacing.lg)
            .padding(.trailing, Theme.Spacing.xs)
            .frame(height: 30)
            NookDivider(tint: Theme.hairline)
            if wraps {
                codeText
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Theme.Spacing.lg)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    codeText.fixedSize().padding(Theme.Spacing.lg)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(Theme.well, radius: Theme.Radius.card)
        .overlay(Theme.shape(Theme.Radius.card).strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}

extension MarkdownBlockView {
    /// A mail block back as its header lines and body, the way it reads in the agent's answer.
    static func mailText(_ mail: MailTemplate) -> String {
        let headers = [("From", mail.from), ("To", mail.to), ("Cc", mail.cc), ("Bcc", mail.bcc), ("Subject", mail.subject)]
            .filter { !$0.1.isEmpty }
            .map { "\($0.0): \($0.1)" }
        return headers.isEmpty ? mail.body : headers.joined(separator: "\n") + "\n\n" + mail.body
    }
}

extension MarkdownCodeBlock {
    fileprivate var codeText: some View {
        Group {
            if let colored = PhoneCodeColors.highlighted(code, language: language, title: title) {
                Text(colored)
            } else {
                Text(verbatim: code)
            }
        }
        .font(Theme.TextStyle.code)
        .foregroundStyle(Theme.textStrong)
        .lineSpacing(Theme.Spacing.xs)
        .textSelection(.enabled)
    }
}

/// A code block's tokens in the Mac's syntax colors (`CodeBlockStyle` there), from the same tokenizer; nil for a
/// language it does not know and for a very long block. Kept per text, since a conversation redraws often.
@MainActor
enum PhoneCodeColors {
    private static let cache = BoundedCache<String, AttributedString>(limit: 60)
    private static let aliases: [String: String] = [
        "typescript": "ts", "javascript": "js", "python": "py", "rust": "rs", "golang": "go", "yml": "yaml",
        "shell": "sh", "console": "sh", "bash": "sh", "zsh": "zsh", "markdown": "md", "kotlin": "kt", "ruby": "rb",
    ]

    static func highlighted(_ code: String, language: String, title: String?) -> AttributedString? {
        let name = language.lowercased()
        let syntax = name.isEmpty ? title.flatMap { SyntaxLanguage.detect(path: $0) }
            : SyntaxLanguage.detect(path: "x." + (aliases[name] ?? name)) ?? title.flatMap { SyntaxLanguage.detect(path: $0) }
        guard let syntax, code.utf16.count <= 20_000 else { return nil }
        let key = syntax.rawValue + "\u{0}" + code
        if let hit = cache.value(for: key) { return hit }
        var result = AttributedString()
        var carry = SyntaxTokenizer.Carry.none
        for (index, line) in code.components(separatedBy: "\n").enumerated() {
            if index > 0 { result += AttributedString("\n") }
            let (tokens, next) = SyntaxTokenizer.tokenize(line, language: syntax, carry: carry)
            carry = next
            let units = Array(line.utf16)
            for segment in DiffSyntax.segments(length: units.count, tokens: tokens, changed: nil) {
                var part = AttributedString(String(decoding: units[segment.start..<segment.end], as: UTF16.self))
                if let kind = segment.kind { part.foregroundColor = DiffSyntaxStyle.color(kind) }
                result += part
            }
        }
        cache.set(result, for: key)
        return result
    }
}

/// A table that keeps its columns: its header on a faint band, a hairline between rows, numbers lined up, and it
/// scrolls sideways when it is wider than the phone.
struct MarkdownTableView: View {
    let header: [String]
    let rows: [[String]]

    var body: some View {
        // As wide as the card when it fits, so its lines run edge to edge; else it scrolls sideways.
        ViewThatFits(in: .horizontal) {
            grid.frame(maxWidth: .infinity, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) { grid }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .clipShape(Theme.shape(Theme.Radius.card))
        .overlay(Theme.shape(Theme.Radius.card).strokeBorder(Theme.hairline, lineWidth: 0.5))
    }

    private var grid: some View {
        let columns = max(header.count, rows.map(\.count).max() ?? 0)
        return Grid(alignment: .leading, horizontalSpacing: Theme.Spacing.xl, verticalSpacing: 0) {
            GridRow {
                ForEach(0..<columns, id: \.self) { column in
                    Markdown.text(column < header.count ? header[column] : "")
                        .font(Theme.TextStyle.label)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.vertical, Theme.Spacing.md)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                Rectangle().fill(index == 0 ? Theme.separator : Theme.hairline).frame(height: index == 0 ? 1 : 0.5)
                    .gridCellUnsizedAxes(.horizontal)
                    .padding(.horizontal, -Theme.Spacing.lg)
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        Markdown.text(column < row.count ? row[column] : "")
                            .font(Theme.TextStyle.body)
                            .foregroundStyle(column == 0 ? Theme.paper : Theme.textStrong)
                            .monospacedDigit()
                            .frame(maxWidth: 260, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, Theme.Spacing.md)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.xxs)
    }
}

/// `> [!NOTE]` and the like: an icon, its title and the text on a tinted card.
struct MarkdownCallout: View {
    let callout: Callout

    private var tint: Color {
        switch callout.kind {
        case .note: return Theme.blue
        case .tip: return Theme.mint
        case .warning: return Theme.amber
        case .danger: return Theme.coral
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Label(callout.title, systemImage: callout.kind.symbol)
                .font(Theme.TextStyle.strong)
                .foregroundStyle(tint)
            if !callout.body.isEmpty {
                RichMessageText(text: callout.body)
            }
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .roundedBackground(tint.opacity(0.1), radius: Theme.Radius.card)
    }
}

/// `<details>`: its summary as a line that opens to the rest.
struct MarkdownDetails: View {
    let summary: String
    let text: String
    var color: Color = Theme.textStrong
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Button {
                withAnimation(Theme.reveal) { open.toggle() }
            } label: {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(icon: "chevron.right")
                        .font(Theme.font(10, .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Markdown.text(summary).font(Theme.TextStyle.strong)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressFade())
            if open {
                MarkdownBlocksView(text: text, color: color)
                    .padding(.leading, Theme.Spacing.xl)
            }
        }
    }
}
