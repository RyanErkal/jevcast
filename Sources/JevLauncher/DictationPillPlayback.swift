import SwiftUI

/// Time runs independently of delivery. A very fast paste can finish while the pixels are still gathering.
struct DictationPillPlayback {
    let phase: DictationPill.Phase
    let since: TimeInterval
    var meter: DictationMeter?
    var closingAt: TimeInterval?

    mutating func complete(at now: TimeInterval) -> TimeInterval {
        let start = max(now, since + DictationPill.gatherDuration)
        closingAt = start
        return start - now + DictationPill.closeDuration
    }

    func frame(at now: TimeInterval, reducedMotion: Bool = false) -> DictationPill {
        if let closingAt, now >= closingAt {
            return DictationPill(phase: .completed, elapsed: now - closingAt, reducedMotion: reducedMotion)
        }
        let elapsed = now - since
        // Freeze the last voice shape as it folds in. Stop sampling entirely once the star is visible.
        let waveTime = phase == .processing ? since : now
        let showsWave = phase == .recording || (phase == .processing && elapsed < DictationPill.gatherDuration)
        let levels = showsWave ? meter?.columns(at: waveTime) ?? [] : []
        return DictationPill(phase: phase, elapsed: elapsed, levels: levels, waveTime: waveTime, reducedMotion: reducedMotion)
    }
}

struct LiveDictationPill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let playback: DictationPillPlayback?

    var body: some View {
        Group {
            if let playback {
                TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : 1 / 60)) { _ in
                    playback.frame(at: ProcessInfo.processInfo.systemUptime, reducedMotion: reduceMotion)
                }
            }
        }
        .frame(width: DictationPill.size.width, height: DictationPill.size.height)
    }
}
