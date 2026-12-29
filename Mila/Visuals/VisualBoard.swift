import Foundation

/// One drawing of a part of the conversation. The AI fills it in; Mila draws
/// it (`SlideView`).
struct Slide: Codable, Hashable, Identifiable {
    enum Kind: String, Codable, CaseIterable { case flow, list, timeline, text }

    /// A step of a flow.
    struct Node: Codable, Hashable, Identifiable {
        var id: String
        var text: String
        /// Drawn as a diamond.
        var isQuestion = false
    }

    struct Edge: Codable, Hashable {
        var from: String
        var to: String
        var label: String?
    }

    /// A line of a list, or an event on a timeline.
    struct Item: Codable, Hashable, Identifiable {
        var id: String
        var text: String
        var when: String?
        var who: String?
    }

    var id: String
    var kind: Kind
    var title: String
    var nodes: [Node] = []
    var edges: [Edge] = []
    var items: [Item] = []
    var text = ""

    /// Everything written on the slide.
    var words: String {
        ([title, text] + nodes.map(\.text) + items.map(\.text)).joined(separator: " ")
    }

    var isRightToLeft: Bool { words.isPredominantlyHebrew }
}

/// A stretch of the recording, in seconds, that was said to Mila and not to
/// the meeting.
struct TalkRange: Codable, Hashable {
    var start: Double
    var end: Double

    var isValid: Bool { start.isFinite && end.isFinite && start >= 0 && end > start }
}

/// The drawings of one conversation, oldest version first. Saved with the
/// recording.
struct VisualBoard: Codable, Hashable {
    struct Version: Codable, Hashable, Identifiable {
        var id = UUID()
        var slides: [Slide]
        /// One line: what is different from the version before.
        var note: String
        /// Start of the last transcript line this drawing covers, in seconds.
        var coveredUntil: Double?
        /// Start of the last line the AI saw for a spoken change, which can be
        /// newer than what is drawn. Not saved: deleting a line of a saved
        /// recording drops every drawing.
        var heardUntil: Double?
        /// Every spoken change that is part of this drawing, oldest first.
        /// The next drawing is told about all of them.
        var changes: [String] = []
    }

    static let maxVersions = 20

    private(set) var versions: [Version] = []
    var talks: [TalkRange] = []

    var latest: Version? { versions.last }
    var isEmpty: Bool { versions.isEmpty }
    /// Nothing drawn and nothing to keep out of the transcript.
    var hasNothingToSave: Bool { versions.isEmpty && talks.isEmpty }

    init(versions: [Version] = [], talks: [TalkRange] = []) {
        self.versions = Array(versions.suffix(Self.maxVersions))
        self.talks = talks
    }

    /// Adds a version made from `base`. When that isn't the latest one, a copy
    /// of it goes in first, so one step back shows what the change started from.
    mutating func add(_ version: Version, from base: Int?) {
        if let base, versions.indices.contains(base), base != versions.count - 1 {
            var copy = versions[base]
            copy.id = UUID()
            versions.append(copy)
        }
        versions.append(version)
        versions = Array(versions.suffix(Self.maxVersions))
    }

    /// For an answer that changed nothing: the drawing stays as it is.
    mutating func markCovered(until: Double?, note: String) {
        guard !versions.isEmpty else { return }
        versions[versions.count - 1].coveredUntil = until
        versions[versions.count - 1].note = note
    }

    /// Drops every drawing that covers the line starting at `start`, so what
    /// the user deleted doesn't stay on a slide. nil drops all of them.
    mutating func forgetDrawings(covering start: Double?) {
        versions.removeAll { version in
            guard let start, let covered = version.coveredUntil else { return true }
            return max(covered, version.heardUntil ?? covered) >= start
        }
    }

    /// What was said to Mila from `start` on, without the drawings: those
    /// describe the whole conversation.
    func talksOnly(from start: Double) -> VisualBoard? {
        let moved = talks.filter { $0.end > start }
            .map { TalkRange(start: max(0, $0.start - start), end: $0.end - start) }
        return moved.isEmpty ? nil : VisualBoard(talks: moved)
    }
}

// MARK: - Reading saved boards

/// Lenient: a field or a kind of slide this build doesn't know costs that
/// slide, never the board.
extension VisualBoard {
    private enum CodingKeys: String, CodingKey { case versions, talks }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let versions = (try? c.decode([Lossy<Version>].self, forKey: .versions)) ?? []
        let talks = (try? c.decode([Lossy<TalkRange>].self, forKey: .talks)) ?? []
        self.init(versions: versions.compactMap(\.value).filter { !$0.slides.isEmpty },
                  talks: talks.compactMap(\.value).filter(\.isValid))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(versions, forKey: .versions)
        if !talks.isEmpty { try c.encode(talks, forKey: .talks) }
    }
}

extension VisualBoard.Version {
    private enum CodingKeys: String, CodingKey { case id, slides, note, coveredUntil, changes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        slides = try c.decode([Lossy<Slide>].self, forKey: .slides).compactMap(\.value)
        note = (try? c.decode(String.self, forKey: .note)) ?? ""
        coveredUntil = try? c.decodeIfPresent(Double.self, forKey: .coveredUntil)
        changes = (try? c.decode([String].self, forKey: .changes)) ?? []
    }
}

extension Slide {
    private enum CodingKeys: String, CodingKey { case id, kind, title, nodes, edges, items, text }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        nodes = ((try? c.decode([Lossy<Node>].self, forKey: .nodes)) ?? []).compactMap(\.value)
        edges = ((try? c.decode([Lossy<Edge>].self, forKey: .edges)) ?? []).compactMap(\.value)
        items = ((try? c.decode([Lossy<Item>].self, forKey: .items)) ?? []).compactMap(\.value)
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        if !nodes.isEmpty { try c.encode(nodes, forKey: .nodes) }
        if !edges.isEmpty { try c.encode(edges, forKey: .edges) }
        if !items.isEmpty { try c.encode(items, forKey: .items) }
        if !text.isEmpty { try c.encode(text, forKey: .text) }
    }
}

private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}
