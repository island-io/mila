import SwiftUI

/// Draws one slide, as large as its space allows. Everything is laid out in
/// the slide's own 1240-wide space and scaled, so a slide looks the same in the
/// page and in the Present window.
struct SlideView: View {
    let slide: Slide?
    /// New or changed parts, drawn in green (`SlideChanges`).
    var changed: Set<String> = []

    var body: some View {
        let content = slide.map { SlideContent(slide: $0, changed: changed) }
        GeometryReader { space in
            if let content {
                let scale = max(0.01, min(space.size.width / content.size.width, space.size.height / content.size.height))
                content.body(scale: scale, spare: (space.size.width - content.size.width * scale) / 2)
                    .frame(width: space.size.width, height: space.size.height)
            } else {
                Text("The drawing appears here")
                    .font(.system(size: min(30, space.size.width / 40 + 6)))
                    .foregroundStyle(Theme.muted)
                    .frame(width: space.size.width, height: space.size.height)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(slide?.title ?? "No drawing yet")
    }
}

/// The drawing itself. Positions are absolute and already mirrored for
/// right-to-left slides.
@MainActor
private struct SlideContent {
    let slide: Slide
    let changed: Set<String>
    let size: CGSize
    private let isRTL: Bool
    private let flow: FlowLayout?
    private let rows: SlideMetrics.Rows?
    private var isTallTimeline: Bool { slide.kind == .timeline && slide.items.count > 5 }

    init(slide: Slide, changed: Set<String>) {
        self.slide = slide
        self.changed = changed
        isRTL = slide.isRightToLeft
        let page = SlideMetrics.size
        switch slide.kind {
        case .flow:
            let layout = FlowLayout(slide, isRightToLeft: isRTL)
            (flow, rows, size) = (layout, nil, layout.boxes.isEmpty ? page : layout.size)
        case .list:
            let measured = SlideMetrics.rows(slide.items.map(\.text), width: page.width - 164)
            (flow, rows, size) = (nil, measured, CGSize(width: page.width, height: measured.height))
        case .timeline where slide.items.count > 5:
            let measured = SlideMetrics.rows(slide.items.map(Self.oneLine), width: page.width - 390, sizes: [28, 25, 22])
            (flow, rows, size) = (nil, measured, CGSize(width: page.width, height: measured.height))
        case .timeline, .text:
            (flow, rows, size) = (nil, nil, page)
        }
    }

    private static func oneLine(_ item: Slide.Item) -> String {
        [item.text, item.who].compactMap { $0 }.joined(separator: "  ")
    }

    /// `spare` is the empty space on each side of a slide in a wider frame.
    /// The text starts at the frame's edge; only a flow stays in the middle.
    func body(scale: CGFloat, spare: CGFloat) -> some View {
        let toEdge = isRTL ? spare : -spare
        return ZStack(alignment: .topLeading) {
            title(scale).offset(x: slide.kind == .flow ? toEdge : 0)
            switch slide.kind {
            case .flow: flowView(scale)
            case .list: listView(scale)
            case .timeline: if isTallTimeline { tallTimeline(scale) } else { timeline(scale) }
            case .text: textView(scale)
            }
        }
        .frame(width: size.width * scale, height: size.height * scale, alignment: .topLeading)
        .offset(x: slide.kind == .flow ? 0 : toEdge)
    }

    // MARK: Text

    /// Text in a box given by its top-left corner in slide space.
    private func text(_ string: String, _ font: CGFloat, _ weight: Font.Weight = .regular, _ color: Color = Theme.ink,
                      in box: CGRect, alignment: Alignment = .topLeading, leading: CGFloat = 1.3,
                      _ scale: CGFloat) -> some View {
        let isCentered = alignment == .center
        let flipped: Alignment = isCentered ? .center : (isRTL ? .topTrailing : .topLeading)
        let frame = isRTL && !isCentered ? mirrored(box) : box
        // SwiftUI adds space between lines on top of the font's own height.
        let spacing = font * (leading - 1.193)
        return Text(verbatim: string)
            .font(.system(size: font * scale, weight: weight))
            .foregroundStyle(color)
            .lineSpacing(spacing * scale)
            .multilineTextAlignment(isCentered ? .center : (isRTL ? .trailing : .leading))
            .frame(width: frame.width * scale, height: frame.height * scale, alignment: flipped)
            .offset(x: frame.minX * scale, y: frame.minY * scale)
    }

    private func mirrored(_ box: CGRect) -> CGRect {
        CGRect(x: size.width - box.maxX, y: box.minY, width: box.width, height: box.height)
    }

    private func dot(_ center: CGPoint, radius: CGFloat, _ color: Color, _ scale: CGFloat) -> some View {
        let x = isRTL ? size.width - center.x : center.x
        return Circle().fill(color)
            .frame(width: radius * 2 * scale, height: radius * 2 * scale)
            .offset(x: (x - radius) * scale, y: (center.y - radius) * scale)
    }

    private func isHot(_ id: String) -> Bool { changed.contains(id) }

    private func title(_ scale: CGFloat) -> some View {
        let width = size.width - 116
        let font = SlideMetrics.fitting(slide.title, in: CGSize(width: width, height: 60), from: size.width / 29,
                                        to: 24, weight: .bold, leading: 1.25)
        return text(slide.title, font, .bold, isHot(SlideChanges.titleKey) ? Theme.accent : Theme.ink,
                    in: CGRect(x: 58, y: 40, width: width, height: 60), scale)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Flow

    @ViewBuilder
    private func flowView(_ scale: CGFloat) -> some View {
        if let flow {
            let nodes = Dictionary(slide.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Changed arrows last, so they are on top where two meet.
            let arrows = flow.arrows.filter { !isHot($0) } + flow.arrows.filter { isHot($0) }
            ForEach(Array(arrows.enumerated()), id: \.offset) { _, arrow in
                let color = isHot(arrow) ? Theme.accent : Theme.muted
                ArrowLine(arrow: arrow, scale: scale)
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5 * scale, lineCap: .round, lineJoin: .round))
                ArrowHead(arrow: arrow, scale: scale).fill(color)
            }
            ForEach(flow.boxes, id: \.id) { box in
                if let node = nodes[box.id] { boxView(node, box, scale) }
            }
            ForEach(Array(arrows.enumerated()), id: \.offset) { _, arrow in
                if let label = arrow.edge.label { labelView(label, arrow, scale) }
            }
        }
    }

    private func isHot(_ arrow: FlowLayout.Arrow) -> Bool { changed.contains(SlideChanges.key(arrow.edge)) }

    private func boxView(_ node: Slide.Node, _ box: FlowLayout.Box, _ scale: CGFloat) -> some View {
        let hot = isHot(node.id)
        // A diamond's text has only its middle.
        let inside = node.isQuestion ? CGSize(width: 118, height: 74) : CGSize(width: 150, height: 86)
        let font = SlideMetrics.fitting(node.text, in: inside, from: 21, to: 12, weight: .medium, leading: 1.19)
        let shape = NodeShape(isDiamond: node.isQuestion, corner: 14 * scale)
        return ZStack(alignment: .topLeading) {
            shape.fill(hot ? Theme.softFill : node.isQuestion ? Theme.hover : Theme.background)
                .overlay { shape.stroke(hot ? Theme.accent : Theme.ink, style: StrokeStyle(lineWidth: (hot ? 3.5 : 2) * scale, lineJoin: .round)) }
                .frame(width: box.frame.width * scale, height: box.frame.height * scale)
                .offset(x: box.frame.minX * scale, y: box.frame.minY * scale)
            text(node.text, font, .medium,
                 in: CGRect(x: box.center.x - inside.width / 2, y: box.center.y - inside.height / 2,
                            width: inside.width, height: inside.height),
                 alignment: .center, leading: 1.193, scale)
        }
    }

    private func labelView(_ label: String, _ arrow: FlowLayout.Arrow, _ scale: CGFloat) -> some View {
        Text(verbatim: label)
            .font(.system(size: 21 * scale, weight: .semibold))
            .foregroundStyle(isHot(arrow) ? Theme.accent : Theme.muted)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5 * scale)
            .background(Theme.slide)
            .position(x: arrow.label.x * scale, y: arrow.label.y * scale)
    }

    // MARK: List and text

    @ViewBuilder
    private func listView(_ scale: CGFloat) -> some View {
        if let rows {
            ForEach(Array(zip(slide.items, rows.tops)), id: \.0.id) { item, top in
                let color = isHot(item.id) ? Theme.accent : Theme.ink
                dot(CGPoint(x: 74, y: top + rows.font * 0.62), radius: 8, color, scale)
                text(item.text, rows.font, isHot(item.id) ? .semibold : .regular, color,
                     in: CGRect(x: 106, y: top, width: size.width - 164, height: size.height - top), scale)
            }
        }
    }

    private func textView(_ scale: CGFloat) -> some View {
        let box = CGRect(x: 58, y: SlideMetrics.firstRow, width: size.width - 116, height: size.height - SlideMetrics.firstRow - 36)
        let font = SlideMetrics.fitting(slide.text, in: box.size, from: 40, to: 22, weight: .regular, leading: 1.4)
        return text(slide.text, font, .regular, isHot(SlideChanges.textKey) ? Theme.accent : Theme.ink,
                    in: box, leading: 1.4, scale)
    }

    // MARK: Timeline

    /// Up to five events side by side.
    @ViewBuilder
    private func timeline(_ scale: CGFloat) -> some View {
        let y: CGFloat = 330, width = (size.width - 100) / CGFloat(max(1, slide.items.count))
        Capsule().fill(Theme.line)
            .frame(width: (size.width - 120) * scale, height: 6 * scale)
            .offset(x: 60 * scale, y: (y - 3) * scale)
        ForEach(Array(slide.items.enumerated()), id: \.element.id) { index, item in
            let x = 64 + width * CGFloat(index), inner = width - 22
            let color = isHot(item.id) ? Theme.accent : Theme.ink
            let when = item.when ?? "", space = CGSize(width: inner, height: item.who == nil ? 236 : 200)
            let date = SlideMetrics.fitting(when, in: CGSize(width: inner, height: 84), from: 31, to: 18, weight: .bold, leading: 1.2)
            let dateHeight = SlideMetrics.height(when, font: date, weight: .bold, lineHeight: date * 1.2, width: inner)
            let font = SlideMetrics.fitting(item.text, in: space, from: 26, to: 17, weight: .medium, leading: 1.27)
            let height = SlideMetrics.height(item.text, font: font, weight: .medium, lineHeight: font * 1.27, width: inner)
            dot(CGPoint(x: x + 13, y: y), radius: 13, Theme.accent, scale)
            text(when, date, .bold, color, in: CGRect(x: x, y: y - 34 - dateHeight, width: inner, height: dateHeight + 4), leading: 1.2, scale)
            text(item.text, font, isHot(item.id) ? .semibold : .regular, color,
                 in: CGRect(x: x, y: y + 36, width: inner, height: height + 4), leading: 1.27, scale)
            if let who = item.who {
                text(who, min(font, 23), .regular, Theme.muted,
                     in: CGRect(x: x, y: y + 44 + height, width: inner, height: 32), scale)
            }
        }
    }

    /// More events than fit side by side stand below each other.
    @ViewBuilder
    private func tallTimeline(_ scale: CGFloat) -> some View {
        if let rows, let first = rows.tops.first, let last = rows.tops.last {
            let middle = rows.font * 0.62, x: CGFloat = 288
            Capsule().fill(Theme.line)
                .frame(width: 5 * scale, height: (last - first) * scale)
                .offset(x: ((isRTL ? size.width - x : x) - 2.5) * scale, y: (first + middle) * scale)
            ForEach(Array(zip(slide.items, rows.tops)), id: \.0.id) { item, top in
                let color = isHot(item.id) ? Theme.accent : Theme.ink
                let when = item.when ?? ""
                let date = SlideMetrics.fitting(when, in: CGSize(width: 200, height: rows.font * 1.3), from: rows.font, to: 15,
                                                weight: .bold, leading: 1.3)
                dot(CGPoint(x: x, y: top + middle), radius: 10, Theme.accent, scale)
                text(when, date, .bold, color, in: CGRect(x: 58, y: top, width: 206, height: rows.font * 1.5), scale)
                row(item, rows.font, color, in: CGRect(x: 324, y: top, width: size.width - 390, height: size.height - top), scale)
            }
        }
    }

    private func row(_ item: Slide.Item, _ font: CGFloat, _ color: Color, in box: CGRect, _ scale: CGFloat) -> some View {
        let frame = isRTL ? mirrored(box) : box
        let who = item.who.map { Text(verbatim: "  \($0)").foregroundStyle(Theme.muted) } ?? Text(verbatim: "")
        return (Text(verbatim: item.text).foregroundStyle(color) + who)
            .font(.system(size: font * scale))
            .lineSpacing(font * 0.107 * scale)
            .multilineTextAlignment(isRTL ? .trailing : .leading)
            .frame(width: frame.width * scale, height: frame.height * scale, alignment: isRTL ? .topTrailing : .topLeading)
            .offset(x: frame.minX * scale, y: frame.minY * scale)
    }
}

// MARK: - Shapes

private struct NodeShape: Shape {
    let isDiamond: Bool
    let corner: CGFloat

    func path(in rect: CGRect) -> Path {
        guard isDiamond else { return Path(roundedRect: rect, cornerRadius: corner, style: .continuous) }
        return Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}

private struct ArrowLine: Shape {
    let arrow: FlowLayout.Arrow
    let scale: CGFloat

    func path(in rect: CGRect) -> Path {
        var points = arrow.points
        // The line ends inside the head, not at its tip.
        let tip = points[points.count - 1]
        let isForward = tip.x >= points[points.count - 2].x
        points[points.count - 1].x -= isForward ? 7 : -7
        return Path { path in
            path.move(to: points[0])
            if arrow.isCurve {
                let reach = max(24, abs(tip.x - points[0].x) * 0.55) * (isForward ? 1 : -1)
                path.addCurve(to: points[1],
                              control1: CGPoint(x: points[0].x + reach, y: points[0].y),
                              control2: CGPoint(x: tip.x - reach, y: points[1].y))
            } else {
                for i in 1..<points.count - 1 {
                    path.addArc(tangent1End: points[i], tangent2End: points[i + 1], radius: 12)
                }
                path.addLine(to: points[points.count - 1])
            }
        }
        .applying(CGAffineTransform(scaleX: scale, y: scale))
    }
}

private struct ArrowHead: Shape {
    let arrow: FlowLayout.Arrow
    let scale: CGFloat

    func path(in rect: CGRect) -> Path {
        let tip = arrow.points[arrow.points.count - 1]
        let back: CGFloat = tip.x >= arrow.points[arrow.points.count - 2].x ? -11 : 11
        return Path { path in
            path.move(to: tip)
            path.addLine(to: CGPoint(x: tip.x + back, y: tip.y - 7))
            path.addLine(to: CGPoint(x: tip.x + back, y: tip.y + 7))
            path.closeSubpath()
        }
        .applying(CGAffineTransform(scaleX: scale, y: scale))
    }
}
