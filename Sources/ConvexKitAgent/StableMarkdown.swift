import Foundation

/// Finds the part of a streaming Markdown reply that is made of *completed*
/// blocks, so a UI can show whole blocks instead of half-typed markup.
///
/// A block counts as complete when:
/// - a paragraph is followed by a blank line,
/// - a heading or a thematic break (`---`) has its whole line,
/// - a list item is followed by the start of the next item,
/// - a fenced code block (```` ``` ```` or `~~~`) has its closing fence.
///
/// An open code fence is always held back. Anything else held back for longer
/// than `maxPending` characters is released anyway: every complete line, or
/// else up to the last space.
///
/// The prefix never shrinks as more text is appended, whatever the chunking.
/// Lengths are UTF-16 offsets, as in JavaScript, so they match a server that
/// chunks its deltas with the same rule.
public enum StableMarkdown {
    /// How many characters may be held back before a long paragraph is
    /// released at a line or word boundary.
    public static let defaultMaxPending = 600

    /// The length, in UTF-16 code units, of the prefix of `text` made of
    /// completed Markdown blocks.
    public static func length(of text: String, maxPending: Int = defaultMaxPending) -> Int {
        let source = text as NSString
        let length = source.length
        var stable = 0
        var inFence = false
        var fenceMarker = ""
        var previousWasListItem = false

        var start = 0
        while start <= length {
            let newline = source.range(
                of: "\n", options: .literal, range: NSRange(location: start, length: length - start))
            guard newline.location != NSNotFound else { break }
            let line = source.substring(with: NSRange(location: start, length: newline.location - start)) as NSString
            let end = newline.location + 1
            let fenceMatch = fence.firstMatch(in: line as String, range: NSRange(location: 0, length: line.length))

            if inFence {
                if let fenceMatch {
                    let marker = line.substring(with: fenceMatch.range(at: 1))
                    let info = line.substring(with: fenceMatch.range(at: 2))
                    if marker.first == fenceMarker.first, marker.count >= fenceMarker.count,
                        info.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        inFence = false
                        stable = end
                    }
                }
            } else if let fenceMatch {
                inFence = true
                fenceMarker = line.substring(with: fenceMatch.range(at: 1))
                previousWasListItem = false
            } else if (line as String).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stable = end
                previousWasListItem = false
            } else if matches(listItem, line) {
                // The previous item is complete now that this one has begun.
                if previousWasListItem { stable = start }
                previousWasListItem = true
            } else if matches(heading, line) || matches(rule, line) {
                stable = end
                previousWasListItem = false
            }
            // Any other line continues the current paragraph or list item.
            start = end
        }
        // The next item has begun even though its first line is still arriving.
        if !inFence, previousWasListItem {
            let tail = source.substring(from: min(start, length)) as NSString
            if matches(listItem, tail) { stable = start }
        }

        if inFence || length - stable <= maxPending { return stable }
        // Too much held back: release every complete line, else up to the last space.
        let lastNewline = source.range(of: "\n", options: [.literal, .backwards])
        let lastLineEnd = lastNewline.location == NSNotFound ? 0 : lastNewline.location + 1
        if lastLineEnd > stable { return lastLineEnd }
        let lastSpace = source.range(of: " ", options: [.literal, .backwards])
        let afterSpace = lastSpace.location == NSNotFound ? 0 : lastSpace.location + 1
        return afterSpace > stable ? afterSpace : stable
    }

    /// The prefix of `text` made of completed Markdown blocks.
    public static func prefix(of text: String, maxPending: Int = defaultMaxPending) -> String {
        let utf16 = text.utf16
        let end = utf16.index(utf16.startIndex, offsetBy: min(length(of: text, maxPending: maxPending), utf16.count))
        return String(text[..<end])
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            preconditionFailure("Invalid stable-markdown pattern \(pattern): \(error)")
        }
    }

    private static let fence = regex(#"^ {0,3}(`{3,}|~{3,})(.*)$"#)
    private static let listItem = regex(#"^\s{0,3}([-*+]|\d{1,9}[.)])\s+"#)
    private static let heading = regex(#"^\s{0,3}#{1,6}\s"#)
    private static let rule = regex(#"^\s{0,3}([-*_])(\s*\1){2,}\s*$"#)

    private static func matches(_ regex: NSRegularExpression, _ line: NSString) -> Bool {
        regex.firstMatch(in: line as String, range: NSRange(location: 0, length: line.length)) != nil
    }
}
