import SwiftUI

/// Draws one slide in the space there is (`SlideLayout`), in the page and in
/// the Present window.
struct SlideView: View {
    let slide: Slide?
    /// New or changed parts, drawn in green (`SlideChanges`).
    var changed: Set<String> = []

    var body: some View {
        GeometryReader { space in
            if let slide {
                let content = SlideContent(layout: SlideLayout(slide, in: space.size), changed: changed)
                if content.layout.scrolls(in: space.size) {
                    // Another slide starts at its top; a change to this one stays put.
                    ScrollView(.vertical) { content.body }.id(slide.id)
                } else {
                    content.body
                }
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
    let layout: SlideLayout
    let changed: Set<String>
    private var slide: Slide { layout.slide }
    private var size: CGSize { layout.size }
    private var isRTL: Bool { layout.isRTL }

    var body: some View {
        let scale = layout.scale
        return ZStack(alignment: .topLeading) {
            title(scale)
            switch slide.kind {
            case .flow: flowView(scale)
            case .list: listView(scale)
            case .timeline: if let timeline = layout.timeline { timelineView(timeline, scale) } else { tallTimeline(scale) }
            case .text: textView(scale)
            }
        }
        .frame(width: size.width * scale, height: size.height * scale, alignment: .topLeading)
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
        return Text(verbatim: string.directed(in: isRTL))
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
                    in: CGRect(x: 58, y: SlideMetrics.titleTop(size.height), width: width, height: 60), scale)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Flow

    @ViewBuilder
    private func flowView(_ scale: CGFloat) -> some View {
        if let flow = layout.flow {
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
        let inside = FlowLayout.words(node, in: box)
        let font = SlideMetrics.fitting(node.text, in: inside, from: FlowLayout.font, to: 12, weight: .medium, leading: 1.193)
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
        Text(verbatim: label.directed(in: isRTL))
            .font(.system(size: FlowLayout.font * scale, weight: .semibold))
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
        if let rows = layout.rows {
            ForEach(Array(zip(slide.items, rows.tops)), id: \.0.id) { item, top in
                let color = isHot(item.id) ? Theme.accent : Theme.ink
                dot(CGPoint(x: 74, y: top + rows.font * 0.62), radius: 8, color, scale)
                text(item.text, rows.font, isHot(item.id) ? .semibold : .regular, color,
                     in: CGRect(x: 106, y: top, width: size.width - 164, height: size.height - top), scale)
            }
        }
    }

    private func textView(_ scale: CGFloat) -> some View {
        let top = SlideMetrics.firstRow(size)
        let box = CGRect(x: 58, y: top, width: size.width - 116, height: size.height - top)
        return text(slide.text, layout.textFont, .regular, isHot(SlideChanges.textKey) ? Theme.accent : Theme.ink,
                    in: box, leading: 1.4, scale)
    }

    // MARK: Timeline

    /// Up to five events side by side.
    @ViewBuilder
    private func timelineView(_ timeline: SlideLayout.Timeline, _ scale: CGFloat) -> some View {
        let y = timeline.line, width = SlideLayout.timelineColumn(size, count: slide.items.count)
        Capsule().fill(Theme.line)
            .frame(width: (size.width - 120) * scale, height: 6 * scale)
            .offset(x: 60 * scale, y: (y - 3) * scale)
        ForEach(Array(slide.items.enumerated()), id: \.element.id) { index, item in
            let x = 64 + width * CGFloat(index), inner = width - 22
            let color = isHot(item.id) ? Theme.accent : Theme.ink
            let when = item.when ?? "", font = timeline.font
            let dateHeight = timeline.dateHeights[index], height = timeline.heights[index]
            dot(CGPoint(x: x + 13, y: y), radius: 13, Theme.accent, scale)
            text(when, timeline.dateFont, .bold, color, in: CGRect(x: x, y: y - 34 - dateHeight, width: inner, height: dateHeight + 4), leading: 1.2, scale)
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
        if let rows = layout.rows, let first = rows.tops.first, let last = rows.tops.last {
            let middle = rows.font * 0.62, dateWidth = layout.dateWidth, x = 58 + dateWidth + 24
            Capsule().fill(Theme.line)
                .frame(width: 5 * scale, height: (last - first) * scale)
                .offset(x: ((isRTL ? size.width - x : x) - 2.5) * scale, y: (first + middle) * scale)
            ForEach(Array(zip(slide.items, rows.tops)), id: \.0.id) { item, top in
                let color = isHot(item.id) ? Theme.accent : Theme.ink
                dot(CGPoint(x: x, y: top + middle), radius: 10, Theme.accent, scale)
                text(item.when ?? "", rows.font, .bold, color, in: CGRect(x: 58, y: top, width: dateWidth, height: size.height - top), scale)
                row(item, rows.font, color, in: CGRect(x: x + 36, y: top, width: size.width - dateWidth - 184, height: size.height - top), scale)
            }
        }
    }

    private func row(_ item: Slide.Item, _ font: CGFloat, _ color: Color, in box: CGRect, _ scale: CGFloat) -> some View {
        let frame = isRTL ? mirrored(box) : box
        let who = item.who.map { Text(verbatim: "  " + TextDirection.isolated($0)).foregroundStyle(Theme.muted) } ?? Text(verbatim: "")
        return (Text(verbatim: item.text.directed(in: isRTL)).foregroundStyle(color) + who)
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
