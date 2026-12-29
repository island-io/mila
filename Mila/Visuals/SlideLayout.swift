import AppKit

/// How a slide is drawn in the space there is. Positions are in the slide's
/// own space, which `scale` turns into points, and that space has the shape of
/// the real one, so nothing is left empty beside or below the drawing.
///
/// Everything gets smaller until it fits, but text never under `smallestText`:
/// from there on the slide is higher than its space and scrolls.
struct SlideLayout {
    static let smallestText: CGFloat = 12

    let slide: Slide
    let isRTL: Bool
    private(set) var scale: CGFloat
    private(set) var size: CGSize
    /// The size of the smallest text, in the slide's space.
    private(set) var smallestFont: CGFloat = 0
    private(set) var flow: FlowLayout?
    private(set) var rows: SlideMetrics.Rows?
    private(set) var timeline: Timeline?
    private(set) var textFont: CGFloat = 0
    /// The width of the dates of a tall timeline.
    private(set) var dateWidth: CGFloat = 0

    /// Up to five events side by side, all in the same two sizes.
    struct Timeline: Equatable {
        var line: CGFloat
        var dateFont: CGFloat
        var font: CGFloat
        var dateHeights: [CGFloat]
        var heights: [CGFloat]
    }

    init(_ slide: Slide, in space: CGSize) {
        let isRTL = slide.isRightToLeft
        let space = CGSize(width: max(1, space.width), height: max(1, space.height))
        if slide.kind == .flow, !slide.nodes.isEmpty {
            self.init(flow: slide, isRTL: isRTL, in: space)
            return
        }
        let smallest: CGFloat = slide.kind == .list ? 25 : 22
        let floor = Self.smallestText / smallest
        var scale = max(floor, space.width / SlideMetrics.size.width)
        var layout = SlideLayout(slide, isRTL: isRTL, scale: scale, space: space)
        while layout.scrolls(in: space), scale > floor {
            scale = max(floor, scale * 0.95)
            layout = SlideLayout(slide, isRTL: isRTL, scale: scale, space: space)
        }
        self = layout
    }

    func scrolls(in space: CGSize) -> Bool { size.height * scale > space.height + 0.5 }

    // MARK: Flow

    private init(flow slide: Slide, isRTL: Bool, in space: CGSize) {
        let floor = Self.smallestText / FlowLayout.font, largest = space.width / 1100
        // The usual shape while its text is large enough, or a step added at
        // the end moves all others.
        let folds = [nil] + (2...6).reversed().map(Optional.some)
        let shapes = folds.map { (fold: $0, needed: FlowLayout(slide, perBand: $0).needed) }
        func scale(_ needed: CGSize) -> CGFloat {
            min(largest, space.width / needed.width, space.height / needed.height)
        }
        var best = shapes[0], bestScale = scale(best.needed)
        if bestScale < floor {
            for shape in shapes where scale(shape.needed) > bestScale { (best, bestScale) = (shape, scale(shape.needed)) }
        }
        if bestScale < floor {
            // Scrolls. The lowest one that is no wider than the space, or the
            // narrowest.
            let narrow = shapes.filter { space.width / $0.needed.width >= floor }
            best = narrow.min { $0.needed.height < $1.needed.height } ?? shapes.min { $0.needed.width < $1.needed.width }!
            bestScale = min(floor, space.width / best.needed.width)
        }
        let page = CGSize(width: space.width / bestScale, height: max(space.height / bestScale, best.needed.height))
        let layout = FlowLayout(slide, isRightToLeft: isRTL, perBand: best.fold, page: page)
        (self.slide, self.isRTL, self.scale) = (slide, isRTL, bestScale)
        (flow, size, smallestFont) = (layout, layout.size, FlowLayout.font)
    }

    // MARK: The others

    private init(_ slide: Slide, isRTL: Bool, scale: CGFloat, space: CGSize) {
        let page = CGSize(width: space.width / scale, height: space.height / scale)
        (self.slide, self.isRTL, self.scale, size) = (slide, isRTL, scale, page)
        var height = page.height
        switch slide.kind {
        case .list:
            let rows = SlideMetrics.rows(slide.items.map(\.text), width: page.width - 164, page: page, sizes: [33, 28, 25])
            (self.rows, smallestFont, height) = (rows, rows.font, rows.height)
        case .timeline:
            if let timeline = Self.timeline(slide.items, page: page) {
                (self.timeline, smallestFont) = (timeline, min(timeline.font, timeline.dateFont))
            } else {
                // Wide enough for "Wednesday" in one piece.
                let word = slide.items.map { SlideMetrics.widestWord($0.when ?? "", font: 28, weight: .bold) }.max() ?? 0
                dateWidth = max(min(206, page.width * 0.2), min(page.width * 0.35, word / SlideMetrics.spare + 1))
                let rows = SlideMetrics.rows(slide.items.map(Self.oneLine), width: page.width - dateWidth - 184,
                                             dates: slide.items.map { $0.when ?? "" }, dateWidth: dateWidth,
                                             page: page, sizes: [28, 25, 22])
                (self.rows, smallestFont, height) = (rows, rows.font, rows.height)
            }
        case .text, .flow:
            let box = CGSize(width: page.width - 116, height: page.height - SlideMetrics.firstRow(page) - 24)
            textFont = SlideMetrics.fitting(slide.text, in: box, from: 40, to: 22, weight: .regular, leading: 1.4)
            smallestFont = textFont
            height = page.height - box.height
                + SlideMetrics.height(slide.text, font: textFont, lineHeight: textFont * 1.4, width: box.width)
        }
        size.height = max(page.height, height)
    }

    private static func oneLine(_ item: Slide.Item) -> String {
        [item.text, item.who].compactMap { $0 }.joined(separator: "  ")
    }

    static func timelineColumn(_ page: CGSize, count: Int) -> CGFloat { (page.width - 100) / CGFloat(max(1, count)) }

    /// Nil when the events don't fit side by side. Then they go below each other.
    private static func timeline(_ items: [Slide.Item], page: CGSize) -> Timeline? {
        guard items.count <= 5 else { return nil }
        let width = timelineColumn(page, count: items.count) - 22
        let title = SlideMetrics.titleTop(page.height) + 64
        for (dateFont, font) in [(31, 26), (28, 24), (25, 22), (22, 22)] as [(CGFloat, CGFloat)] {
            let words = items.map { SlideMetrics.widestWord($0.when ?? "", font: dateFont, weight: .bold) }
                + items.map { SlideMetrics.widestWord($0.text, font: font, weight: .medium) }
            guard (words.max() ?? 0) <= width * SlideMetrics.spare else { continue }
            let dates = items.map {
                SlideMetrics.height($0.when ?? "", font: dateFont, weight: .bold, lineHeight: dateFont * 1.2, width: width)
            }
            let heights = items.map {
                SlideMetrics.height($0.text, font: font, weight: .medium, lineHeight: font * 1.27, width: width)
            }
            let below = zip(items, heights).map { $1 + ($0.who == nil ? 0 : 40) }.max() ?? 0
            let highest = title + (dates.max() ?? 0) + 34, lowest = page.height - below - 36 - 20
            guard highest <= lowest else { continue }
            return Timeline(line: max(highest, min(SlideMetrics.size.height / 2, lowest)),
                            dateFont: dateFont, font: font, dateHeights: dates, heights: heights)
        }
        return nil
    }
}
