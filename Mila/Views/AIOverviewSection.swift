import SwiftUI
import AppKit

/// A recording's notes: the summary the AI wrote and the action items, which
/// can be ticked off.
///
/// Text direction comes from what the AI actually wrote. An English summary
/// of a Hebrew recording reads left to right.
struct AIOverviewSection: View {
    let summary: String?
    let items: [ActionItem]
    let recordingLanguage: String
    /// When set, the summary's menu has "Regenerate summary".
    var onRegenerateSummary: (() -> Void)? = nil
    /// A summary is being written, with or without an earlier one to show.
    var isSummarizing: Bool = false
    /// The recording's own summary language (nil = the one in Settings).
    var summaryLanguage: RecordingLanguage? = nil
    /// What to tick instead when the summary isn't written in that language.
    var shownSummaryLanguage: SummaryLanguageChoice? = nil
    var globalOutputLanguage: LiveAISettings.OutputLanguage = .auto
    /// What the summary language menu offers.
    var languages: [RecordingLanguage] = [.hebrew, .english]
    var onSetSummaryLanguage: ((RecordingLanguage?) -> Void)? = nil
    /// The transcript is about to change. A summary started now would
    /// describe the old one, and could be the one that is kept (#313).
    var isTranscribing: Bool = false
    /// Ticks an item off or opens it again.
    var onToggleItem: ((ActionItem) -> Void)? = nil

    private var isRTL: Bool {
        Self.isRTL(summary: summary, items: items, recordingLanguage: recordingLanguage)
    }

    /// The recording's language decides only while there is nothing to read.
    static func isRTL(summary: String?, items: [ActionItem], recordingLanguage: String) -> Bool {
        let text = words(summary, items)
        return text.hasLetters ? text.isPredominantlyRTL : RecordingLanguage.isRTL(code: recordingLanguage)
    }

    /// Whether the words Mila adds, such as the heading above the action
    /// items, are in Hebrew. In every other language they are in English.
    static func isHebrew(summary: String?, items: [ActionItem]) -> Bool {
        words(summary, items).isPredominantlyHebrew
    }

    private static func words(_ summary: String?, _ items: [ActionItem]) -> String {
        (summary ?? "") + " " + items.map(\.text).joined(separator: " ")
    }

    var body: some View {
        let text = summary ?? ""
        VStack(alignment: .leading, spacing: 0) {
            if isSummarizing {
                WritingLabel(text: writingText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Mila's own words, whatever language the notes are in.
                    .environment(\.layoutDirection, text.isEmpty ? .leftToRight : isRTL ? .rightToLeft : .leftToRight)
                    .padding(.bottom, text.isEmpty ? 0 : 12)
                    .accessibilityIdentifier("detail.summary.spinner")
            }
            Group {
                if !text.isEmpty { summaryText(text) }
                if !items.isEmpty {
                    Text(Self.isHebrew(summary: summary, items: items) ? "משימות" : "Action items")
                        .font(Theme.sectionHeading)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, text.isEmpty && !isSummarizing ? 0 : 36)
                        .padding(.bottom, 10)
                    itemList
                }
            }
            // About to be replaced. The label above can be scrolled away.
            .opacity(isSummarizing ? 0.4 : 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Mirrors `.leading`, bullets and boxes to the right for Hebrew or Arabic.
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        // ⌘C and "Copy selected text" are both menu items.
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didSendActionNotification)) { note in
            guard (note.userInfo?["MenuItem"] as? NSMenuItem)?.action == #selector(NSText.copy(_:)) else { return }
            TextDirection.removeMarks(from: .general)
        }
    }

    private var writingText: String {
        "Writing the summary" + (summaryLanguage.map { " in \($0.displayName)" } ?? "")
    }

    // MARK: Summary

    private func summaryText(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(SummaryLine.lines(in: text).enumerated()), id: \.offset) { index, line in
                row(line)
                    .padding(.top, line.kind == .heading && index > 0 ? 10 : 0)
                    .padding(.leading, CGFloat(line.level) * 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .selectableTextContextMenu {
            Button("Copy summary") { Self.copyToPasteboard(text) }
            if isTranscribing, onRegenerateSummary != nil || onSetSummaryLanguage != nil {
                Text("The rest waits for the transcript")
            }
            if let onRegenerateSummary {
                Divider()
                Button(isSummarizing ? "Writing the summary\u{2026}" : "Regenerate summary") { onRegenerateSummary() }
                    .disabled(isSummarizing || isTranscribing)
                    .accessibilityIdentifier("detail.summary.regenerate")
            }
            if let onSetSummaryLanguage {
                SummaryLanguageMenu(current: shownSummaryLanguage ?? SummaryLanguageChoice(summaryLanguage),
                                    global: globalOutputLanguage,
                                    languages: languages,
                                    // Not while one is being written: picking
                                    // another language then starts over in it.
                                    isDisabled: isTranscribing,
                                    onPick: onSetSummaryLanguage)
            }
        }
    }

    @ViewBuilder
    private func row(_ line: SummaryLine) -> some View {
        let text = Text(AttributedString(line.text.directionMark(in: isRTL)) + line.formatted)
            .font(.system(size: 15, weight: line.kind == .heading ? .semibold : .regular))
            .lineSpacing(6)
            .foregroundStyle(Theme.ink)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        if line.kind == .bullet {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(verbatim: "•")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.muted)
                    .accessibilityHidden(true)
                text
            }
        } else {
            text
        }
    }

    // MARK: Action items

    private var itemList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let onToggleItem {
                        CheckBox(isOn: item.isDone == true, label: item.text) { onToggleItem(item) }
                    } else {
                        Text(verbatim: "•").foregroundStyle(Theme.muted).accessibilityHidden(true)
                    }
                    Text(item.text.directed(in: isRTL))
                        .font(.system(size: 15))
                        .lineSpacing(6)
                        .strikethrough(item.isDone == true)
                        .foregroundStyle(item.isDone == true ? Theme.muted : Theme.ink)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .selectableTextContextMenu {
            Button("Copy action items") { Self.copyToPasteboard(Self.actionItemsText(items)) }
        }
    }

    /// All action items as a bulleted plain-text block.
    static func actionItemsText(_ items: [ActionItem]) -> String {
        items.map { "• \($0.text)" }.joined(separator: "\n")
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

/// One line of a summary, read from the light Markdown models write.
struct SummaryLine: Equatable {
    enum Kind { case heading, bullet, text }

    var kind: Kind
    var text: String
    /// How deep a bullet is nested.
    var level = 0

    /// `**bold**` and links drawn as such.
    var formatted: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// A summary with lines keeps them. One long paragraph becomes a bullet
    /// per sentence, which is easier to scan.
    static func lines(in raw: String) -> [SummaryLine] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.contains("\n") else {
            let sentences = sentences(in: trimmed)
            if sentences.count > 1 { return sentences.map { SummaryLine(kind: .bullet, text: $0) } }
            return [line(trimmed)]
        }
        return trimmed.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(line)
    }

    private static func line(_ raw: String) -> SummaryLine {
        let indent = raw.prefix { $0 == " " || $0 == "\t" }
            .reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let hashes = text.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
            let title = text[hashes.upperBound...].replacingOccurrences(of: "**", with: "")
            return SummaryLine(kind: .heading, text: title)
        }
        for marker in ["- ", "* ", "• ", "•\u{00A0}", "· ", "·\u{00A0}"] where text.hasPrefix(marker) {
            return SummaryLine(kind: .bullet, text: String(text.dropFirst(marker.count)),
                               level: min(indent / 2, 3))
        }
        if text.range(of: #"^\*\*[^*]+\*\*:?$"#, options: .regularExpression) != nil {
            return SummaryLine(kind: .heading, text: text.replacingOccurrences(of: "**", with: ""))
        }
        return SummaryLine(kind: .text, text: text)
    }

    /// Foundation's own splitter keeps "3.30 p.m.", "v2.0" and links whole.
    private static func sentences(in text: String) -> [String] {
        var found: [String] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex,
                                 options: [.bySentences, .localized]) { part, _, _, _ in
            let sentence = (part ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { found.append(sentence) }
        }
        return found
    }
}

/// Mila's round-cornered check box.
struct CheckBox: View {
    let isOn: Bool
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isOn ? Theme.accent : .clear)
                .strokeBorder(isOn ? Theme.accent : Theme.muted, lineWidth: 1.5)
                .frame(width: 17, height: 17)
                .overlay {
                    if isOn { MilaIcon.check.view(size: 12).foregroundStyle(Theme.background) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
        .accessibilityRepresentation {
            Toggle(label, isOn: Binding(get: { isOn }, set: { _ in action() }))
        }
    }
}

/// Gray text that softly pulses while the AI writes.
struct WritingLabel: View {
    let text: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDim = false

    var body: some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundStyle(Theme.muted)
            .opacity(isDim ? 0.45 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever()) { isDim = true }
            }
    }
}
