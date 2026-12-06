import ConvexKitAgent
import Foundation
import Testing

/// Same cases as the production paragraph stream these were ported from.
@Suite
struct StableMarkdownTests {
    func stable(_ text: String, maxPending: Int = StableMarkdown.defaultMaxPending) -> String {
        StableMarkdown.prefix(of: text, maxPending: maxPending)
    }

    /// Feeds `chunks` one delta at a time; returns what was stable after each.
    func replay(_ chunks: [String], maxPending: Int = StableMarkdown.defaultMaxPending) -> [String] {
        var text = ""
        return chunks.map { chunk in
            text += chunk
            return stable(text, maxPending: maxPending)
        }
    }

    @Test func holdsAParagraphBackUntilABlankLineEndsIt() {
        #expect(stable("You had **80,1 kg**") == "")
        #expect(stable("You had **80,1 kg** this morning.\n") == "")
        #expect(stable("You had **80,1 kg** this morning.\n\nNext") == "You had **80,1 kg** this morning.\n\n")
    }

    @Test func findsParagraphBreaksSplitAcrossDeltas() {
        let steps = replay(["First para", "graph.\n", "\n", "Second ", "one.\n", "\nThird"])
        #expect(
            steps == [
                "",
                "",
                "First paragraph.\n\n",
                "First paragraph.\n\n",
                "First paragraph.\n\n",
                "First paragraph.\n\nSecond one.\n\n",
            ])
    }

    @Test func keepsALineThatContinuesAParagraphWithIt() {
        #expect(stable("Line one\nline two\n\n") == "Line one\nline two\n\n")
        #expect(stable("Line one\nline two\n") == "")
    }

    @Test func publishesAFencedCodeBlockOnlyAfterItsClosingFence() throws {
        let code = "Try:\n\n```js\nconst a = 1;\n\nconst b = 2;\n```\nAfter"
        func upTo(_ marker: String) throws -> String {
            let range = try #require(code.range(of: marker))
            return String(code[..<range.lowerBound])
        }
        #expect(stable(try upTo("const b")) == "Try:\n\n")
        // A blank line inside the fence is not a paragraph break.
        #expect(stable(try upTo("```\nAfter")) == "Try:\n\n")
        // The closing fence line must be complete.
        #expect(stable(try upTo("\nAfter")) == "Try:\n\n")
        #expect(stable(code) == (try upTo("After")))
    }

    @Test func onlyClosesAFenceWithTheSameMarker() {
        let text = "~~~\nuse ``` here\n\nstill code\n"
        #expect(stable(text) == "")
        #expect(stable(text + "~~~\n") == text + "~~~\n")
    }

    @Test func releasesAListItemOnceTheNextOneBegins() {
        let steps = replay(["- oats ", "80 g\n", "- ban", "ana\n", "- milk\n", "\n"])
        #expect(
            steps == [
                "",
                "",
                "- oats 80 g\n",
                "- oats 80 g\n",
                "- oats 80 g\n- banana\n",
                "- oats 80 g\n- banana\n- milk\n\n",
            ])
    }

    @Test func treatsNumberedItemsAndWrappedItemLinesTheSameWay() {
        #expect(stable("1. Eat\n   slowly\n2. Drink") == "1. Eat\n   slowly\n")
        #expect(stable("Intro\n1) one\n2) two\n") == "Intro\n1) one\n")
    }

    @Test func publishesAHeadingOrRuleAsSoonAsItsLineIsComplete() {
        #expect(stable("## Today\nYou ate") == "## Today\n")
        #expect(stable("## Tod") == "")
        #expect(stable("Intro\n---\nMore") == "Intro\n---\n")
    }

    @Test func releasesAnUnusuallyLongParagraphAnywayAtALineOrWord() {
        let long = String(repeating: "word ", count: 30) + "and"
        #expect(stable(long, maxPending: 40) == String(repeating: "word ", count: 30))
        let lines = String(repeating: "a line of text\n", count: 5) + "tail"
        #expect(stable(lines, maxPending: 40) == String(repeating: "a line of text\n", count: 5))
        // Short of the limit, it waits.
        #expect(stable(long) == "")
    }

    @Test func neverShrinksAsTextArrivesWhateverTheChunking() {
        let reply =
            "Nice log!\n\n## Today\n- oats\n- banana\n\n```\ncode\n\n```\n" + String(repeating: "long ", count: 60)
            + "\n\nDone."
        let units = Array(reply.utf16)
        for size in [1, 2, 3, 7, 13] {
            var previous = ""
            var end = 0
            while end <= units.count {
                let text = String(decoding: units[0..<end], as: UTF16.self)
                let prefix = stable(text, maxPending: 50)
                #expect(text.hasPrefix(prefix))
                #expect(prefix.hasPrefix(previous))
                previous = prefix
                end += size
            }
        }
    }

    @Test func buffersLongOpenFencesAndRespectsTheirOpeningLength() {
        let open = "Before\n\n````js\n" + String(repeating: "code\n", count: 200) + "```\n"
        #expect(stable(open, maxPending: 40) == "Before\n\n")
        #expect(stable(open + "````\n", maxPending: 40) == open + "````\n")
    }

    @Test func countsUTF16LikeJavaScript() {
        // Emoji and CJK must not shift the cut.
        let text = "こんにちは 🐞!\n\nまだ"
        #expect(stable(text) == "こんにちは 🐞!\n\n")
        #expect(StableMarkdown.length(of: text) == "こんにちは 🐞!\n\n".utf16.count)
    }
}

@MainActor
@Suite
struct SmoothTextStateTests {
    let interval: Duration = .milliseconds(250)

    @Test func paragraphIsTheDefault() {
        #expect(SmoothTextState().granularity == .paragraph)
        #expect(SmoothTextGranularity.paragraph == .paragraph(interval: .milliseconds(400), maxPending: 600))
        // Passing a rate means the caller chose the typewriter.
        #expect(SmoothTextState(charsPerSecond: 200).granularity == .character(charsPerSecond: 200))
    }

    @Test func aFinishedMessageStartsFullyShown() {
        let smooth = SmoothTextState(text: "Done answer", startStreaming: false)
        #expect(smooth.visibleText == "Done answer")
        #expect(!smooth.isAnimating)
    }

    @Test func holdsBackTheOpenParagraphAndPublishesOnABlankLine() {
        let smooth = SmoothTextState(text: "", startStreaming: true, granularity: .paragraph(interval: interval))
        smooth.update(text: "First para", isStreaming: true)
        #expect(smooth.visibleText == "")
        smooth.update(text: "First paragraph.\n", isStreaming: true)
        #expect(smooth.visibleText == "")
        #expect(!smooth.isAnimating)
        // Nothing was published before: the first block shows at once.
        smooth.update(text: "First paragraph.\n\nSec", isStreaming: true)
        #expect(smooth.visibleText == "First paragraph.\n\n")
        #expect(!smooth.isAnimating)
    }

    @Test func startsWithTheCompletedBlocksOfAStreamingMessage() {
        let smooth = SmoothTextState(text: "One.\n\nTw", startStreaming: true)
        #expect(smooth.visibleText == "One.\n\n")
    }

    @Test func publishesAtMostOncePerIntervalAnchoredToTheLastPublish() async throws {
        let smooth = SmoothTextState(text: "", startStreaming: true, granularity: .paragraph(interval: interval))
        let firstPublish = ContinuousClock.now
        smooth.update(text: "One.\n\nTw", isStreaming: true)
        #expect(smooth.visibleText == "One.\n\n")

        smooth.update(text: "One.\n\nTwo.\n\nTh", isStreaming: true)
        #expect(smooth.visibleText == "One.\n\n")
        #expect(smooth.isAnimating)

        // A burst of deltas doesn't push the publish back, and the publish
        // takes the newest text.
        try await Task.sleep(for: .milliseconds(100))
        smooth.update(text: "One.\n\nTwo.\n\nThree.\n\nF", isStreaming: true)
        #expect(smooth.visibleText == "One.\n\n")

        try await waitUntil { smooth.visibleText != "One.\n\n" }
        let waited = ContinuousClock.now - firstPublish
        #expect(waited >= interval)
        #expect(waited < interval + .milliseconds(500))
        #expect(smooth.visibleText == "One.\n\nTwo.\n\nThree.\n\n")
        #expect(!smooth.isAnimating)
    }

    @Test func flushesEverythingWhenTheStreamEnds() {
        let smooth = SmoothTextState(text: "", startStreaming: true, granularity: .paragraph(interval: interval))
        smooth.update(text: "One.\n\nTw", isStreaming: true)
        smooth.update(text: "One.\n\nTwo.\n\nHalf a sent", isStreaming: true)
        #expect(smooth.isAnimating)
        smooth.update(text: "One.\n\nTwo.\n\nHalf a sentence", isStreaming: false)
        #expect(smooth.visibleText == "One.\n\nTwo.\n\nHalf a sentence")
        #expect(!smooth.isAnimating)
    }

    @Test func neverShowsTextAReplacedStreamNoLongerHas() {
        let smooth = SmoothTextState(text: "Old para.\n\n", startStreaming: true, granularity: .paragraph(interval: interval))
        #expect(smooth.visibleText == "Old para.\n\n")
        smooth.update(text: "New para.\n\nmore", isStreaming: true)
        #expect(smooth.visibleText == "New para.\n\n")
    }

    @Test func releasesALongParagraphPastMaxPending() {
        let smooth = SmoothTextState(
            text: "", startStreaming: true, granularity: .paragraph(interval: interval, maxPending: 20))
        smooth.update(text: "a long paragraph that keeps on going", isStreaming: true)
        #expect(smooth.visibleText == "a long paragraph that keeps on ")
    }

    @Test func characterModeStillTypesItOut() async throws {
        let smooth = SmoothTextState(text: "", startStreaming: true, granularity: .character(charsPerSecond: 600))
        smooth.update(text: "Hello\n\nworld", isStreaming: true)
        #expect(smooth.isAnimating)
        #expect(smooth.visibleText.count < "Hello\n\nworld".count)
        try await waitUntil { !smooth.isAnimating }
        #expect(smooth.visibleText == "Hello\n\nworld")
    }

    @Test func switchingGranularityKeepsWhatIsVisible() async throws {
        let smooth = SmoothTextState(text: "", startStreaming: true, granularity: .paragraph(interval: interval))
        smooth.update(text: "One.\n\nTwo is still", isStreaming: true)
        #expect(smooth.visibleText == "One.\n\n")
        smooth.granularity = .character(charsPerSecond: 600)
        #expect(smooth.visibleText == "One.\n\n")
        try await waitUntil { smooth.visibleText == "One.\n\nTwo is still" }
    }
}
