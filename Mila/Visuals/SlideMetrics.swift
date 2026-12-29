import AppKit

/// Text sizes on a slide, in the slide's own 1240-wide space. Measured, so
/// what is drawn never overlaps or runs out of its box.
enum SlideMetrics {
    static let size = CGSize(width: 1240, height: 660)
    private static let spare: CGFloat = 0.94

    static func height(_ text: String, font size: CGFloat, weight: NSFont.Weight = .regular,
                       lineHeight: CGFloat, width: CGFloat) -> CGFloat {
        CGFloat(lineCount(text, font: size, weight: weight, width: width)) * lineHeight
    }

    static func lineCount(_ text: String, font size: CGFloat, weight: NSFont.Weight = .regular, width: CGFloat) -> Int {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        // Narrower than what is drawn: small text is spaced wider, so a line
        // that only just fits here breaks when the slide is shown small.
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: width * spare, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return max(1, Int((bounds.height / NSLayoutManager().defaultLineHeight(for: font)).rounded()))
    }

    private static func widestWord(_ text: String, font size: CGFloat, weight: NSFont.Weight) -> CGFloat {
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

    static let firstRow: CGFloat = 146

    /// The largest text that keeps every row on the slide. When even the
    /// smallest doesn't, the slide gets taller.
    static func rows(_ texts: [String], width: CGFloat, sizes: [CGFloat] = [33, 28, 25]) -> Rows {
        var rows = Rows(font: 0, tops: [], height: 0)
        for font in sizes {
            let gap = font * 0.8
            var y = firstRow
            var tops: [CGFloat] = []
            for text in texts {
                tops.append(y)
                y += height(text, font: font, weight: .medium, lineHeight: font * 1.3, width: width) + gap
            }
            rows = Rows(font: font, tops: tops, height: max(size.height, y - gap + 40))
            if rows.height <= size.height { break }
        }
        return rows
    }
}
