import SwiftUI

/// One Settings page: a title and rows, scrolling when they don't fit.
///
/// Always a `ScrollView`: a page that reports its own height pushes the whole
/// window's content out of view (see `SettingsView`).
struct SettingsPage<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(Theme.settingsTitle)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.bottom, 8)
                    content
                }
                .padding(EdgeInsets(top: 24, leading: 28, bottom: 32, trailing: 28))
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .onChange(of: SettingsNavigation.shared.pendingAnchor, initial: true) { _, anchor in
                guard let anchor, anchor.tab.title == title else { return }
                SettingsNavigation.shared.pendingAnchor = nil
                // Next turn, once the page has laid out.
                DispatchQueue.main.async {
                    withAnimation { proxy.scrollTo(anchor, anchor: .top) }
                }
            }
        }
    }
}

/// A setting: what it is on the left, its control on the right, and a hairline
/// under both.
struct SettingsRow<Control: View>: View {
    var icon: MilaIcon?
    let title: String
    var detail: String?
    var managed: ManagedField?
    /// Off when something belonging to this row follows it.
    var showsLine = true
    @ViewBuilder var control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let icon { SettingsIcon(icon: icon) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.ink)
                if let detail { SettingsNote(detail) }
                if let managed { ManagedSettingNote(field: managed) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control
        }
        .padding(.vertical, 13)
        .overlay(alignment: .bottom) { if showsLine { SettingsLine() } }
    }
}

extension SettingsRow where Control == EmptyView {
    init(icon: MilaIcon? = nil, title: String, detail: String? = nil,
         managed: ManagedField? = nil, showsLine: Bool = true) {
        self.init(icon: icon, title: title, detail: detail, managed: managed,
                  showsLine: showsLine) { EmptyView() }
    }
}

struct SettingsIcon: View {
    let icon: MilaIcon

    var body: some View {
        icon.view(size: 17)
            .foregroundStyle(Theme.muted)
            .frame(width: 32, height: 32)
            .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
    }
}

struct SettingsLine: View {
    var body: some View { Theme.line.frame(height: 1) }
}

/// Small gray text. Takes inline Markdown.
struct SettingsNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(LocalizedStringKey(text))
            .font(Theme.small)
            .foregroundStyle(Theme.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A heading above a group of rows.
struct SettingsHeading: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.sectionHeading)
            .foregroundStyle(Theme.ink)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 24)
            .padding(.bottom, 4)
    }
}

/// Something went wrong or needs attention. Orange icon, plain words.
struct SettingsWarning<Actions: View>: View {
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .font(Theme.small)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                // An empty row would still take the space above it.
                if Actions.self != EmptyView.self { HStack(spacing: 8) { actions } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }
}

extension SettingsWarning where Actions == EmptyView {
    init(_ text: String) { self.init(text: text) { EmptyView() } }
}

/// The part people rarely need, folded away.
struct SettingsAdvanced<Content: View>: View {
    var title = "Advanced"
    @Binding var isExpanded: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    MilaIcon.right.view(size: 13)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text(title).font(.system(size: 14, weight: .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.muted)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title))
            .accessibilityHint(Text(isExpanded ? "Collapse" : "Expand"))
            if isExpanded { content }
        }
        .padding(.top, 6)
    }
}

/// A switch in Mila's green.
struct MilaSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Track(configuration: configuration)
    }

    private struct Track: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            Button { configuration.isOn.toggle() } label: {
                Capsule()
                    .fill(configuration.isOn ? Theme.fill : Theme.switchOff)
                    .frame(width: 38, height: 22)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(.white)
                            .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                            .frame(width: 18, height: 18)
                            .padding(2)
                    }
                    .animation(.easeOut(duration: 0.12), value: configuration.isOn)
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1 : 0.5)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
        }
    }
}

/// A row that is only a switch.
struct SettingsSwitchRow: View {
    var icon: MilaIcon?
    let title: String
    var detail: String?
    var managed: ManagedField?
    var showsLine = true
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(icon: icon, title: title, detail: detail, managed: managed, showsLine: showsLine) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(MilaSwitchStyle())
                .labelsHidden()
                .disabled(managed != nil)
        }
    }
}

/// The current value in a rounded button that opens a menu.
struct SettingsMenu<Items: View>: View {
    let label: String
    let value: String
    @ViewBuilder var items: Items

    var body: some View {
        Menu { items } label: {
            HStack(spacing: 6) {
                Text(value).lineLimit(1).truncationMode(.middle)
                MilaIcon.chevronDown.view(size: 13)
            }
        }
        .milaMenu(SettingsMenuButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(value))
    }
}

private struct SettingsMenuButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.text)
            .foregroundStyle(Theme.ink)
            .frame(maxWidth: 260)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: Theme.Height.button)
            .background(configuration.isPressed ? Theme.hover : Theme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.line))
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.5)
    }
}

/// One of a few choices, shown as pills. The chosen one has a green outline.
struct ChoicePill: View {
    let title: String
    let isChosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isChosen ? Theme.accent : Theme.ink)
                .padding(.horizontal, 12)
                .frame(height: Theme.Height.button)
                .background(isChosen ? Theme.softFill : Theme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(isChosen ? Theme.accent : Theme.line))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

/// "Connected", with a check.
struct ConnectedLabel: View {
    var text = "Connected"

    var body: some View {
        HStack(spacing: 5) {
            MilaIcon.check.view(size: 15)
            Text(text)
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(Theme.accent)
        .fixedSize()
    }
}

extension View {
    /// Mila's text field and text box: hairline border, green when typing.
    func milaField(isFocused: Bool = false) -> some View {
        textFieldStyle(.plain)
            .font(Theme.text)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(Theme.surface,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .strokeBorder(isFocused ? Theme.accent : Theme.line)
            }
            .background {
                if isFocused {
                    RoundedRectangle(cornerRadius: Theme.Radius.small + 3, style: .continuous)
                        .fill(Theme.softFill)
                        .padding(-3)
                }
            }
    }
}

/// A one-line text field that lights up while it has the keyboard.
struct MilaTextField: View {
    let placeholder: String
    @Binding var text: String
    var isSecure = false
    var width: CGFloat?

    @FocusState private var focused: Bool

    init(_ placeholder: String, text: Binding<String>, isSecure: Bool = false, width: CGFloat? = nil) {
        self.placeholder = placeholder
        self._text = text
        self.isSecure = isSecure
        self.width = width
    }

    var body: some View {
        Group {
            if isSecure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
                    .autocorrectionDisabled()
            }
        }
        .focused($focused)
        .milaField(isFocused: focused)
        .frame(width: width)
    }
}

/// A box for a few lines of ordinary writing.
struct MilaTextBox: View {
    let placeholder: String
    @Binding var text: String
    var minHeight: CGFloat = 60
    var takesFocus = false

    @FocusState private var focused: Bool

    init(_ placeholder: String = "", text: Binding<String>, minHeight: CGFloat = 60, takesFocus: Bool = false) {
        self.placeholder = placeholder
        self._text = text
        self.minHeight = minHeight
        self.takesFocus = takesFocus
    }

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 15))
            .scrollContentBackground(.hidden)
            // It grows with its text, so there is never anything to scroll.
            .scrollIndicators(.never)
            // `TextEditor` insets its text by 5; this lines it up with fields.
            .padding(.horizontal, -5)
            .frame(minHeight: minHeight)
            .fixedSize(horizontal: false, vertical: true)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.muted)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .focused($focused)
            .milaField(isFocused: focused)
            .accessibilityHint(Text(placeholder))
            // macOS gives a page's first text field the cursor.
            .onAppear { DispatchQueue.main.async { focused = takesFocus } }
    }
}
