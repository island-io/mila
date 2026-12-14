import SwiftUI
import AppKit

struct HistoryListView: View {
    let category: HistoryCategory
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    init(category: HistoryCategory,
         search: String = "",
         selection: Binding<SidebarSelection?>) {
        self.category = category
        self.search = search
        self._selection = selection
    }

    var body: some View {
        RecordingListWithBulkActions(inTrash: category == .recentlyDeleted) {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(category.displayName)
                        .font(.title2.weight(.semibold))
                    if category == .recentlyDeleted {
                        Spacer()
                        EmptyTrashButton()
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)

                BucketedRecordingsView(
                    recordings: store.recordings(in: category),
                    search: search,
                    selection: $selection
                )
                .padding(.horizontal, 24)
            }
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Detail view for the sidebar's `.folder(name)` selection. Reuses the same
/// bucketed history layout so folder views look like the built-in categories.
struct FolderListView: View {
    let folderName: String
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        RecordingListWithBulkActions(inTrash: false) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill").foregroundStyle(.tint)
                    Text(folderName).font(.title2.weight(.semibold))
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)

                BucketedRecordingsView(
                    recordings: store.recordings(inFolder: folderName),
                    search: search,
                    selection: $selection
                )
                .padding(.horizontal, 24)
            }
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("folder.list.\(folderName)")
    }
}

/// Detail view for the sidebar's `.defaultFolder` selection. Shows
/// everything the user hasn't filed away yet — the catch-all bucket that
/// replaces the old History categories.
struct DefaultFolderListView: View {
    let search: String
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var store: RecordingStore

    var body: some View {
        RecordingListWithBulkActions(inTrash: false) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 8) {
                    Image(systemName: "tray.fill").foregroundStyle(.tint)
                    Text("All Transcriptions").font(.title2.weight(.semibold))
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)

                BucketedRecordingsView(
                    recordings: store.unfiledRecordings(),
                    search: search,
                    selection: $selection
                )
                .padding(.horizontal, 24)
            }
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("folder.list.default")
    }
}

private struct RecordingListWithBulkActions<Content: View>: View {
    let inTrash: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            // Constrain the content to the detail pane and give the action
            // bar its own hit-test area outside the scroll view.
            ScrollView { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            RecordingBulkActionBar(inTrash: inTrash)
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
            HStack {
                Spacer()
                emptyState
                Spacer()
            }
            .padding(.top, 60)
        } else {
            // ONE lazy stack whose children are the bucket headers and the
            // rows themselves: a plain VStack built a row view for every
            // recording in the category, visible or not. Do not nest lazy
            // stacks or put the card background on one. An inner lazy stack
            // gets no viewport of its own, so a background sized to it
            // follows an estimated height and can be drawn in the wrong
            // place while scrolling. Each row draws its own slice of the
            // card instead, so the card always matches the rows that exist.
            // Rows still vary in height (0-2 preview lines), so the scroll
            // bar can adjust as rows not yet built are measured. That is
            // normal for any lazy stack.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(buckets.enumerated()), id: \.element.label) { bucketIndex, bucket in
                    Text(bucket.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                        .padding(.top, bucketIndex == 0 ? 0 : 24)
                        .padding(.bottom, 6)

                    ForEach(Array(bucket.items.enumerated()), id: \.element.id) { idx, rec in
                        let isFirst = idx == 0
                        let isLast = idx == bucket.items.count - 1
                        let card = UnevenRoundedRectangle(
                            topLeadingRadius: isFirst ? 10 : 0,
                            bottomLeadingRadius: isLast ? 10 : 0,
                            bottomTrailingRadius: isLast ? 10 : 0,
                            topTrailingRadius: isFirst ? 10 : 0)
                        VStack(spacing: 0) {
                            HistoryRow(recording: rec, selection: $selection)
                            if !isLast {
                                Divider().padding(.leading, 36)
                            }
                        }
                        .background(.regularMaterial, in: card)
                        // The row's hover and selection fill is a plain
                        // rectangle. Clip it to the card, or the first and
                        // last rows show square corners on hover.
                        .clipShape(card)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if search.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView(
                "Nothing here yet",
                systemImage: "tray",
                description: Text("New recordings will appear in this list.")
            )
        } else {
            ContentUnavailableView.search(text: search)
        }
    }
}

private struct HistoryRow: View {
    let recording: Recording
    @Binding var selection: SidebarSelection?

    @EnvironmentObject private var transcription: TranscriptionService
    @EnvironmentObject private var multi: RecordingMultiSelection

    @State private var hovering = false

    var body: some View {
        let isChecked = multi.contains(recording.id)
        let isSelected: Bool = {
            if isChecked { return true }
            if case .recording(let id) = selection, id == recording.id { return true }
            return false
        }()

        HStack(alignment: .top, spacing: 12) {
            RecordingSourceBadge(recording: recording, size: 24)
                .padding(.top, 2)
                .overlay(alignment: .bottomTrailing) {
                    if isChecked {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white, Color.accentColor)
                            .offset(x: 4, y: 4)
                    }
                }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(recording.title)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(formatDuration(recording.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if !preview.isEmpty {
                    Text(preview)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 6) {
                    Text(recording.createdAt, format: .dateTime.hour().minute())
                    Text("·")
                    Text(recording.detectedMeetingApp?.info.displayName ?? recording.source.displayName)
                    if let sharedBy = recording.sharedBy {
                        Text("·")
                        Text("Shared by \(sharedBy)")
                            .lineLimit(1)
                    }
                    // A stopped transcription leaves no preview text, so say
                    // why the row is bare.
                    if recording.isTranscriptionDeferred {
                        Text("·")
                        Text("Not transcribed")
                    } else if let reason = recording.visibleTranscriptionFailureReason {
                        // Same cue for a pass that failed, with the reason a
                        // hover away (#376).
                        Text("·")
                        Text("Transcription failed")
                            .help(reason)
                    }
                    if transcription.activeRecordingID == recording.id,
                       transcription.stoppingRecordingID != recording.id {
                        Text("·")
                        ProgressView(value: transcription.progress)
                            .progressViewStyle(.linear)
                            .frame(width: 80)
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isSelected
                ? Color.accentColor.opacity(0.18)
                : (hovering ? Color.primary.opacity(0.04) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { tapped() }
        // Trashed rows can't be dragged into a folder — they're already in
        // the bin, restoring them via drag would be a UX surprise. Other
        // rows carry their id as a `RecordingDragPayload` so the sidebar
        // folder rows can pick them up via `.dropDestination`; one of several
        // checked rows carries the whole selection.
        .draggable(recording.isTrashed
                   ? RecordingDragPayload(id: UUID())   // unused — won't be matched
                   : RecordingDragPayload(id: recording.id, ids: multi.dragIDs(for: recording.id)))
        .recordingContextMenu(recording: recording, selection: $selection)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isChecked ? .isSelected : [])
        .accessibilityIdentifier("history.row.\(recording.title)")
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
        multi.clear()
        selection = .recording(recording.id)
    }

    private var preview: String {
        let t = recording.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count <= 140 { return t }
        let end = t.index(t.startIndex, offsetBy: 140)
        return String(t[..<end]) + "…"
    }
}

/// Bulk "Empty Trash" action shared by the "Recently Deleted" list header
/// and the window toolbar (both placements so the affordance is easy to
/// find). Gated behind a confirmation dialog — like the per-row "Delete
/// Permanently", there's no undo. Disabled while the trash is empty.
struct EmptyTrashButton: View {
    @EnvironmentObject private var store: RecordingStore
    @State private var confirming = false

    var body: some View {
        let count = store.recordings(in: .recentlyDeleted).count
        Button(role: .destructive) {
            confirming = true
        } label: {
            Label("Empty Trash", systemImage: "trash.slash")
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

struct RenameSheet: View {
    let initialTitle: String
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    @State private var draft: String

    init(initialTitle: String,
         onConfirm: @escaping (String) -> Void,
         onCancel: @escaping () -> Void) {
        self.initialTitle = initialTitle
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        _draft = State(initialValue: initialTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Recording").font(.title3.weight(.semibold))
            TextField("Title", text: $draft)
                .textFieldStyle(.roundedBorder)
                // Return must behave like the Save button below — without
                // the guard it committed a blank title the disabled button
                // was there to prevent.
                .onSubmit {
                    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    onConfirm(draft)
                }
                .accessibilityIdentifier("rename.title.field")
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { onConfirm(draft) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("rename.title.save")
            }
        }
        .padding(20)
        .frame(width: 400)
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
        r.title.range(of: q, options: options, locale: searchLocale) != nil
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
