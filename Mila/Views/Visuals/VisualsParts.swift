import SwiftUI

extension Slide.Kind {
    var icon: MilaIcon {
        switch self {
        case .flow: return .flow
        case .list: return .list
        case .timeline: return .timeline
        case .text: return .pen
        }
    }
}

/// Where the same controls are shown.
enum VisualsPlace { case live, past, present }

/// One button per slide. In the Present window only their icons.
struct SlideTabs: View {
    @ObservedObject var visuals: VisualsController
    var iconsOnly = false

    var body: some View {
        let shown = visuals.slide?.id
        ForEach(visuals.slides) { slide in
            let isShown = slide.id == shown
            Button { visuals.select(slide.id) } label: {
                HStack(spacing: 7) {
                    slide.kind.icon.view(size: 15)
                    if !iconsOnly { Text(verbatim: slide.title).frame(maxWidth: 220).fixedSize() }
                }
            }
            .buttonStyle(SlideTabStyle(isShown: isShown, isRound: iconsOnly))
            .help(slide.title)
            .accessibilityLabel(slide.title)
            .accessibilityAddTraits(isShown ? .isSelected : [])
        }
    }
}

/// The tabs above a slide. They can be wider than the page, and then the one
/// of the slide on screen is scrolled to.
struct SlideTabStrip: View {
    @ObservedObject var visuals: VisualsController

    var body: some View {
        ScrollViewReader { tabs in
            ScrollView(.horizontal) { HStack(spacing: 4) { SlideTabs(visuals: visuals) } }
                .scrollIndicators(.never)
                .onChange(of: visuals.slide?.id, initial: true) { _, shown in
                    guard let shown else { return }
                    // After a new drawing's tabs are there.
                    DispatchQueue.main.async { tabs.scrollTo(shown) }
                }
        }
    }
}

private struct SlideTabStyle: ButtonStyle {
    let isShown: Bool
    let isRound: Bool

    func makeBody(configuration: Configuration) -> some View {
        Chrome(isShown: isShown, isRound: isRound, configuration: configuration)
    }

    private struct Chrome: View {
        let isShown: Bool, isRound: Bool
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(isShown || hovering ? Theme.ink : Theme.muted)
                .padding(.horizontal, isRound ? 0 : 12)
                .frame(width: isRound ? Theme.Height.button : nil, height: Theme.Height.button)
                .background(isShown || hovering ? Theme.hover : .clear, in: Capsule())
                .contentShape(Capsule())
                .onHover { hovering = $0 }
        }
    }
}

/// The slide in its frame, faded while it is being drawn.
struct SlideStage: View {
    @ObservedObject var visuals: VisualsController
    var isFramed = true

    var body: some View {
        SlideView(slide: visuals.slide, changed: visuals.changedParts)
            .opacity(visuals.isBusy ? 0.35 : 1)
            .animation(.easeOut(duration: 0.2), value: visuals.isBusy)
            .frame(minHeight: 120)
            .background(Theme.slide)
            .clipShape(RoundedRectangle(cornerRadius: isFramed ? Theme.Radius.large : 0, style: .continuous))
            .overlay {
                if isFramed {
                    RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous).strokeBorder(Theme.line)
                }
            }
            .accessibilityIdentifier("visuals.slide")
    }
}

/// Under the slide: what is happening, or which version this is and what is
/// new in it.
struct VisualsCaption: View {
    @ObservedObject var visuals: VisualsController
    /// The Present window keeps it on one line.
    var isOneLine = false

    var body: some View {
        HStack(spacing: 10) {
            switch visuals.state {
            case .listening:
                RecordingDot()
                Text("Listening")
                Text("Say what to change").modifier(HeardText(lines: 1))
            case .drawing:
                ProgressView().controlSize(.small)
                Text("Drawing")
            case .changing(let heard):
                ProgressView().controlSize(.small)
                Text("Changing the drawing").fixedSize()
                if let heard { Text(verbatim: "“\(heard)”").modifier(HeardText(lines: isOneLine ? 1 : 3)) }
            case .failed(let message):
                versions
                Text(verbatim: message)
                    .foregroundStyle(Theme.red)
                    .lineLimit(isOneLine ? 1 : 3)
                    .help(message)
                Button("Try again") { visuals.tryAgain() }.buttonStyle(.milaPlain)
            case .idle:
                versions
                if visuals.canGoForward {
                    Button("Back to the latest") { visuals.latest() }.buttonStyle(.milaPlain)
                } else if let note = visuals.version?.note {
                    Text(verbatim: note)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                        .help(note)
                }
            }
        }
        .font(Theme.small)
        .foregroundStyle(Theme.muted)
        .frame(minHeight: 32, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visuals.caption")
    }

    @ViewBuilder
    private var versions: some View {
        let count = visuals.board.versions.count
        if count > 1, let index = visuals.index {
            HStack(spacing: 4) {
                Button { visuals.back() } label: { MilaIcon.left.view(size: 14) }
                    .disabled(!visuals.canGoBack)
                    .help("Earlier drawing")
                    .accessibilityLabel("Earlier drawing")
                Text("\(index + 1) of \(count)").monospacedDigit().fixedSize()
                Button { visuals.forward() } label: { MilaIcon.right.view(size: 14) }
                    .disabled(!visuals.canGoForward)
                    .help("Later drawing")
                    .accessibilityLabel("Later drawing")
            }
            .buttonStyle(.milaIcon)
        }
    }

    private struct HeardText: ViewModifier {
        let lines: Int
        func body(content: Content) -> some View {
            content.font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(lines)
        }
    }
}

/// Where the user types how the drawing should change, like a message to an
/// AI. The one place besides "Say a change", so the two sit together.
struct ChangeField: View {
    @ObservedObject var visuals: VisualsController
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        let isRTL = draft.isPredominantlyRTL
        let canSend = visuals.canChange && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Write what to change in the drawing", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.text)
                .foregroundStyle(Theme.ink)
                .lineLimit(1...4)
                .multilineTextAlignment(isRTL ? .trailing : .leading)
                .focused($isFocused)
                .onSubmit(send)
                .padding(.vertical, 7)
                .accessibilityLabel("What to change in the drawing")
                .accessibilityIdentifier("visuals.write")
            Button(action: send) { MilaIcon.send.view(size: 16) }
                .buttonStyle(SendButtonStyle())
                .disabled(!canSend)
                .help("Change the drawing")
                .accessibilityLabel("Change the drawing")
                .accessibilityIdentifier("visuals.write.send")
        }
        .padding(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 6))
        .background(Theme.surface, in: shape)
        .overlay { shape.strokeBorder(isFocused ? Theme.accent : Theme.line) }
        .contentShape(shape)
        .onTapGesture { isFocused = true }
        .onAppear { if draft.isEmpty { draft = visuals.draft } }
        .onChange(of: draft) { visuals.draft = draft }
        .onChange(of: visuals.state, initial: true) { _, state in
            // Sent: the caption shows it. It comes back if nothing came of it.
            guard let typed = visuals.typed else { return }
            if case .changing = state {
                if VisualsAnswer.line(draft, 600) == typed { draft = "" }
            } else if draft.isEmpty {
                draft = typed
            }
        }
    }

    private var shape: some InsettableShape { RoundedRectangle(cornerRadius: 21, style: .continuous) }

    private func send() {
        visuals.write(draft)
        isFocused = true
    }

    private struct SendButtonStyle: ButtonStyle {
        @Environment(\.isEnabled) private var isEnabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(isEnabled ? .white : Theme.muted)
                .frame(width: 32, height: 32)
                .background(isEnabled ? Theme.fill : Theme.hover, in: Circle())
                .contentShape(Circle())
                .opacity(configuration.isPressed ? 0.8 : 1)
        }
    }
}

/// Draw, and ask for a change. Two rows, except in the Present window, which
/// others see: there a change is only said.
struct VisualsControls: View {
    @ObservedObject var visuals: VisualsController
    let place: VisualsPlace
    /// Lines said since the drawing, for a running recording.
    var newLines = 0
    @State private var isWide = false

    var body: some View {
        if place == .present {
            buttons
        } else {
            // On one line where there is room: the drawing gets the height.
            // One layout or the other, so the field keeps its text and focus.
            let layout = isWide && place == .past
                ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 8))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            layout {
                if visuals.hasSlides { ChangeField(visuals: visuals) }
                buttons.fixedSize(horizontal: isWide && place == .past, vertical: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Bool.self) { $0.size.width >= 660 } action: { isWide = $0 }
        }
    }

    private var buttons: some View {
        let isOff = visuals.isBusy || visuals.isListening
        return HStack(spacing: 8) {
            Button { visuals.draw() } label: {
                label(.flow, visuals.isLive ? "Visualize now" : "Visualize again")
            }
            .buttonStyle(VisualsButtonStyle(kind: .primary))
            .disabled(isOff || (visuals.isLive && newLines == 0))
            .accessibilityIdentifier("visuals.draw")

            if visuals.isListening {
                Button { visuals.finishTalking() } label: { label(.mic, "Done talking", blinks: true) }
                    .buttonStyle(VisualsButtonStyle(kind: .talk))
                    .accessibilityIdentifier("visuals.talk.done")
                Button("Cancel") { visuals.cancelTalking() }
                    .buttonStyle(VisualsButtonStyle(kind: .plain))
                    .accessibilityIdentifier("visuals.talk.cancel")
            } else {
                Button { visuals.startTalking() } label: { label(.mic, "Say a change") }
                    .buttonStyle(VisualsButtonStyle(kind: .normal))
                    .disabled(visuals.isBusy || !visuals.hasSlides)
                    .help("Your words change the drawing and stay out of the transcript")
                    .accessibilityIdentifier("visuals.talk")
            }
            if place == .live, !isOff, let note = visuals.newLinesNote(newLines) {
                Text(note)
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
        }
    }

    private func label(_ icon: MilaIcon, _ text: String, blinks: Bool = false) -> some View {
        HStack(spacing: 7) {
            if blinks { BlinkingIcon(icon: icon) } else { icon.view(size: 16) }
            Text(text)
        }
    }
}

private struct BlinkingIcon: View {
    let icon: MilaIcon
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Steps, not an endless SwiftUI animation: that would lay the page out
        // on every frame while the user talks.
        TimelineView(.periodic(from: .now, by: 0.6)) { context in
            let isDim = !reduceMotion && Int(context.date.timeIntervalSinceReferenceDate / 0.6) % 2 == 1
            icon.view(size: 16).opacity(isDim ? 0.35 : 1)
        }
    }
}

/// The big buttons under a drawing.
private struct VisualsButtonStyle: ButtonStyle {
    enum Kind { case primary, normal, plain, talk }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View { Chrome(kind: kind, configuration: configuration) }

    private struct Chrome: View {
        let kind: Kind
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let isHot = hovering && isEnabled
            configuration.label
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(kind == .primary || kind == .talk ? .white : kind == .plain && !isHot ? Theme.muted : Theme.ink)
                .padding(.horizontal, kind == .plain ? 12 : 18)
                .frame(height: 40)
                .background(fill(isHot), in: Capsule())
                .overlay { if kind == .normal { Capsule().strokeBorder(Theme.line) } }
                .contentShape(Capsule())
                .opacity(!isEnabled ? 0.5 : (configuration.isPressed ? 0.8 : 1))
                .onHover { hovering = $0 }
        }

        private func fill(_ isHot: Bool) -> Color {
            switch kind {
            case .primary: return Theme.fill
            case .talk: return Theme.red
            case .normal: return isHot ? Theme.hover : Theme.surface
            case .plain: return isHot ? Theme.hover : .clear
            }
        }
    }
}
