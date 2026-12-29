import CoreGraphics

/// Where a flow's boxes and arrows go. The same slide always gives the same
/// picture, and it depends only on the order of steps and arrows: a step added
/// at the end leaves the others in their columns and rows, a little closer.
///
/// Columns follow the arrows (a step stands after everything that leads to
/// it), rows separate the branches. Arrows between neighbouring columns are
/// curves; any other arrow walks between the boxes, above or below them.
struct FlowLayout: Equatable {
    struct Box: Equatable {
        var id: String
        var center: CGPoint
        var half: CGSize
        var frame: CGRect {
            CGRect(x: center.x - half.width, y: center.y - half.height, width: half.width * 2, height: half.height * 2)
        }
    }

    struct Arrow: Equatable {
        var edge: Slide.Edge
        /// A curve between the two ends, or the corners of a walk.
        var points: [CGPoint]
        var isCurve: Bool
        /// Middle of the label: above a straight arrow, on any other.
        var label: CGPoint
    }

    static let box = CGSize(width: 84, height: 48)
    static let diamond = CGSize(width: 86, height: 74)
    static let margin: CGFloat = 30
    static let titleSpace: CGFloat = 104
    /// A longer flow continues on the next band, or the text gets too small.
    static let longestBand = 6, foldedBand = 4

    private(set) var size = CGSize.zero
    private(set) var boxes: [Box] = []
    private(set) var arrows: [Arrow] = []

    init(_ slide: Slide, isRightToLeft: Bool = false) {
        let nodes = slide.nodes
        guard !nodes.isEmpty else { return }
        let index = Dictionary(nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let edges = slide.edges.compactMap { edge -> Link? in
            guard let from = index[edge.from], let to = index[edge.to], from != to else { return nil }
            return Link(edge: edge, from: from, to: to)
        }
        let forward = Self.withoutLoops(edges, count: nodes.count)
        let levels = Self.levels(forward, count: nodes.count)
        var rows = Self.rows(forward, levels: levels)

        // Bands: a long flow is folded, each part below the one before it.
        let levelCount = levels.max()! + 1
        let bands = levelCount <= Self.longestBand ? 1 : (levelCount + Self.foldedBand - 1) / Self.foldedBand
        let perBand = bands == 1 ? levelCount : (levelCount + bands - 1) / bands
        var firstRow = 0
        for band in 0..<bands {
            let members = nodes.indices.filter { levels[$0] / perBand == band }
            let top = members.map { rows[$0] }.min() ?? 0, bottom = members.map { rows[$0] }.max() ?? 0
            guard band > 0 else { firstRow = bottom + 1; continue }
            members.forEach { rows[$0] += firstRow - top }
            firstRow += bottom - top + 1
        }
        let columns = levels.map { $0 % perBand }

        // Walks need room: between the rows they run through, and in the gaps
        // between columns where they turn.
        let walks = edges.filter { !Self.isDirect($0, columns: columns, rows: rows) }
        var lanes: [Int: Int] = [:]
        for walk in walks { lanes[Self.gap(walk, columns: columns, rows: rows), default: 0] += 1 }
        let isWalkLabeled = walks.contains { $0.edge.label != nil }
        let rowHeight = 158 + CGFloat(max(0, (lanes.values.max() ?? 0) - 1)) * 22 + (isWalkLabeled ? 20 : 0)

        let longest = edges.filter { columns[$0.to] == columns[$0.from] + 1 }.compactMap { $0.edge.label?.count }.max() ?? 0
        let columnWidth = max(222, Self.box.width * 2 + CGFloat(longest) * 11 + 26 + (walks.isEmpty ? 0 : 30))
        let columnCount = max(4, perBand)
        let width = max(1100, CGFloat(columnCount) * columnWidth + Self.margin * 2)
        let pitch = (width - Self.margin * 2) / CGFloat(columnCount)

        boxes = nodes.indices.map { i in
            Box(id: nodes[i].id,
                center: CGPoint(x: Self.margin + pitch * (CGFloat(columns[i]) + 0.5), y: CGFloat(rows[i]) * rowHeight),
                half: nodes[i].isQuestion ? Self.diamond : Self.box)
        }
        var used: [String: Int] = [:]
        arrows = edges.map { link in
            guard !Self.isDirect(link, columns: columns, rows: rows) else {
                return direct(link, isLevel: rows[link.from] == rows[link.to],
                              besideWalk: walks.contains { columns[$0.from] == columns[link.from] })
            }
            let gap = Self.gap(link, columns: columns, rows: rows)
            func next(_ name: String) -> CGFloat {
                used[name, default: 0] += 1
                return CGFloat(used[name]! - 1)
            }
            // Several walks share the space evenly.
            let y = CGFloat(gap) * rowHeight / 2 + (next("gap\(gap)") - CGFloat(lanes[gap]! - 1) / 2) * 22
            return walk(link, y: y, out: next("out\(columns[link.from])"), into: next("in\(columns[link.to])"))
        }

        place(width: width)
        if isRightToLeft { mirror() }
    }

    // MARK: Order

    private struct Link { var edge: Slide.Edge; var from: Int; var to: Int }

    /// Leaves out the arrows that go back to an earlier step.
    private static func withoutLoops(_ links: [Link], count: Int) -> [Link] {
        var state = Array(repeating: 0, count: count)   // 1: on the way here, 2: done
        var kept = Set<Int>()
        func visit(_ node: Int) {
            state[node] = 1
            for (i, link) in links.enumerated() where link.from == node && state[link.to] != 1 {
                kept.insert(i)
                if state[link.to] == 0 { visit(link.to) }
            }
            state[node] = 2
        }
        let targets = Set(links.map(\.to))
        for node in 0..<count where !targets.contains(node) && state[node] == 0 { visit(node) }
        for node in 0..<count where state[node] == 0 { visit(node) }
        return links.indices.filter(kept.contains).map { links[$0] }
    }

    private static func levels(_ links: [Link], count: Int) -> [Int] {
        var levels = Array(repeating: 0, count: count)
        for _ in 0..<count {
            for link in links { levels[link.to] = max(levels[link.to], levels[link.from] + 1) }
        }
        return levels
    }

    /// The first branch goes straight on, the second below it, the third above.
    private static func rows(_ links: [Link], levels: [Int]) -> [Int] {
        var rows = Array(repeating: 0, count: levels.count)
        var used = Set<[Int]>()
        for level in 0...levels.max()! {
            for node in levels.indices where levels[node] == level {
                let parent = links.first { $0.to == node && levels[$0.from] == level - 1 } ?? links.first { $0.to == node }
                let start = parent.map { rows[$0.from] } ?? 0
                let row = (0...levels.count).lazy.flatMap { [start + $0, start - $0] }
                    .first { !used.contains([level, $0]) } ?? start
                used.insert([level, row])
                rows[node] = row
            }
        }
        return rows
    }

    // MARK: Arrows

    /// To the next column, or along its own row with nothing in the way.
    private static func isDirect(_ link: Link, columns: [Int], rows: [Int]) -> Bool {
        let a = columns[link.from], b = columns[link.to]
        if b == a + 1 { return true }
        return b > a && rows[link.from] == rows[link.to]
            && !columns.indices.contains { columns[$0] > a && columns[$0] < b && rows[$0] == rows[link.from] }
    }

    /// The space between two rows a walk runs through, in half rows: next to
    /// the target, on the side it comes from.
    private static func gap(_ link: Link, columns: [Int], rows: [Int]) -> Int {
        let from = rows[link.from], to = rows[link.to]
        let isAbove = from == to ? columns[link.to] > columns[link.from] : from < to
        return 2 * to + (isAbove ? -1 : 1)
    }

    private func ends(_ link: Link) -> (start: CGPoint, end: CGPoint) {
        let from = boxes[link.from], to = boxes[link.to]
        return (CGPoint(x: from.frame.maxX, y: from.center.y), CGPoint(x: to.frame.minX - 3, y: to.center.y))
    }

    private func direct(_ link: Link, isLevel: Bool, besideWalk: Bool) -> Arrow {
        let (start, end) = ends(link), middle = (start.x + end.x) / 2
        let half = CGFloat(link.edge.label?.count ?? 0) * 5.5
        // On a branch the label sits near its own box, away from the others.
        let label = isLevel ? CGPoint(x: min(middle, start.x + (besideWalk ? 26 : 12) + half), y: start.y - 17)
            : CGPoint(x: middle, y: start.y + (end.y - start.y) * 0.8)
        return Arrow(edge: link.edge, points: [start, end], isCurve: true, label: label)
    }

    /// Out to the gap after this column, along the free space between two
    /// rows, in through the gap before the other column.
    private func walk(_ link: Link, y: CGFloat, out: CGFloat, into: CGFloat) -> Arrow {
        let (start, end) = ends(link)
        let out = start.x + 15 + out * 7, into = end.x - 24 - into * 7
        let points = [start, CGPoint(x: out, y: start.y), CGPoint(x: out, y: y),
                      CGPoint(x: into, y: y), CGPoint(x: into, y: end.y), end]
        return Arrow(edge: link.edge, points: points, isCurve: false, label: CGPoint(x: (out + into) / 2, y: y))
    }

    // MARK: On the page

    /// The straight-on row keeps one height for as long as everything fits.
    private mutating func place(width: CGFloat) {
        let ys = boxes.flatMap { [$0.frame.minY, $0.frame.maxY] } + arrows.flatMap { $0.points.map(\.y) }
        let top = ys.min()!, bottom = ys.max()!
        var height = width * 0.532
        var shift = height * 0.56
        shift = max(shift, Self.titleSpace - top)
        if bottom + shift > height - 24 {
            shift = max(Self.titleSpace - top, height - 24 - bottom)
            height = max(height, bottom + shift + 24)
        }
        move { CGPoint(x: $0.x, y: $0.y + shift) }
        size = CGSize(width: width, height: height)
    }

    private mutating func mirror() {
        let width = size.width
        move { CGPoint(x: width - $0.x, y: $0.y) }
    }

    private mutating func move(_ to: (CGPoint) -> CGPoint) {
        for i in boxes.indices { boxes[i].center = to(boxes[i].center) }
        for i in arrows.indices {
            arrows[i].points = arrows[i].points.map(to)
            arrows[i].label = to(arrows[i].label)
        }
    }
}
