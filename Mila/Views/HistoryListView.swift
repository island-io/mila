import SwiftUI
import AppKit

struct HistoryListView: View {
    let category: HistoryCategory
    @Binding var searchText: String
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        RecordingListPage(title: category.displayName,
                          recordings: store.recordings(in: category),
                          inTrash: category == .recentlyDeleted,
                          searchText: $searchText,
                          search: search,
                          selection: $selection)
    }
}

/// Detail view for the sidebar's `.folder(name)` selection. Reuses the same
/// bucketed history layout so folder views look like the built-in categories.
struct FolderListView: View {
    let folderName: String
    @Binding var searchText: String
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        RecordingListPage(title: folderName,
                          recordings: store.recordings(inFolder: folderName),
                          searchText: $searchText,
                          search: search,
                          selection: $selection)
        .accessibilityIdentifier("folder.list.\(folderName)")
    }
}

/// Detail view for the sidebar's `.defaultFolder` selection. Shows
/// every recording that isn't in the trash, filed or not.
struct DefaultFolderListView: View {
    @Binding var searchText: String
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        RecordingListPage(title: "All recordings",
                          recordings: store.recordings(in: .transcriptions),
                          searchText: $searchText,
                          search: search,
                          selection: $selection)
        .accessibilityIdentifier("folder.list.default")
    }
}

/// Detail view for the sidebar's "No folder".
struct UnfiledListView: View {
    @Binding var searchText: String
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        RecordingListPage(title: "No folder",
                          recordings: store.recordings(in: .transcriptions).filter { $0.folder == nil },
                          isUnfiled: true,
                          searchText: $searchText,
                          search: search,
                          selection: $selection)
        .accessibilityIdentifier("folder.list.unfiled")
    }
}

/// One page of recordings: its name, a search field and the list.
private struct RecordingListPage: View {
    let title: String
    let recordings: [Recording]
    var inTrash = false
    /// With the card that sorts them.
    var isUnfiled = false
    /// What is in the field. `search` is the same text after a short pause,
    /// which is what filters (see `ContentView.debouncedSearch`).
    @Binding var searchText: String
    let search: String
    @Binding var selection: SidebarSelection?

    private var emptyText: String {
        inTrash ? "Trash is empty." : "No recordings here yet."
    }

    var body: some View {
        RecordingListWithBulkActions(inTrash: inTrash) {
            VStack(alignment: .leading, spacing: 30) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(title)
                            .font(Theme.pageTitle)
                            .tracking(-0.4)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                        if inTrash {
                            Spacer()
                            EmptyTrashButton().buttonStyle(.milaNormal)
                        }
                    }
                    if isUnfiled { UnfiledCard(recordings: recordings) }
                    // The card says it when there are none.
                    if !isUnfiled || !recordings.isEmpty { SearchField(text: $searchText) }
                }
                // Also when empty: it tells the bulk selection which rows are
                // left, or Delete would reach the ones that were just filed.
                BucketedRecordingsView(recordings: recordings,
                                       search: isUnfiled && recordings.isEmpty ? "" : search,
                                       emptyText: isUnfiled ? "" : emptyText, selection: $selection)
            }
            .padding(.horizontal, 28)
            .padding(.top, 6)
            .padding(.bottom, 40)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct SearchField: View {
    @Binding var text: String
    @EnvironmentObject private var multi: RecordingMultiSelection
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField("Search", text: $text)
                .textFieldStyle(.plain)
                .font(Theme.text)
                .focused($focused)
                .onExitCommand { text = ""; focused = false }
                .onKeyPress(.downArrow) {
                    guard multi.move(down: true) else { return .ignored }
                    focused = false
                    return .handled
                }
                .accessibilityLabel("Search recordings")
                .accessibilityIdentifier("recordings.search")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: 320)
        .frame(height: 40)
        .background(Theme.surface, in: shape)
        .overlay(shape.strokeBorder(focused ? Theme.accent : Theme.line))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        // ⌘F, as in every other Mac app.
        .background {
            Button("Search") { focused = true }
                .keyboardShortcut("f")
                .hidden()
                .accessibilityHidden(true)
        }
        // macOS gives a page's first text field the cursor. The Delete and
        // arrow keys belong to the list until someone clicks the field.
        .onAppear { DispatchQueue.main.async { focused = false } }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
    }
}

/// How a recording looks in every list: name, when, how long, where from,
/// and the folder it is in.
struct RecordingRowLabel: View {
    let recording: Recording
    var isChecked = false
    /// 0...1 while this recording is being transcribed.
    var progress: Double?
    /// Off while the row's buttons are in its place.
    var showsFolder = true

    @EnvironmentObject private var organizer: RecordingOrganizer

    var body: some View {
        HStack(spacing: 12) {
            icon.view()
                .foregroundStyle(Theme.muted)
                .frame(width: 32, height: 32)
                .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if isChecked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white, Theme.fill)
                            .offset(x: 4, y: 4)
                    }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(recording.title)
                    .font(Theme.text.weight(.medium))
                    .foregroundStyle(recording.isNameTemporary ? Theme.muted : Theme.ink)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(details)
                        .lineLimit(1)
                        .help(recording.visibleTranscriptionFailureReason ?? "")
                    if let progress {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .frame(width: 80, height: 4)
                    }
                }
                .font(Theme.small)
                .foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 12)
            if showsFolder, let folder = recording.folder {
                FolderChip(name: folder)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 62)
    }

    /// Its first drawing's kind, once it has been visualized.
    private var icon: MilaIcon {
        switch recording.visuals?.latest?.slides.first?.kind {
        case .flow: return .flow
        case .timeline: return .timeline
        case .list, .text: return .list
        case nil: return .mic
        }
    }

    private var details: String { Self.details(of: recording, isNaming: organizer.isNaming(recording)) }

    static func details(of recording: Recording, isNaming: Bool) -> String {
        var parts = [
            recording.createdAt.formatted(.dateTime.hour().minute()),
            LengthText.length(recording.duration),
            recording.sourceName,
        ]
        if let sharedBy = recording.sharedBy { parts.append("Shared by \(sharedBy)") }
        if recording.isTranscriptionDeferred {
            parts.append("Not transcribed")
        } else if recording.visibleTranscriptionFailureReason != nil {
            parts.append("Transcription failed")
        } else if recording.status == .failed, recording.segments.isEmpty {
            // From before a reason was kept, or cut off by a quit.
            parts.append("Not transcribed")
        } else if recording.status == .running {
            parts.append("Transcribing…")
        } else if recording.status == .pending {
            parts.append("Waiting")
        } else if isNaming {
            parts.append("Naming…")
        }
        return parts.joined(separator: " · ")
    }
}

private struct RecordingListWithBulkActions<Content: View>: View {
    let inTrash: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            // Constrain the content to the detail pane and give the action
            // bar its own hit-test area outside the scroll view.
            ScrollViewReader { scroll in
                ScrollView { content }
                    .modifier(ScrollsToMovedRow(scroll: scroll))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            RecordingBulkActionBar(inTrash: inTrash)
        }
    }
}

/// Keeps the row the arrow keys moved to on screen. A modifier of its own for
/// the reason below.
private struct ScrollsToMovedRow: ViewModifier {
    let scroll: ScrollViewProxy

    @EnvironmentObject private var multi: RecordingMultiSelection

    func body(content: Content) -> some View {
        content.onChange(of: multi.movedTo) { _, id in
            if let id { scroll.scrollTo(id) }
        }
    }
}

/// Hands a list's row order to the bulk selection. A modifier of its own so
/// that, of the whole list, only this and the rows observe the selection: a
/// ⌘-click or ⇧-click re-runs them, not `filterRecordings` and
/// `bucketByDate` over the library (#408).
private struct VisibleOrderReporter: ViewModifier {
    let order: [UUID]

    @EnvironmentObject private var multi: RecordingMultiSelection

    func body(content: Content) -> some View {
        content.onChange(of: order, initial: true) { _, order in
            multi.setVisible(order)
        }
    }
}

struct BucketedRecordingsView: View {
    let recordings: [Recording]
    let search: String
    let emptyText: String
    @Binding var selection: SidebarSelection?

    var body: some View {
        let filtered = filterRecordings(recordings, search: search)
        let buckets = bucketByDate(filtered)
        // Top-to-bottom order as shown, which is what ⇧-click ranges and
        // ⌘A run over (buckets can reorder rows relative to `filtered`).
        let visibleOrder = buckets.flatMap { $0.items.map(\.id) }

        list(filtered: filtered, buckets: buckets)
            .modifier(VisibleOrderReporter(order: visibleOrder))
    }

    @ViewBuilder
    private func list(filtered: [Recording], buckets: [DateBucket]) -> some View {
        if filtered.isEmpty {
            emptyState
        } else {
            // ONE lazy stack whose children are the bucket headers and the
            // rows themselves: a plain VStack built a row view for every
            // recording in the category, visible or not. Do not nest lazy
            // stacks or put the card background on one. An inner lazy stack
            // gets no viewport of its own, so a background sized to it
            // follows an estimated height and can be drawn in the wrong
            // place while scrolling. Each row draws its own slice of the
            // card instead, so the card always matches the rows that exist.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(buckets.enumerated()), id: \.element.label) { bucketIndex, bucket in
                    Text(bucket.label)
                        .font(Theme.sectionHeading)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, bucketIndex == 0 ? 0 : 30)
                        .padding(.bottom, 8)

                    ForEach(Array(bucket.items.enumerated()), id: \.element.id) { idx, rec in
                        let isFirst = idx == 0
                        let isLast = idx == bucket.items.count - 1
                        let radius = Theme.Radius.list
                        let card = UnevenRoundedRectangle(
                            topLeadingRadius: isFirst ? radius : 0,
                            bottomLeadingRadius: isLast ? radius : 0,
                            bottomTrailingRadius: isLast ? radius : 0,
                            topTrailingRadius: isFirst ? radius : 0,
                            style: .continuous)
                        HistoryRow(recording: rec, selection: $selection)
                            .padding(.vertical, 1)
                            // The row's hover and selection fill is a plain
                            // rectangle. Clip it to the card, or the first
                            // and last rows show square corners on hover.
                            .clipShape(card)
                            // Every row draws its own border; the next row's
                            // top edge covers this one's bottom edge, so
                            // there is a single line between them.
                            .overlay(card.strokeBorder(Theme.line))
                            .padding(.top, isFirst ? 0 : -1)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        Text(search.trimmingCharacters(in: .whitespaces).isEmpty
             ? emptyText
             : "Nothing matches “\(search)”.")
            .font(Theme.text)
            .foregroundStyle(Theme.muted)
    }
}

private struct HistoryRow: View {
    let recording: Recording
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var transcription: TranscriptionService
    @EnvironmentObject private var multi: RecordingMultiSelection

    var body: some View {
        let isChecked = multi.contains(recording.id)
        let isSelected: Bool = {
            if isChecked { return true }
            if case .recording(let id) = selection, id == recording.id { return true }
            return false
        }()

        let isTranscribing = transcription.activeRecordingID == recording.id
            && transcription.stoppingRecordingID != recording.id

        RecordingRow(recording: recording, selection: $selection, isSelected: isSelected) { showsButtons in
            RecordingRowLabel(recording: recording,
                              isChecked: isChecked,
                              progress: isTranscribing ? transcription.progress : nil,
                              showsFolder: !showsButtons)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isChecked ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { open() }
                .accessibilityIdentifier("history.row.\(recording.title)")
        }
        .onTapGesture { tapped() }
        // Trashed rows can't be dragged into a folder — they're already in
        // the bin, restoring them via drag would be a UX surprise. Other
        // rows carry their id as a `RecordingDragPayload` so the sidebar
        // folder rows can pick them up via `.dropDestination`; one of several
        // checked rows carries the whole selection.
        .draggable(recording.isTrashed
                   ? RecordingDragPayload(id: UUID())   // unused — won't be matched
                   : RecordingDragPayload(id: recording.id, ids: multi.dragIDs(for: recording.id)))
    }

    /// Plain click opens the recording. ⌘-click toggles the row into the
    /// bulk selection and ⇧-click adds a range, both without leaving the
    /// list, as in Finder.
    private func tapped() {
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.shift) {
            // A focused search field would otherwise take the Delete key
            // meant for the selection. Its text stays.
            if let window = NSApp.keyWindow,
               RecordingListKeyMonitor.Coordinator.isEditingText(window.firstResponder) {
                window.makeFirstResponder(nil)
            }
            if flags.contains(.command) {
                multi.toggle(recording.id)
            } else {
                multi.extend(to: recording.id)
            }
            return
        }
        open()
    }

    private func open() {
        multi.clear()
        selection = .recording(recording.id)
    }
}

/// Bulk "Empty Trash" action in the "Recently Deleted" page's heading. Gated behind a confirmation dialog — like the per-row "Delete
/// Permanently", there's no undo. Disabled while the trash is empty.
struct EmptyTrashButton: View {
    @EnvironmentObject private var store: RecordingStore
    @State private var confirming = false

    var body: some View {
        let count = store.recordings(in: .recentlyDeleted).count
        Button(role: .destructive) {
            confirming = true
        } label: {
            Text("Empty Trash")
        }
        .disabled(count == 0)
        .help("Permanently delete everything in the trash")
        .accessibilityIdentifier("trash.empty")
        .confirmationDialog(
            "Empty Trash?",
            isPresented: $confirming,
            titleVisibility: .visible
        ) {
            Button("Delete \(count) Recording\(count == 1 ? "" : "s")", role: .destructive) {
                store.emptyTrash()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The audio files and any transcripts will be permanently deleted. This can't be undone.")
        }
    }
}

func filterRecordings(_ recs: [Recording], search: String) -> [Recording] {
    let q = search.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return recs }
    // Case- and diacritic-insensitive, searched in place. Keep `locale:`.
    // Without it, Foundation compares character by character, which
    // measured 3-5x SLOWER on a miss than the old `lowercased().contains`.
    // Misses are the common case, since most transcripts don't match.
    // With a locale it uses ICU's string search, which measured 3-4x FASTER
    // than the old code on English and Hebrew transcripts alike (#408).
    // The locale is FIXED, not `.current`. Under a Turkish locale "invoice"
    // stops matching "INVOICE" (dotted/dotless i), and results would vary
    // from Mac to Mac.
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    return recs.filter { r in
        // The long one last.
        r.title.range(of: q, options: options, locale: searchLocale) != nil
            || r.sharedBy?.range(of: q, options: options, locale: searchLocale) != nil
            || r.speakerNames.values.contains { $0.range(of: q, options: options, locale: searchLocale) != nil }
            || r.fullText.range(of: q, options: options, locale: searchLocale) != nil
    }
}

/// See `filterRecordings`: a fixed locale gives the same matching on every
/// Mac and still takes Foundation's fast, locale-aware search path.
private let searchLocale = Locale(identifier: "en_US_POSIX")

struct DateBucket {
    let label: String
    let items: [Recording]
}

func bucketByDate(_ recs: [Recording]) -> [DateBucket] {
    let cal = Calendar.current
    let now = Date()

    let weekdayFmt = DateFormatter()
    weekdayFmt.dateFormat = "EEEE"
    let dateFmt = DateFormatter()
    dateFmt.dateStyle = .long

    var todayItems: [Recording] = []
    var yesterdayItems: [Recording] = []
    var weekItems: [(key: String, recs: [Recording])] = []
    var olderItems: [(key: String, recs: [Recording])] = []

    func appendInto(_ list: inout [(key: String, recs: [Recording])], key: String, rec: Recording) {
        if let idx = list.firstIndex(where: { $0.key == key }) {
            list[idx].recs.append(rec)
        } else {
            list.append((key: key, recs: [rec]))
        }
    }

    for r in recs {
        let date = r.createdAt
        if cal.isDateInToday(date) {
            todayItems.append(r)
        } else if cal.isDateInYesterday(date) {
            yesterdayItems.append(r)
        } else if let days = cal.dateComponents([.day],
                                                from: cal.startOfDay(for: date),
                                                to: cal.startOfDay(for: now)).day,
                  days >= 0, days < 7 {
            appendInto(&weekItems, key: weekdayFmt.string(from: date), rec: r)
        } else {
            appendInto(&olderItems, key: dateFmt.string(from: date), rec: r)
        }
    }

    var buckets: [DateBucket] = []
    if !todayItems.isEmpty { buckets.append(DateBucket(label: "Today", items: todayItems)) }
    if !yesterdayItems.isEmpty { buckets.append(DateBucket(label: "Yesterday", items: yesterdayItems)) }
    for w in weekItems { buckets.append(DateBucket(label: w.key, items: w.recs)) }
    for o in olderItems { buckets.append(DateBucket(label: o.key, items: o.recs)) }
    return buckets
}
