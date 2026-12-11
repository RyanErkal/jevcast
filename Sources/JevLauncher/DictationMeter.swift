import AVFoundation

/// One per microphone start. Keep only recent levels, never the audio or a reference to a view.
final class DictationMeter: @unchecked Sendable {
    private struct Sample {
        var time: TimeInterval = -.infinity
        var level: Double = 0
    }
    private let lock = NSLock()
    private var samples = Array(repeating: Sample(), count: 40)
    private var index = 0

    func record(_ buffer: AVAudioPCMBuffer, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let stride = max(buffer.stride, 1)
        var peak: Float = 0
        for frame in Swift.stride(from: 0, to: Int(buffer.frameLength), by: 8) {
            peak = max(peak, abs(channel[frame * stride]))
        }
        let level = min(1, sqrt(max(0, Double(peak) - 0.003) * 3.5))
        // The tap must never wait for a drawing pass. Merge short buffers into the same 20 ms bin.
        guard lock.try() else { return }
        defer { lock.unlock() }
        if time - samples[index].time < 0.02 {
            samples[index].level = max(samples[index].level, level)
        } else {
            index = (index + 1) % samples.count
            samples[index] = Sample(time: time, level: level)
        }
    }

    /// New audio lights the centre immediately. Older peaks travel out to the two edges.
    func columns(at time: TimeInterval) -> [Double] {
        var columns = Array(repeating: 0.0, count: 23)
        lock.withLock {
            for sample in samples where sample.level > 0 && time - sample.time < 0.8 {
                for i in -11...11 {
                    let age = time - sample.time - Double(abs(i)) * 0.044 - Double(i) * 0.011
                    let weight = 1 - abs(age) / (age < 0 ? 0.06 : 0.18)
                    columns[i + 11] = max(columns[i + 11], sample.level * weight)
                }
            }
        }
        return columns
    }
}
