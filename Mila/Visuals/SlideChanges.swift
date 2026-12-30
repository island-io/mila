import Foundation

/// What is new or different in a drawing compared with the one before it.
struct SlideChanges: Equatable {
    static let titleKey = "\u{0}title", textKey = "\u{0}text"

    /// Per slide id: the ids of its new or changed parts.
    private(set) var parts: [String: Set<String>] = [:]
    private(set) var addedSlides: [Slide] = []
    /// Slides that were there before and look different now.
    private(set) var changedSlides: [Slide] = []
    /// Steps or lines that weren't there before, on slides that were.
    private(set) var addedParts = 0
    private(set) var isSame = true

    init() {}

    init(from old: [Slide], to new: [Slide]) {
        isSame = old == new
        for slide in new {
            guard let before = old.first(where: { $0.id == slide.id }) else {
                addedSlides.append(slide)
                continue
            }
            guard before != slide else { continue }
            changedSlides.append(slide)
            var hot = Set<String>()
            if before.title != slide.title { hot.insert(Self.titleKey) }
            if before.text != slide.text { hot.insert(Self.textKey) }
            hot.formUnion(slide.nodes.filter { !before.nodes.contains($0) }.map(\.id))
            hot.formUnion(slide.items.filter { !before.items.contains($0) }.map(\.id))
            hot.formUnion(slide.edges.filter { !before.edges.contains($0) }.map(Self.key))
            parts[slide.id] = hot
            let known = Set(before.nodes.map(\.id) + before.items.map(\.id))
            addedParts += (slide.nodes.map(\.id) + slide.items.map(\.id)).filter { !known.contains($0) }.count
        }
    }

    static func key(_ edge: Slide.Edge) -> String { edge.from + "\u{0}" + edge.to }

    /// The slide to show after this change: where something happened, unless
    /// the one on screen is part of it.
    func slideToShow(current: String?) -> String? {
        if let added = addedSlides.first { return added.id }
        if let current, changedSlides.contains(where: { $0.id == current }) { return current }
        return changedSlides.first?.id ?? current
    }

    /// "Added 2 steps". Used for drawings; a spoken change is described by the AI.
    var note: String {
        if isSame { return "Nothing new to draw" }
        if !addedSlides.isEmpty {
            return "Added " + addedSlides.map { "“\($0.title)”" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        }
        if addedParts > 0 {
            let word = changedSlides.allSatisfy { $0.kind == .flow } ? "step" : "point"
            return "Added \(addedParts) \(word)\(addedParts == 1 ? "" : "s")"
        }
        return "Updated the drawing"
    }
}

/// Puts an answer into the drawing it was asked about.
enum SlideMerge {
    enum Mode {
        /// The answer is the whole drawing.
        case replace
        /// The answer holds new and changed slides. The rest stay, whatever
        /// the AI says about them.
        case update
        /// The same, and the user may have asked to take a slide away.
        case change
    }

    static func merge(_ answer: VisualsAnswer, into current: [Slide], mode: Mode) -> [Slide] {
        var result = mode == .replace ? [] : current
        var known = current
        for slide in answer.slides {
            var slide = slide
            let old = match(slide, in: known, mode: mode)
            if let old {
                slide = keepingIDs(slide, of: old)
                known.removeAll { $0.id == old.id }
            } else {
                slide.id = freeID(slide.id, taken: (current + result).map(\.id))
            }
            if let index = result.firstIndex(where: { $0.id == slide.id }) {
                result[index] = slide
            } else if result.count < VisualsAnswer.Limit.slides {
                result.append(slide)
            }
        }
        if mode == .change {
            let rest = result.filter { !answer.removed.contains($0.id) }
            if !rest.isEmpty { result = rest }
        }
        return result
    }

    /// The slide this one is a new state of. An id alone isn't enough: a model
    /// that starts numbering again would overwrite another topic.
    private static func match(_ slide: Slide, in current: [Slide], mode: Mode) -> Slide? {
        if let same = current.first(where: { $0.id == slide.id }), mode == .change || isSameTopic(slide, same) {
            return same
        }
        return current.first { $0.kind == slide.kind && $0.title.lowercased() == slide.title.lowercased() }
    }

    private static func isSameTopic(_ a: Slide, _ b: Slide) -> Bool {
        func texts(_ slide: Slide) -> Set<String> {
            Set(([slide.title, slide.text] + slide.nodes.map(\.text) + slide.items.map(\.text))
                .filter { !$0.isEmpty }.map { $0.lowercased() })
        }
        return !texts(a).isDisjoint(with: texts(b))
    }

    /// Steps and lines that say the same keep their ids, and steps their
    /// order, so boxes stay where they are.
    private static func keepingIDs(_ slide: Slide, of old: Slide) -> Slide {
        var slide = slide
        slide.id = old.id
        let nodeIDs = renames(slide.nodes.map { ($0.id, $0.text) }, old.nodes.map { ($0.id, $0.text) })
        for i in slide.nodes.indices { slide.nodes[i].id = nodeIDs[slide.nodes[i].id] ?? slide.nodes[i].id }
        for i in slide.edges.indices {
            slide.edges[i].from = nodeIDs[slide.edges[i].from] ?? slide.edges[i].from
            slide.edges[i].to = nodeIDs[slide.edges[i].to] ?? slide.edges[i].to
        }
        let itemIDs = renames(slide.items.map { ($0.id, $0.text) }, old.items.map { ($0.id, $0.text) })
        for i in slide.items.indices { slide.items[i].id = itemIDs[slide.items[i].id] ?? slide.items[i].id }

        let order = Dictionary(old.nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        slide.nodes = slide.nodes.enumerated().sorted {
            (order[$0.element.id] ?? old.nodes.count, $0.offset) < (order[$1.element.id] ?? old.nodes.count, $1.offset)
        }.map(\.element)
        return slide
    }

    private static func renames(_ new: [(id: String, text: String)],
                                _ old: [(id: String, text: String)]) -> [String: String] {
        var taken = Set(new.map(\.id))
        let oldIDs = Set(old.map(\.id))
        var renames: [String: String] = [:]
        for part in new where !oldIDs.contains(part.id) {
            guard let same = old.first(where: { $0.text == part.text && !taken.contains($0.id) }) else { continue }
            renames[part.id] = same.id
            taken.insert(same.id)
        }
        return renames
    }

    private static func freeID(_ wanted: String, taken: [String]) -> String {
        guard taken.contains(wanted) else { return wanted }
        var n = 2
        while taken.contains("\(wanted)-\(n)") { n += 1 }
        return "\(wanted)-\(n)"
    }
}
