import Foundation

/// Reads the answers language models give: JSON that may be wrapped in prose
/// or code fences, action items, and the labelled notes sent with a prompt.
enum AIAnswer {
    /// Result of a successful parse. `summary` is empty when the model
    /// emitted only items (legacy / mid-call). Callers should keep the
    /// last good summary in that case rather than blanking the UI.
    struct ParsedResponse {
        let summary: String
        let items: [ActionItem]
    }

    /// Parse the LLM's response — preferred form is a single JSON object
    /// `{"summary": "...", "items": [...]}`; we also accept a bare
    /// `[...]` items array for back-compat with the original prompt
    /// shape and for runs where the model decides to skip the summary.
    /// The CLI occasionally wraps output in prose or ```json fences,
    /// so we extract the first balanced JSON block we find rather than
    /// insisting on a clean parse.
    static func parseEnvelope(from raw: String) -> ParsedResponse {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Try object form first.
        if let range = findFirstJSONStructure(in: trimmed, opening: "{", closing: "}"),
           let data = String(trimmed[range]).data(using: .utf8),
           let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
           envelope.summary != nil || envelope.items != nil {
            let items = (envelope.items ?? []).compactMap(Self.makeItem(from:))
            return ParsedResponse(
                summary: (envelope.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                items: items
            )
        }
        // Fall back to bare array (legacy prompt / partial output).
        return ParsedResponse(summary: "", items: parseActionItems(from: raw))
    }

    /// Legacy helper — parse a bare JSON array of items. Retained so the
    /// existing tests keep working AND so a fall-back path is available
    /// when the LLM ignores the object-form instruction.
    static func parseActionItems(from raw: String) -> [ActionItem] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let jsonRange = findFirstJSONArray(in: trimmed) else { return [] }
        let jsonText = String(trimmed[jsonRange])
        guard let data = jsonText.data(using: .utf8) else { return [] }
        do {
            let decoded = try JSONDecoder().decode([Wire].self, from: data)
            return decoded.compactMap(Self.makeItem(from:))
        } catch {
            return []
        }
    }

    private static func makeItem(from wire: Wire) -> ActionItem? {
        let id = wire.id?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = wire.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id, !id.isEmpty, let text, !text.isEmpty else { return nil }
        let source: ActionItem.Source = (wire.source ?? "inferred") == "voice_command"
            ? .voiceCommand : .llmInferred
        return ActionItem(
            id: id,
            text: text,
            speaker: wire.speaker?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty(),
            timestampSeconds: wire.timestamp_seconds ?? 0,
            source: source,
            addedAt: Date()
        )
    }

    private struct Envelope: Decodable {
        let summary: String?
        let items: [Wire]?
    }

    /// Lenient extractor: finds the first balanced `[...]` substring. The
    /// CLI sometimes prefixes "Here is the JSON:" or wraps in ```json
    /// fences — neither is JSON-parseable as-is, but we can still pluck
    /// out the array.
    static func findFirstJSONArray(in s: String) -> Range<String.Index>? {
        findFirstJSONStructure(in: s, opening: "[", closing: "]")
    }

    /// Generalised balanced-bracket extractor. Honours `"`-quoted strings
    /// so quoted bracket characters never throw off the depth counter.
    static func findFirstJSONStructure(in s: String,
                                       opening: Character,
                                       closing: Character) -> Range<String.Index>? {
        guard let start = s.firstIndex(of: opening) else { return nil }
        var depth = 0
        var inString = false
        var escape = false
        var idx = start
        while idx < s.endIndex {
            let ch = s[idx]
            if escape { escape = false }
            else if ch == "\\" && inString { escape = true }
            else if ch == "\"" { inString.toggle() }
            else if !inString {
                if ch == opening { depth += 1 }
                else if ch == closing {
                    depth -= 1
                    if depth == 0 {
                        let endIdx = s.index(after: idx)
                        return start..<endIdx
                    }
                }
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    private struct Wire: Decodable {
        let id: String?
        let text: String?
        let speaker: String?
        let timestamp_seconds: Double?
        let source: String?
    }

    /// `prompt` with the user's notes about this meeting behind it. The notes
    /// are usually an agenda, which reads like a list of decisions already
    /// taken, so the text says plainly that they are not part of the meeting.
    static func prompt(_ prompt: String, withNotes notes: String) -> String {
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty else { return prompt }
        return """
        \(prompt)

        ---
        BACKGROUND NOTES (supplied by the user before this meeting — these are NOT part of the transcript and describe what the user PLANNED to discuss):
        \(notes)

        Use the notes only to interpret what you actually hear: names, spellings, acronyms, and which topic is being discussed. Do NOT summarise the notes, and do NOT turn them into action items. Every action item and every sentence of the summary must come from the transcript itself — if something in the notes never comes up in the conversation, it does not appear in your output at all.
        """
    }
}

private extension String {
    func nilIfEmpty() -> String? { isEmpty ? nil : self }
}
