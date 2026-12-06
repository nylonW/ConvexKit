import Foundation
import Observation

/// How ``SmoothTextState`` and ``SmoothText`` reveal streaming text.
public enum SmoothTextGranularity: Hashable, Sendable {
    /// Shows completed Markdown blocks whole and holds back the block still
    /// being written (see ``StableMarkdown``). New blocks are published at
    /// most once per `interval`; everything left is shown the moment the
    /// stream ends. No per-frame work.
    ///
    /// - Parameters:
    ///   - interval: The shortest time between two publishes (default 400 ms).
    ///   - maxPending: How many characters may be held back before a long
    ///     paragraph is released at a line or word boundary (default 600).
    case paragraph(interval: Duration = .milliseconds(400), maxPending: Int = StableMarkdown.defaultMaxPending)

    /// A typewriter: reveals characters at a steady rate on 60/120 Hz
    /// displays, speeding up when it falls far behind (equivalent to
    /// `@convex-dev/agent/react`'s `useSmoothText`).
    ///
    /// - Parameter charsPerSecond: Baseline reveal speed (default 120).
    case character(charsPerSecond: Double = 120)

    /// Paragraph reveal with the default interval and limit. The default.
    public static var paragraph: SmoothTextGranularity { .paragraph() }

    /// Character reveal at the default rate.
    public static var character: SmoothTextGranularity { .character() }
}

/// Reveals streaming text smoothly.
///
/// By default (``SmoothTextGranularity/paragraph``) it shows completed
/// Markdown blocks whole, at most every 400 ms, holds back the block still
/// being written, and shows everything the moment the stream ends. With
/// ``SmoothTextGranularity/character`` it is a typewriter, like
/// `@convex-dev/agent/react`'s `useSmoothText`.
///
/// Text that has already finished streaming is shown fully, with no reveal.
@MainActor
@Observable
public final class SmoothTextState {
    /// The portion of text currently revealed to the UI.
    public private(set) var visibleText: String

    /// Whether a reveal is under way: characters being typed (character
    /// mode) or a completed block waiting for its publish (paragraph mode).
    public private(set) var isAnimating: Bool = false

    /// How text is revealed. Changing it keeps what is already visible.
    public var granularity: SmoothTextGranularity {
        didSet {
            guard granularity != oldValue else { return }
            cancelWork()
            published = visibleText
            lastPublishedAt = visibleText.isEmpty ? nil : .now
            visibleCount = visibleText.count
            reveal()
        }
    }

    /// Target character reveal rate in character mode.
    @available(*, deprecated, message: "Use granularity = .character(charsPerSecond:)")
    public var charsPerSecond: Double {
        get {
            if case .character(let rate) = granularity { return rate }
            return 120
        }
        set { granularity = .character(charsPerSecond: newValue) }
    }

    @ObservationIgnored private var targetText: String
    @ObservationIgnored private var isStreaming: Bool
    // Character mode.
    @ObservationIgnored private var visibleCount: Int
    @ObservationIgnored private var animationTask: Task<Void, Never>?
    @ObservationIgnored private var lastTick: ContinuousClock.Instant?
    // Paragraph mode.
    @ObservationIgnored private var published: String
    @ObservationIgnored private var lastPublishedAt: ContinuousClock.Instant?
    @ObservationIgnored private var publishTask: Task<Void, Never>?

    /// Creates a smooth-text controller.
    ///
    /// - Parameters:
    ///   - text: Initial text.
    ///   - startStreaming: When `false`, starts with `text` fully visible (no
    ///     reveal on already-completed messages).
    ///   - granularity: How text is revealed (default: paragraph by paragraph).
    public init(
        text: String = "",
        startStreaming: Bool = false,
        granularity: SmoothTextGranularity = .paragraph
    ) {
        self.granularity = granularity
        targetText = text
        isStreaming = startStreaming
        if startStreaming {
            if case .paragraph(_, let maxPending) = granularity {
                published = StableMarkdown.prefix(of: text, maxPending: maxPending)
                lastPublishedAt = published.isEmpty ? nil : .now
                visibleText = published
                visibleCount = published.count
            } else {
                published = ""
                visibleText = ""
                visibleCount = 0
                if !text.isEmpty { startLoop() }
            }
        } else {
            published = text
            visibleText = text
            visibleCount = text.count
        }
    }

    /// Creates a typewriter controller that reveals characters at
    /// `charsPerSecond`.
    ///
    /// - Parameters:
    ///   - text: Initial text.
    ///   - startStreaming: When `false`, starts with `text` fully visible.
    ///   - charsPerSecond: Baseline reveal speed in characters per second.
    public convenience init(text: String = "", startStreaming: Bool = false, charsPerSecond: Double) {
        self.init(text: text, startStreaming: startStreaming, granularity: .character(charsPerSecond: charsPerSecond))
    }

    deinit {
        animationTask?.cancel()
        publishTask?.cancel()
    }

    /// Updates the target text as new deltas arrive.
    ///
    /// - Parameters:
    ///   - newText: Latest accumulated text.
    ///   - isStreaming: When `false`, immediately reveals the full `newText`.
    public func update(text newText: String, isStreaming: Bool = true) {
        let replaced = !newText.hasPrefix(visibleText)
        targetText = newText
        self.isStreaming = isStreaming
        guard isStreaming else {
            snapToTarget()
            return
        }
        if replaced, case .character = granularity {
            // The text no longer shares the visible prefix: restart cleanly.
            visibleText = ""
            visibleCount = 0
        }
        reveal()
    }

    /// Immediately reveals all remaining text.
    public func snapToTarget() {
        cancelWork()
        published = targetText
        lastPublishedAt = .now
        visibleText = targetText
        visibleCount = targetText.count
        isAnimating = false
    }

    private func cancelWork() {
        animationTask?.cancel()
        animationTask = nil
        lastTick = nil
        publishTask?.cancel()
        publishTask = nil
    }

    private func reveal() {
        guard isStreaming else {
            snapToTarget()
            return
        }
        switch granularity {
        case .paragraph(let interval, let maxPending):
            revealParagraphs(interval: interval, maxPending: maxPending)
        case .character:
            if visibleCount < targetText.count {
                startLoop()
            } else if visibleText != targetText {
                snapToTarget()
            }
        }
    }

    // MARK: Paragraph mode (port of the RN `useParagraphStream` hook)

    private func revealParagraphs(interval: Duration, maxPending: Int) {
        let target = StableMarkdown.prefix(of: targetText, maxPending: maxPending)
        if target != published, publishTask == nil {
            let now = ContinuousClock.now
            // Anchored to the last publish, so a burst of deltas cannot push it back.
            let due = lastPublishedAt.map { $0 + interval } ?? now
            if due <= now {
                published = target
                lastPublishedAt = now
            } else {
                isAnimating = true
                publishTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(until: due, clock: .continuous)
                    guard !Task.isCancelled, let self else { return }
                    self.publishTask = nil
                    self.isAnimating = false
                    self.published = StableMarkdown.prefix(of: self.targetText, maxPending: maxPending)
                    self.lastPublishedAt = .now
                    self.showPublished(target: self.published)
                }
            }
        }
        showPublished(target: target)
    }

    private func showPublished(target: String) {
        // The text was replaced rather than extended: never show text it no longer has.
        let visible = targetText.hasPrefix(published) ? published : target
        if visible != visibleText {
            visibleText = visible
            visibleCount = visible.count
        }
    }

    // MARK: Character mode (port of `useSmoothText`)

    private func startLoop() {
        guard animationTask == nil else { return }
        isAnimating = true
        lastTick = .now
        animationTask = Task { @MainActor [weak self] in
            // 120 Hz frame step (~8.3 ms) adapts cleanly to both 60 Hz and 120 Hz displays.
            let frameInterval: Duration = .nanoseconds(8_333_333)
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: frameInterval)
                guard !Task.isCancelled else { break }
                self.step()
                if !self.isAnimating {
                    break
                }
            }
        }
    }

    private func step() {
        guard case .character(let charsPerSecond) = granularity else { return }
        let total = targetText.count
        guard visibleCount < total else {
            snapToTarget()
            return
        }

        let now = ContinuousClock.now
        let elapsedSeconds: Double
        if let lastTick {
            let duration = now - lastTick
            elapsedSeconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        } else {
            elapsedSeconds = 1.0 / 60.0
        }
        lastTick = now

        let backlog = total - visibleCount
        // Dynamically accelerate slightly if the backlog grows large so display
        // stays responsive behind fast token streams.
        let effectiveRate = max(charsPerSecond, 1, Double(backlog) * 4.0)
        let advance = max(1, Int((effectiveRate * elapsedSeconds).rounded(.up)))
        visibleCount = min(total, visibleCount + advance)
        let endIndex = targetText.index(targetText.startIndex, offsetBy: visibleCount)
        visibleText = String(targetText[..<endIndex])

        if visibleCount >= total {
            animationTask = nil
            lastTick = nil
            isAnimating = false
        }
    }
}

#if canImport(SwiftUI)
import SwiftUI

/// Renders streaming text smoothly on 60/120 Hz displays.
///
/// By default it reveals the text paragraph by paragraph: completed Markdown
/// blocks appear whole and fade in, the block still being written is held
/// back, and everything left is shown the moment `isStreaming` turns `false`.
/// Pass `charsPerSecond:` (or `granularity: .character`) for a typewriter.
///
/// The text is shown verbatim in a single `Text`. To render Markdown yourself,
/// drive your view from ``SmoothTextState/visibleText``.
public struct SmoothText: View {
    private let text: String
    private let isStreaming: Bool
    private let granularity: SmoothTextGranularity
    @State private var state: SmoothTextState
    /// Where the block that is fading in starts, in UTF-16 code units.
    @State private var fadeStart: Int
    /// Counts publishes; animating it fades the newest block in.
    @State private var fadeGeneration: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Creates a view that reveals `text` as it streams.
    ///
    /// - Parameters:
    ///   - text: The latest accumulated text.
    ///   - isStreaming: Whether more text may still arrive. A view created
    ///     with `false` shows `text` fully, with no reveal.
    ///   - granularity: How text is revealed (default: paragraph by paragraph).
    public init(_ text: String, isStreaming: Bool = true, granularity: SmoothTextGranularity = .paragraph) {
        self.text = text
        self.isStreaming = isStreaming
        self.granularity = granularity
        let state = SmoothTextState(text: text, startStreaming: isStreaming, granularity: granularity)
        _state = State(initialValue: state)
        _fadeStart = State(initialValue: state.visibleText.utf16.count)
    }

    /// Creates a typewriter view that reveals `text` at `charsPerSecond`.
    public init(_ text: String, isStreaming: Bool = true, charsPerSecond: Double) {
        self.init(text, isStreaming: isStreaming, granularity: .character(charsPerSecond: charsPerSecond))
    }

    public var body: some View {
        FadingTailText(
            text: state.visibleText,
            fadeStart: fadeStart,
            generation: fadeGeneration,
            animatedGeneration: fadeGeneration
        )
        .onChange(of: text) { _, newValue in
            state.update(text: newValue, isStreaming: isStreaming)
        }
        .onChange(of: isStreaming) { _, streaming in
            state.update(text: text, isStreaming: streaming)
        }
        .onChange(of: granularity) { _, newValue in
            state.granularity = newValue
        }
        .onChange(of: state.visibleText) { oldValue, newValue in
            guard case .paragraph = state.granularity, !reduceMotion,
                newValue.hasPrefix(oldValue), newValue != oldValue
            else {
                fadeStart = newValue.utf16.count
                return
            }
            fadeStart = oldValue.utf16.count
            withAnimation(.easeOut(duration: 0.25)) {
                fadeGeneration += 1
            }
        }
    }
}

/// One `Text` whose tail (from `fadeStart`) fades in as `animatedGeneration`
/// catches up with `generation`. Only re-evaluated per frame while the fade runs.
private struct FadingTailText: View, Animatable {
    let text: String
    let fadeStart: Int
    let generation: Double
    var animatedGeneration: Double

    nonisolated var animatableData: Double {
        get { animatedGeneration }
        set { animatedGeneration = newValue }
    }

    var body: some View {
        let opacity = min(1, max(0, 1 - (generation - animatedGeneration)))
        let utf16 = text.utf16
        let split = utf16.index(utf16.startIndex, offsetBy: min(max(0, fadeStart), utf16.count))
        // Always the same structure, so the view keeps its identity when a fade ends.
        let head = Text(verbatim: String(text[..<split]))
        let tail = Text(verbatim: String(text[split...])).foregroundStyle(.foreground.opacity(opacity))
        return Text("\(head)\(tail)")
    }
}
#endif
