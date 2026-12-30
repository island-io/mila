import SwiftUI
import TranscriptionCore

/// Views on one page switched by a row of pills.
struct MilaTabs<Value: Hashable>: View {
    let tabs: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tabs, id: \.value) { tab in
                let isSelected = tab.value == selection
                Button { selection = tab.value } label: {
                    Text(tab.title)
                        .font(.system(size: 14, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? Theme.ink : Theme.muted)
                        .padding(.horizontal, 14)
                        .frame(height: 26)
                        .background {
                            if isSelected {
                                Capsule().fill(Theme.background)
                                    .shadow(color: .black.opacity(0.14), radius: 1.5, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.hover, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .contain)
    }
}

/// A round button or menu with just an icon. Give it a help text or an
/// accessibility label.
struct MilaIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Chrome(configuration: configuration) }

    private struct Chrome: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering && isEnabled ? Theme.ink : Theme.muted)
                .frame(width: Theme.Height.button, height: Theme.Height.button)
                .background(hovering && isEnabled ? Theme.hover : .clear, in: Circle())
                .contentShape(Circle())
                .opacity(!isEnabled ? 0.4 : (configuration.isPressed ? 0.7 : 1))
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == MilaIconButtonStyle {
    static var milaIcon: MilaIconButtonStyle { MilaIconButtonStyle() }
}

/// Something the user should know, with the button that deals with it.
struct NoteCard<Actions: View>: View {
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            Text(text)
                .font(Theme.text)
                .foregroundStyle(Theme.ink)
                .lineLimit(4)
                .help(text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .background(Theme.softFill, in: RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// Calls `action` for a click anywhere in the window but on the view it is
/// behind. The click itself goes on to what was clicked.
struct ClickOutside: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Watcher { Watcher() }
    func updateNSView(_ view: Watcher, context: Context) { view.action = action }

    final class Watcher: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.clicked(event)
                return event
            }
        }

        func clicked(_ event: NSEvent) {
            guard event.window === window, !bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            action()
        }
    }
}

/// What a page says instead of content it doesn't have yet.
struct PageMessage<Actions: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.ink)
            if let detail {
                Text(detail)
                    .font(Theme.text)
                    .foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) { actions }.padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .pageColumn()
        .accessibilityElement(children: .contain)
    }
}

extension View {
    /// The width text is comfortable to read at, centered on the page.
    func pageColumn() -> some View {
        padding(.horizontal, 28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}

enum LengthText {
    /// "42 min", as people say it.
    static func length(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(whole) sec" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

extension Recording {
    /// "Today, 14:05"
    var dayAndTime: String {
        let day = Self.dayFormatter.string(from: createdAt)
        return "\(day), \(createdAt.formatted(.dateTime.hour().minute()))"
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    /// The people named in the transcript, in the order they speak.
    var namedPeople: [String] {
        let names = speakerNames
        guard !names.isEmpty else { return [] }
        var seen = Set<String>()
        return segments.compactMap { $0.speaker.flatMap { names[$0] } }.filter { seen.insert($0).inserted }
    }

    var peopleSummary: String? {
        let people = namedPeople
        guard !people.isEmpty else { return nil }
        guard people.count > 3 else { return people.joined(separator: ", ") }
        return people.prefix(3).joined(separator: ", ") + " and \(people.count - 3) more"
    }
}

/// Names the AI heard for speakers who don't have one (issue #348). Each row
/// shows why; nothing is named until the user accepts it.
struct SpeakerNameSuggestionsCard: View {
    let suggestions: [SpeakerNameSuggestion]
    let speakerNames: [String: String]
    /// The transcript's language, for "Speaker A" / "דובר א׳".
    let language: String
    let onAccept: (SpeakerNameSuggestion) -> Void
    let onDismiss: (SpeakerNameSuggestion) -> Void

    /// More rows than this scroll in a fixed slot, so many speakers can't
    /// push the transcript or the player off the page.
    private static let maxUnscrolledRows = 3

    var body: some View {
        if !suggestions.isEmpty {
            Group {
                if suggestions.count > Self.maxUnscrolledRows {
                    ScrollView { rows }.frame(height: 160)
                } else {
                    rows
                }
            }
            .background(Theme.softFill,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("detail.speakerNameSuggestions")
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(suggestions) { row($0) }
        }
        .padding(.vertical, 4)
    }

    private func row(_ suggestion: SpeakerNameSuggestion) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Is \(suggestion.speaker.unnamedSpeakerLabel(names: speakerNames, language: language)) \(suggestion.name)?")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.ink)
                Text(reason(for: suggestion))
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Yes") { onAccept(suggestion) }
                .buttonStyle(.milaNormal)
                .help("Name this speaker \u{201C}\(suggestion.name)\u{201D}")
                .accessibilityIdentifier("detail.speakerNameSuggestion.accept.\(suggestion.speaker)")
            Button { onDismiss(suggestion) } label: { MilaIcon.close.view(size: 15) }
                .buttonStyle(.milaIcon)
                .help("Dismiss this suggestion")
                .accessibilityLabel(Text("Dismiss"))
                .accessibilityIdentifier("detail.speakerNameSuggestion.dismiss.\(suggestion.speaker)")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
    }

    private func reason(for suggestion: SpeakerNameSuggestion) -> String {
        switch suggestion.origin {
        case .localUser:
            return "This is the only voice in a recording from your microphone."
        case .transcript:
            return "\u{201C}\(suggestion.evidence)\u{201D}"
        }
    }
}

/// "Dana  See you on Monday.": the name is part of the text, so a long line
/// wraps under it, and a link, so a click on it isn't one on the line.
enum SpeakerLine {
    private static let link = URL(string: "mila-speaker:rename")!

    /// `isRTL` is how the line is laid out. A name or words in the other
    /// direction keep their own order inside it.
    static func content(name: String?, text: String, isRTL: Bool, size: CGFloat) -> AttributedString {
        guard let name else { return AttributedString(text.directed(in: isRTL)) }
        var link = AttributedString(TextDirection.isolated(name))
        link.font = .system(size: size, weight: .semibold)
        link.link = Self.link
        let words = text.trimmingCharacters(in: .whitespaces)
        let wordsRTL = words.readsRightToLeft(in: isRTL)
        return AttributedString(TextDirection.mark(isRTL)) + link
            + AttributedString("  " + (wordsRTL == isRTL ? words : TextDirection.isolated(words, isRTL: wordsRTL)))
    }
}

extension View {
    /// One element for VoiceOver: the name inside the line is a link, which it
    /// calls dimmed and can't press. "Rename speaker" is an action of the line.
    func spokenLine(name: String?, text: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [name, text].compactMap { $0 }.joined(separator: ": ")))
            .accessibilityAddTraits(.isStaticText)
    }
}

/// One line of a recording's transcript: time, who, what.
struct SegmentRow: View {
    let segment: TranscriptSegment
    let isActive: Bool
    /// Picked for "Delete lines" / ⌘⌫. An outline, so it can be told from
    /// the playback highlight and shown together with it.
    var isSelected: Bool = false
    let showSpeaker: Bool
    /// Color names per person; with one speaker there is nobody to tell apart.
    let useSpeakerColor: Bool
    /// The transcript's language, for `SPEAKER_00` → "Speaker A" / "דובר א׳".
    let language: String
    var isRTL = false
    /// Names the user gave (raw ID → name).
    let speakerNames: [String: String]
    /// Every raw speaker id in the transcript, in order: the targets for
    /// moving a line or merging.
    let allSpeakers: [String]
    let onTap: () -> Void
    /// (raw speaker ID, chosen name or nil to reset)
    let onAssignName: (String, String?) -> Void
    /// Split this line into a new unnamed speaker.
    var onSplit: (() -> Void)?
    /// Move just this line to the given raw speaker id.
    var onMoveLine: ((String) -> Void)?
    /// Merge this row's speaker (first) into another. The caller confirms.
    var onRequestMerge: ((_ from: String, _ into: String) -> Void)?

    @State private var isNaming = false

    private var speaker: String? {
        guard showSpeaker, let raw = segment.speaker, !raw.isEmpty else { return nil }
        return raw
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(formatDuration(segment.start))
                .font(Theme.small.monospacedDigit())
                .foregroundStyle(Theme.muted)
                .fixedSize()
                .frame(minWidth: 38, alignment: .leading)
            line
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background(isActive ? Theme.softFill : .clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .strokeBorder(Theme.accent, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    private var line: some View {
        Text(content)
            .font(.system(size: 15))
            .lineSpacing(4)
            .foregroundStyle(Theme.ink)
            .tint(speaker.map { useSpeakerColor ? $0.speakerColor(names: speakerNames) : Theme.accent })
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { _ in
                isNaming = true
                return .handled
            })
            .popover(isPresented: $isNaming, attachmentAnchor: .point(isRTL ? .topTrailing : .topLeading),
                     arrowEdge: .bottom) {
                if let speaker { picker(for: speaker) }
            }
            .spokenLine(name: shownName, text: segment.text)
            .accessibilityActions {
                if speaker != nil { Button("Rename speaker") { isNaming = true } }
            }
    }

    private var shownName: String? { speaker?.displaySpeakerName(names: speakerNames, language: language) }

    private var content: AttributedString {
        SpeakerLine.content(name: shownName, text: segment.text, isRTL: isRTL, size: 15)
    }

    private func picker(for raw: String) -> some View {
        SpeakerNamePicker(
            defaultLabel: raw.unnamedSpeakerLabel(names: speakerNames, language: language),
            currentName: speakerNames[raw],
            onAssign: { onAssignName(raw, $0) },
            onSplit: onSplit,
            otherSpeakers: allSpeakers.filter { $0 != raw }.map {
                SpeakerChoice(rawID: $0,
                              displayName: $0.displaySpeakerName(names: speakerNames, language: language))
            },
            onMoveLine: onMoveLine,
            onRequestMerge: onRequestMerge.map { merge in { merge(raw, $0) } }
        )
    }
}
