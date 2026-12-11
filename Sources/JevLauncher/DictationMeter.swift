import AVFoundation

/// The audio tap never waits for the display. Keep only a quarter second of levels.
final class DictationMeter: @unchecked Sendable {
    private struct Sample {
        var time: TimeInterval = -.infinity
        var level: Double = 0
        var duration: TimeInterval = 0
    }
    private let lock = NSLock()
    private var samples = Array(repeating: Sample(), count: 32)
    private var index = 0

    func record(_ buffer: AVAudioPCMBuffer, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        let stride = max(buffer.stride, 1)
        var energy: Float = 0
        for frame in 0..<Int(buffer.frameLength) {
            let value = channel[frame * stride]
            energy += value * value
        }
        // Speech loudness tracks average power, not isolated peaks or keyboard clicks.
        let power = Double(energy) / Double(buffer.frameLength)
        let level = min(1, max(0, (10 * log10(max(power, 1e-8)) + 52) / 38))
        // AVAudioEngine may batch several requested tap buffers into one callback.
        let duration = min(0.1, max(0.02, Double(buffer.frameLength) / buffer.format.sampleRate))
        guard lock.try() else { return }
        defer { lock.unlock() }
        if time - samples[index].time < 0.01 {
            samples[index].level = max(samples[index].level, level)
        } else {
            index = (index + 1) % samples.count
            samples[index] = Sample(time: time, level: level, duration: duration)
        }
    }

    /// Respond at the centre on the first frame. The edges follow within 110 ms.
    func columns(at time: TimeInterval) -> [Double] {
        var columns = Array(repeating: 0.0, count: 23)
        lock.withLock {
            for sample in samples where sample.level > 0 && time >= sample.time && time - sample.time < 0.32 {
                for distance in 0...11 {
                    let age = time - sample.time - Double(distance) * 0.01
                    let weight = age < 0 ? 1 + age / 0.045 : 1 - max(0, age - sample.duration) / 0.11
                    let level = max(columns[11 + distance], sample.level * weight)
                    columns[11 + distance] = level
                    columns[11 - distance] = level
                }
            }
        }
        return columns
    }
}
