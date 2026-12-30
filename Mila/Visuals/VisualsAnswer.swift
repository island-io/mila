import Foundation

/// What the AI sent back, checked. Nothing here trusts the answer: unknown
/// kinds are dropped, texts and counts are cut to what fits on a slide, and
/// arrows to missing steps go away.
struct VisualsAnswer: Equatable {
    var slides: [Slide] = []
    var removed: [String] = []
    var note = ""
    /// The user only asked to take the last change back.
    var isUndo = false

    enum Limit {
        static let slides = 12
        static let nodes = 12
        static let edges = 24
        static let items = 10
        static let title = 70
        static let node = 60
        static let item = 160
        static let label = 14
        static let when = 24
        static let who = 40
        static let text = 500
        static let note = 80
    }

    enum Problem: Error { case unreadable }

    static func parse(_ raw: String) throws -> VisualsAnswer {
        guard let object = answerObject(in: raw) else { throw Problem.unreadable }
        var answer = VisualsAnswer()
        answer.isUndo = object["undo"] as? Bool ?? false
        answer.note = line(object["note"], Limit.note) ?? ""
        answer.removed = (object["removed"] as? [Any] ?? []).compactMap { line($0, 60) }
        var ids = IDs()
        for case let slide as [String: Any] in object["slides"] as? [Any] ?? [] {
            guard answer.slides.count < Limit.slides else { break }
            guard let slide = self.slide(slide, ids: &ids) else { continue }
            answer.slides.append(slide)
        }
        return answer
    }

    // MARK: One slide

    private static func slide(_ object: [String: Any], ids: inout IDs) -> Slide? {
        guard let kind = (object["kind"] as? String).flatMap({ Slide.Kind(rawValue: $0.lowercased()) }) else { return nil }
        var slide = Slide(id: "", kind: kind, title: line(object["title"], Limit.title) ?? "")
        switch kind {
        case .flow: readFlow(object, into: &slide)
        case .list, .timeline: readItems(object, into: &slide)
        case .text: slide.text = line(object["text"], Limit.text) ?? ""
        }
        guard !slide.nodes.isEmpty || !slide.items.isEmpty || !slide.text.isEmpty else { return nil }
        slide.id = ids.take(line(object["id"], 60), else: "s")
        return slide
    }

    private static func readFlow(_ object: [String: Any], into slide: inout Slide) {
        var ids = IDs()
        for case let node as [String: Any] in object["nodes"] as? [Any] ?? [] {
            guard slide.nodes.count < Limit.nodes else { break }
            guard let text = line(node["text"], Limit.node) else { continue }
            slide.nodes.append(.init(id: ids.take(line(node["id"], 60), else: "n"), text: text,
                                     isQuestion: node["question"] as? Bool ?? false))
        }
        let known = Set(slide.nodes.map(\.id))
        var seen = Set<[String]>()
        for case let edge as [String: Any] in object["edges"] as? [Any] ?? [] {
            guard slide.edges.count < Limit.edges else { break }
            guard let from = line(edge["from"], 60), let to = line(edge["to"], 60), from != to,
                  known.contains(from), known.contains(to), seen.insert([from, to]).inserted else { continue }
            slide.edges.append(.init(from: from, to: to, label: line(edge["label"], Limit.label)))
        }
    }

    private static func readItems(_ object: [String: Any], into slide: inout Slide) {
        var ids = IDs()
        for item in object["items"] as? [Any] ?? [] {
            guard slide.items.count < Limit.items else { break }
            // Some models send a plain list of strings.
            let fields = item as? [String: Any] ?? ["text": item]
            guard let text = line(fields["text"], Limit.item) else { continue }
            slide.items.append(.init(id: ids.take(line(fields["id"], 60), else: "i"), text: text,
                                     when: line(fields["when"], Limit.when), who: line(fields["who"], Limit.who)))
        }
    }

    // MARK: Small parts

    /// Hands out each id once.
    private struct IDs {
        private var used = Set<String>()

        mutating func take(_ wanted: String?, else prefix: String) -> String {
            if let wanted, used.insert(wanted).inserted { return wanted }
            let stem = wanted.map { $0 + "-" } ?? prefix
            var n = wanted == nil ? 1 : 2
            while !used.insert(stem + String(n)).inserted { n += 1 }
            return stem + String(n)
        }
    }

    /// One clean line of text, cut at a word when it is too long.
    static func line(_ value: Any?, _ limit: Int) -> String? {
        let text: String
        switch value {
        case let string as String: text = string
        case let number as NSNumber: text = number.stringValue
        default: return nil
        }
        let clean = text
            .components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty else { return nil }
        guard clean.count > limit else { return clean }
        let cut = clean.prefix(limit - 1)
        let whole = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return (whole.count > limit / 2 ? whole : cut).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The first object with an answer in it. Models wrap it in code fences or
    /// a sentence.
    private static func answerObject(in raw: String) -> [String: Any]? {
        let raw = String(raw.prefix(200_000))
        var from = raw.startIndex
        for _ in 0..<50 {
            guard let open = raw[from...].firstIndex(of: "{") else { return nil }
            if let close = end(of: open, in: raw),
               let object = try? JSONSerialization.jsonObject(with: Data(raw[open...close].utf8)) as? [String: Any],
               object["slides"] is [Any] || object["undo"] is Bool || object["removed"] is [Any] {
                return object
            }
            from = raw.index(after: open)
        }
        return nil
    }

    /// The brace that closes the one at `open`, skipping braces inside texts.
    private static func end(of open: String.Index, in raw: String) -> String.Index? {
        var depth = 0, inText = false, escaped = false
        for index in raw[open...].indices {
            let character = raw[index]
            if inText {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inText = false }
            } else if character == "\"" {
                inText = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }
}
