import Foundation
import Observation

/// Smoothly reveals streaming text at a steady rate for 60/120 Hz UIs
/// (equivalent to `@convex-dev/agent/react`'s `useSmoothText`).
@MainActor
@Observable
public final class SmoothTextState {
    /// The portion of text currently revealed to the UI.
    public private(set) var visibleText: String

    /// Whether characters are still being animated toward ``targetText``.
    public private(set) var isAnimating: Bool = false

    /// Target character reveal rate when catching up smoothly.
    public var charsPerSecond: Double

    @ObservationIgnored private var targetText: String
    @ObservationIgnored private var visibleCount: Int
    @ObservationIgnored private var animationTask: Task<Void, Never>?
    @ObservationIgnored private var lastTick: ContinuousClock.Instant?

    /// Creates a smooth-text controller.
    ///
    /// - Parameters:
    ///   - text: Initial text.
    ///   - startStreaming: When `false`, starts with `text` fully visible (no animation on already-completed messages).
    ///   - charsPerSecond: Baseline reveal speed in characters per second (default 120).
    public init(text: String = "", startStreaming: Bool = false, charsPerSecond: Double = 120) {
        self.charsPerSecond = max(1, charsPerSecond)
        self.targetText = text
        if startStreaming {
            self.visibleText = ""
            self.visibleCount = 0
            if !text.isEmpty {
                startLoop()
            }
        } else {
            self.visibleText = text
            self.visibleCount = text.count
        }
    }

    deinit {
        animationTask?.cancel()
    }

    /// Updates the target text as new deltas arrive.
    ///
    /// - Parameters:
    ///   - newText: Latest accumulated text.
    ///   - isStreaming: When `false`, immediately reveals the full `newText` if animation is no longer needed or lets it finish quickly.
    public func update(text newText: String, isStreaming: Bool = true) {
        guard newText != targetText else {
            if !isStreaming && visibleCount < targetText.count {
                snapToTarget()
            }
            return
        }

        // If the text was replaced with something that no longer shares the
        // currently visible prefix, reset cleanly.
        if !newText.hasPrefix(visibleText) {
            targetText = newText
            if isStreaming {
                visibleText = ""
                visibleCount = 0
                startLoop()
            } else {
                snapToTarget()
            }
            return
        }

        targetText = newText
        if !isStreaming {
            snapToTarget()
        } else if visibleCount < targetText.count {
            startLoop()
        }
    }

    /// Immediately reveals all remaining characters.
    public func snapToTarget() {
        animationTask?.cancel()
        animationTask = nil
        lastTick = nil
        visibleText = targetText
        visibleCount = targetText.count
        isAnimating = false
    }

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
        let effectiveRate = max(charsPerSecond, Double(backlog) * 4.0)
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

/// Renders streaming text with smooth character reveal on 60/120 Hz displays.
public struct SmoothText: View {
    private let text: String
    private let isStreaming: Bool
    private let charsPerSecond: Double
    @State private var state: SmoothTextState

    public init(_ text: String, isStreaming: Bool = true, charsPerSecond: Double = 120) {
        self.text = text
        self.isStreaming = isStreaming
        self.charsPerSecond = charsPerSecond
        _state = State(initialValue: SmoothTextState(
            text: text,
            startStreaming: isStreaming,
            charsPerSecond: charsPerSecond
        ))
    }

    public var body: some View {
        Text(state.visibleText)
            .onChange(of: text) { _, newValue in
                state.charsPerSecond = charsPerSecond
                state.update(text: newValue, isStreaming: isStreaming)
            }
            .onChange(of: isStreaming) { _, streaming in
                state.update(text: text, isStreaming: streaming)
            }
    }
}
#endif
