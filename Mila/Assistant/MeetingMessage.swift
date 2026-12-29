import Foundation

/// The message Mila sends, written by Mila itself. The AI only passes it on.
struct MeetingMessage {
    let title: String
    let lines: [SummaryLine]
    let items: [String]
    let isRTL: Bool
    private let isHebrew: Bool

    init(_ recording: Recording) {
        title = recording.title.split(whereSeparator: \.isNewline).joined(separator: " ")
        lines = SummaryLine.lines(in: recording.summary ?? "")
        items = (recording.actionItems ?? []).map {
            $0.text.split(whereSeparator: \.isNewline).joined(separator: " ")
        }.filter { !$0.isEmpty }
        isRTL = AIOverviewSection.isRTL(summary: recording.summary, items: recording.actionItems ?? [],
                                        recordingLanguage: recording.language)
        isHebrew = AIOverviewSection.isHebrew(summary: recording.summary, items: recording.actionItems ?? [])
    }

    var isEmpty: Bool { lines.isEmpty && items.isEmpty }

    private var itemsHeading: String { isHebrew ? "משימות" : "Action items" }

    // MARK: Slack

    /// Slack refuses more than 5,000 characters in one message.
    static let slackLimit = 4500

    /// Slack's server takes ordinary Markdown.
    var slack: String {
        var parts = ["**\(title)**"]
        parts += lines.map { line in
            switch line.kind {
            case .heading: return "\n**\(line.text)**"
            case .bullet: return String(repeating: "  ", count: line.level) + "- " + line.text
            case .text: return line.text
            }
        }
        if !items.isEmpty { parts += ["\n**\(itemsHeading)**"] + items.map { "- " + $0 } }
        var text = ""
        for part in parts {
            guard text.utf16.count + part.utf16.count < Self.slackLimit else {
                return text + "\n\n" + (isHebrew ? "ההמשך נמצא ב-Mila." : "The rest is in Mila.")
            }
            text += (text.isEmpty ? "" : "\n") + part
        }
        return text
    }

    // MARK: Email

    var plain: String {
        var parts = lines.map { line in
            let text = line.text.replacingOccurrences(of: "**", with: "")
            switch line.kind {
            case .heading: return "\n" + text
            case .bullet: return String(repeating: "  ", count: line.level) + "• " + text
            case .text: return text
            }
        }
        if !items.isEmpty { parts += ["\n" + itemsHeading] + items.map { "• " + $0 } }
        return parts.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    var html: String {
        var body = ""
        var open = 0
        func lists(_ depth: Int) {
            while open < depth { body += "<ul>"; open += 1 }
            while open > depth { body += "</ul>"; open -= 1 }
        }
        for line in lines {
            lists(line.kind == .bullet ? line.level + 1 : 0)
            switch line.kind {
            case .heading: body += "<h3>\(Self.html(line.text))</h3>"
            case .bullet: body += "<li>\(Self.html(line.text))</li>"
            case .text: body += "<p>\(Self.html(line.text))</p>"
            }
        }
        lists(0)
        if !items.isEmpty {
            body += "<h3>\(itemsHeading)</h3><ul>" + items.map { "<li>\(Self.html($0))</li>" }.joined() + "</ul>"
        }
        let side = isRTL ? "rtl" : "ltr"
        return "<div dir=\"\(side)\" style=\"text-align:\(isRTL ? "right" : "left")\">\(body)</div>"
    }

    /// Escaped, with `**bold**` kept.
    private static func html(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "<b>$1</b>", options: .regularExpression)
    }
}
