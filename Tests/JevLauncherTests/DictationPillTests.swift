import AVFoundation
import XCTest
@testable import JevLauncher

final class DictationPillTests: XCTestCase {
    func testMicrophonePeakLightsCentreThenMovesOutAndDecaysWithoutTranscription() throws {
        let meter = DictationMeter()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.update(repeating: 0, count: 1024)
        meter.record(buffer, at: 1)
        XCTAssertTrue(meter.columns(at: 1).allSatisfy { $0 == 0 })

        samples[256] = -0.3
        meter.record(buffer, at: 1.1)
        let onset = meter.columns(at: 1.1)
        XCTAssertEqual(onset[onset.count / 2], 1, accuracy: 0.001)
        XCTAssertEqual(onset.first, 0)
        XCTAssertEqual(onset.last, 0)
        let trail = meter.columns(at: 1.5)
        XCTAssertEqual(trail[trail.count / 2], 0)
        XCTAssertTrue(trail.contains { $0 > 0.5 })
        XCTAssertTrue(meter.columns(at: 2).allSatisfy { $0 == 0 })
    }

    func testClosingWaitsForBothDeliveryAndGathering() {
        var fast = DictationPillPlayback(phase: .processing, since: 10)
        let duration = fast.complete(at: 10.01)
        XCTAssertEqual(fast.frame(at: 10.02).phase, .processing)
        XCTAssertEqual(fast.frame(at: 10.3).phase, .completed)
        XCTAssertLessThan(duration, 1)
        var slow = DictationPillPlayback(phase: .processing, since: 20)
        XCTAssertEqual(slow.frame(at: 29).phase, .processing)
        let closing = slow.complete(at: 30)
        XCTAssertEqual(slow.frame(at: 30).phase, .completed)
        XCTAssertLessThan(closing, duration)
    }
}
