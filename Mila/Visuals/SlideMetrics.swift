import AppKit

/// Text sizes on a slide, in the slide's own 1240-wide space. Measured, so
/// what is drawn never overlaps or runs out of its box.
enum SlideMetrics {
    static let size = CGSize(width: 1240, height: 660)
    /// Letters of 12 points stand up to 10% wider apart than those measured
    /// here, so a line that only just fits would break when it is drawn.
    static let spare: CGFloat = 0.9

    static func height(_ text: String, font size: CGFloat, weight: NSFont.Weight = .regular,
                       lineHeight: CGFloat, width: CGFloat) -> CGFloat {
        CGFloat(lineCount(text, font: size, weight: weight, width: width)) * lineHeight
    }

    static func lineCount(_ text: String, font size: CGFloat, weight: NSFont.Weight = .regular, width: CGFloat) -> Int {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: width * spare, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return max(1, Int((bounds.height / NSLayoutManager().defaultLineHeight(for: font)).rounded()))
    }

    static func widestWord(_ text: String, font size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        return text.split(separator: " ").map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    }

    /// The largest size at which the text fits, without breaking a word.
    static func fitting(_ text: String, in box: CGSize, from largest: CGFloat, to smallest: CGFloat,
                        weight: NSFont.Weight, leading: CGFloat) -> CGFloat {
        var size = largest
        while size > smallest {
            if widestWord(text, font: size, weight: weight) <= box.width * spare,
               height(text, font: size, weight: weight, lineHeight: size * leading, width: box.width) <= box.height {
                return size
            }
            size -= 1
        }
        return smallest
    }

    // MARK: Lists

    /// Rows of a list or of a tall timeline: the text size and each row's top.
    struct Rows: Equatable {
        var font: CGFloat
        var tops: [CGFloat]
        var height: CGFloat
    }

    private static func isLow(_ height: CGFloat?) -> Bool { height.map { $0 < 620 } ?? false }
    /// The title is 60 high. A low slide has less empty space around it.
    static func titleTop(_ pageHeight: CGFloat?) -> CGFloat { isLow(pageHeight) ? 24 : 40 }
    static func firstRow(_ page: CGSize) -> CGFloat { isLow(page.height) ? 98 : 146 }

    /// The largest text that keeps every row on the page. When even the
    /// smallest doesn't, `height` is more than the page has. `dates` stand
    /// beside the rows of a tall timeline.
    static func rows(_ texts: [String], width: CGFloat, dates: [String] = [], dateWidth: CGFloat = 0,
                     page: CGSize, sizes: [CGFloat]) -> Rows {
        var rows = Rows(font: 0, tops: [], height: 0)
        for font in sizes {
            let gap = font * (font == sizes.last ? 0.7 : 0.8)
            var y = firstRow(page)
            var tops: [CGFloat] = []
            for (i, text) in texts.enumerated() {
                tops.append(y)
                let date = dates.indices.contains(i)
                    ? height(dates[i], font: font, weight: .bold, lineHeight: font * 1.3, width: dateWidth) : 0
                y += max(date, height(text, font: font, weight: .medium, lineHeight: font * 1.3, width: width)) + gap
            }
            rows = Rows(font: font, tops: tops, height: y - gap + 24)
            if rows.height <= page.height { break }
        }
        return rows
    }
}
