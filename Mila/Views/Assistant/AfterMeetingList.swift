import SwiftUI

/// On a recording's Notes: what was sent, what wasn't, and "Try again".
struct AfterMeetingList: View {
    let recording: Recording
    @EnvironmentObject private var runner: AfterMeetingRunner

    var body: some View {
        if !recording.afterMeeting.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("After the meeting")
                    .font(Theme.sectionHeading)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 16)
                    .padding(.bottom, 10)
                ForEach(recording.afterMeeting) { row($0) }
                if recording.afterMeeting.contains(where: { $0.state == .waiting }) {
                    Button("Don't send for this recording") { runner.turnOff(for: recording.id) }
                        .buttonStyle(.milaPlain)
                        .padding(.leading, -12)
                        .accessibilityIdentifier("detail.afterMeeting.turnOff")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("detail.afterMeeting")
        }
    }

    private func row(_ item: AfterMeetingItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            icon(item).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
            Text(verbatim: text(item))
                .font(Theme.text)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let title = again(item) {
                Button(title) { Task { await runner.tryAgain(item.kind, for: recording.id) } }
                    .buttonStyle(.milaNormal)
                    .fixedSize()
                    .accessibilityIdentifier("detail.afterMeeting.\(item.kind.rawValue).again")
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func icon(_ item: AfterMeetingItem) -> some View {
        switch item.state {
        case .sent: MilaIcon.check.view(size: 15).foregroundStyle(Theme.muted)
        case .waiting where item.detail != nil:
            Image(systemName: "clock")
                .font(.system(size: 12)).foregroundStyle(Theme.muted).frame(width: 15, height: 15)
                .accessibilityHidden(true)
        case .waiting, .sending: ProgressView().controlSize(.mini).frame(width: 15, height: 15)
        case .failed, .maybe:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12)).foregroundStyle(.orange).frame(width: 15, height: 15)
                .accessibilityHidden(true)
        case .skipped: MilaIcon.close.view(size: 13).foregroundStyle(Theme.muted).frame(width: 15, height: 15)
        }
    }

    private func again(_ item: AfterMeetingItem) -> String? {
        switch item.state {
        case .failed, .maybe: return "Try again"
        case .skipped:
            guard item.detail == AfterMeetingRunner.turnedOff(item.kind) else { return "Try again" }
            return item.kind == .custom ? "Do it" : "Send it"
        case .waiting, .sending, .sent: return nil
        }
    }

    private func text(_ item: AfterMeetingItem) -> String {
        let name = item.kind == .slack ? "Slack" : item.kind == .gmail ? "Gmail" : "Your own step"
        switch item.state {
        case .waiting: return "\(name): \(item.detail ?? "when the summary is ready")"
        case .sending: return "\(name): on its way"
        // Which one it was, when there is more than one.
        case .failed, .skipped, .maybe:
            let detail = item.detail ?? "Not sent."
            return detail.localizedCaseInsensitiveContains(name) ? detail : "\(name): \(detail)"
        case .sent: return item.detail ?? "Sent"
        }
    }
}
