import SwiftUI

/// A dialog's title with one line under it.
struct DialogTitle: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(Theme.dialogTitle)
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail)
                    .font(Theme.text)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
    }
}

/// Name and value rows in a grouped list.
struct DialogFacts: View {
    let rows: [(name: String, value: String)]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Theme.line.frame(height: 1) }
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text(row.name).foregroundStyle(Theme.muted)
                    Spacer(minLength: 0)
                    Text(row.value)
                        .foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                .font(Theme.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
        .groupedList()
    }
}

/// A row in a small popover that picks something.
struct PopoverRow<Label: View>: View {
    var isChosen = false
    /// The row Return picks.
    var isHighlighted = false
    let action: () -> Void
    @ViewBuilder var label: Label

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label
                Spacer(minLength: 0)
                if isChosen { MilaIcon.check.view(size: 14).foregroundStyle(Theme.accent) }
            }
            .font(Theme.text)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(hovering || isHighlighted ? Theme.hover : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .padding(.horizontal, 6)
    }
}
