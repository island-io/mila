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

    /// The size of the words in boxes and on arrows.
    static let font: CGFloat = 21
    static let lineHeight = font * 1.193
    /// Half sizes. A box grows with its words.
    static let box = CGSize(width: 84, height: 48)
    static let diamond = CGSize(width: 86, height: 74)
    /// The space between two rows of boxes, on a slide with room for it and
    /// on one without.
    static let rowGap: CGFloat = 62, tightRowGap: CGFloat = 26
    /// A longer flow continues on the next band, or the text gets too small.
    static let longestBand = 6, foldedBand = 4

    private(set) var size = CGSize.zero
    /// The smallest slide that holds this flow.
    private(set) var needed = CGSize.zero
    private(set) var boxes: [Box] = []
    private(set) var arrows: [Arrow] = []

    /// `perBand` folds the flow after that many columns, and `page` is the
    /// space to fill. Without them the flow decides both.
    init(_ slide: Slide, isRightToLeft: Bool = false, perBand folded: Int? = nil, page: CGSize? = nil) {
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
        let foldedBand = folded ?? Self.foldedBand
        let bands = levelCount <= folded ?? Self.longestBand ? 1 : (levelCount + foldedBand - 1) / foldedBand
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
        var lanes: [Int: Int] = [:], labeled = Set<Int>()
        for walk in walks {
            let gap = Self.gap(walk, columns: columns, rows: rows)
            lanes[gap, default: 0] += 1
            if walk.edge.label != nil { labeled.insert(gap) }
        }
        let halves = nodes.map(Self.half)

        // Each column is as wide as its widest box. What the page has on top
        // of that goes to the spaces between them.
        let columnCount = folded == nil ? max(4, perBand) : perBand
        let columnHalves = (0..<columnCount).map { column in
            nodes.indices.filter { columns[$0] == column }.map { halves[$0].width }.max() ?? Self.box.width
        }
        let columnGaps = (0..<columnCount - 1).map { column -> CGFloat in
            let label = edges.filter { columns[$0.from] == column && columns[$0.to] == column + 1 }.compactMap { $0.edge.label?.count }.max()
            let turns = walks.contains { columns[$0.from] == column || columns[$0.to] == column + 1 }
            return max(walks.isEmpty ? 42 : 48, label.map { CGFloat($0) * 11 + 26 + (turns ? 20 : 0) } ?? 0)
        }
        let side: CGFloat = walks.isEmpty ? 24 : 46
        let neededWidth = columnHalves.reduce(0) { $0 + $1 * 2 } + columnGaps.reduce(0, +) + side * 2
        let width = page.map { max($0.width, neededWidth) } ?? max(1100, neededWidth)
        // The outer spaces get half of what each one inside gets.
        let spread = (width - neededWidth) / CGFloat(columnCount)
        var columnCenters = [side + spread / 2 + columnHalves[0]]
        for column in 1..<max(1, columnCount) {
            columnCenters.append(columnCenters[column - 1] + columnHalves[column - 1] + columnGaps[column - 1] + spread + columnHalves[column])
        }

        // Each row is as high as its highest box, and the space between them
        // shrinks before the slide has to get higher.
        let rowNumbers = rows.min()!...rows.max()!
        let rowHalves = Dictionary(uniqueKeysWithValues: rowNumbers.map { row in
            (row, nodes.indices.filter { rows[$0] == row }.map { halves[$0].height }.max() ?? Self.box.height)
        })
        func lanesHeight(_ gap: Int) -> CGFloat {
            CGFloat(max(0, lanes[gap, default: 0] - 1)) * 22 + (labeled.contains(gap) ? 20 : 0)
        }
        let innerGaps = rowNumbers.dropLast().map { $0 * 2 + 1 }
        let outerHeight = [rowNumbers.lowerBound * 2 - 1, rowNumbers.upperBound * 2 + 1]
            .filter { lanes[$0] != nil }.reduce(0) { $0 + lanesHeight($1) + 20 }
        let titleSpace = SlideMetrics.titleTop(page?.height) + 64
        let fixed = titleSpace + rowHalves.values.reduce(0) { $0 + $1 * 2 } + innerGaps.reduce(0) { $0 + lanesHeight($1) } + outerHeight + 20
        needed = CGSize(width: neededWidth, height: fixed + CGFloat(innerGaps.count) * Self.tightRowGap)
        let rowGap = page.map { page in
            min(Self.rowGap, max(Self.tightRowGap, (page.height - fixed) / CGFloat(max(1, innerGaps.count))))
        } ?? Self.rowGap

        var rowCenters = [rowNumbers.lowerBound: CGFloat(0)]
        for row in rowNumbers.dropFirst() {
            rowCenters[row] = rowCenters[row - 1]! + rowHalves[row - 1]! + rowGap + lanesHeight(row * 2 - 1) + rowHalves[row]!
        }
        /// The middle of the space a walk runs through (`gap`).
        func middle(ofGap gap: Int) -> CGFloat {
            let above = Int((Double(gap) / 2).rounded(.down)), space = lanesHeight(gap)
            if above < rowNumbers.lowerBound {
                return rowCenters[above + 1]! - rowHalves[above + 1]! - 20 - space / 2
            }
            let isLast = above == rowNumbers.upperBound
            return rowCenters[above]! + rowHalves[above]! + (isLast ? 20 : rowGap / 2) + space / 2
        }

        boxes = nodes.indices.map { i in
            Box(id: nodes[i].id,
                center: CGPoint(x: columnCenters[columns[i]], y: rowCenters[rows[i]]!),
                half: halves[i])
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
            let y = middle(ofGap: gap) + (next("gap\(gap)") - CGFloat(lanes[gap]! - 1) / 2) * 22
            return walk(link, y: y, out: next("out\(columns[link.from])"), into: next("in\(columns[link.to])"))
        }

        place(width: width, height: page?.height, titleSpace: titleSpace)
        if isRightToLeft { mirror() }
    }

    // MARK: Words

    /// How large a box has to be for its words.
    private static func half(_ node: Slide.Node) -> CGSize {
        func words(_ width: CGFloat) -> CGSize {
            let height = SlideMetrics.height(node.text, font: font, weight: .medium, lineHeight: lineHeight, width: width)
            return CGSize(width: width, height: height)
        }
        let word = widestWord(node)
        guard node.isQuestion else {
            let text = words(max(150, word))
            return CGSize(width: text.width / 2 + 9, height: max(box.height, text.height / 2 + 9))
        }
        // In a diamond, text is as wide and high as its corners allow. The
        // best number of lines is the one with the smallest diamond.
        let sizes = questionWidths(node).map { width -> CGSize in
            let text = words(width)
            let half = max(diamond.width, text.width / 2 + (text.height + 10) / 2 / diamondShape + 4)
            return CGSize(width: half, height: max(diamond.height, half * diamondShape))
        }
        return sizes.min { $0.width < $1.width } ?? diamond
    }

    /// Up to the longest word, so that none is broken.
    private static func widestWord(_ node: Slide.Node) -> CGFloat {
        min(230, SlideMetrics.widestWord(node.text, font: font, weight: .medium) / SlideMetrics.spare + 1)
    }

    /// The widths tried for the words of a question. The diamond is made for
    /// one of them, so one of them always fits.
    private static func questionWidths(_ node: Slide.Node) -> [CGFloat] {
        Array(stride(from: max(80, widestWord(node)), through: 240, by: 10))
    }

    /// A diamond's height for its width.
    private static let diamondShape: CGFloat = 0.68

    /// Where a box's words go: all of a box, and the widest part of a diamond
    /// that is high enough for them.
    static func words(_ node: Slide.Node, in box: Box) -> CGSize {
        guard node.isQuestion else { return CGSize(width: box.half.width * 2 - 18, height: box.half.height * 2 - 6) }
        let widths = questionWidths(node)
        let fits = widths.last { width in
            let height = SlideMetrics.height(node.text, font: font, weight: .medium, lineHeight: lineHeight, width: width)
            return width / 2 / box.half.width + (height + 10) / 2 / box.half.height <= 1
        } ?? widths[0]
        return CGSize(width: fits, height: 2 * box.half.height * (1 - fits / 2 / box.half.width))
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
    private mutating func place(width: CGFloat, height page: CGFloat?, titleSpace: CGFloat) {
        let ys = boxes.flatMap { [$0.frame.minY, $0.frame.maxY] } + arrows.flatMap { $0.points.map(\.y) }
        let top = ys.min()!, bottom = ys.max()!
        var height = page ?? width * 0.532
        var shift = height * 0.56
        shift = max(shift, titleSpace - top)
        if bottom + shift > height - 20 {
            shift = max(titleSpace - top, height - 20 - bottom)
            height = max(height, bottom + shift + 20)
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
