import AVFoundation
import XCTest
@testable import JevLauncher

final class DictationPillTests: XCTestCase {
    func testVoiceDrivesBothSidesTogetherAndFallsQuietPromptly() throws {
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
        let click = meter.columns(at: 1.1)[11]
        samples.update(repeating: 0.07, count: 1024)
        meter.record(buffer, at: 1.2)
        let onset = meter.columns(at: 1.2)
        XCTAssertGreaterThan(onset[11], click + 0.3, "A single click should not overpower speech")
        XCTAssertLessThan(onset[11], 1)
        XCTAssertEqual(onset, Array(onset.reversed()))
        XCTAssertGreaterThan(onset[11], onset[0])
        XCTAssertGreaterThan(meter.columns(at: 1.31)[0], 0.6)
        XCTAssertTrue(meter.columns(at: 1.46).allSatisfy { $0 == 0 })
    }

    func testLargeDeviceBuffersDoNotCausePulsingBetweenCallbacks() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: 0.06, count: 4800)
        let meter = DictationMeter()
        meter.record(buffer, at: 1)
        XCTAssertEqual(meter.columns(at: 1)[11], meter.columns(at: 1.099)[11])
    }

    func testClosingWaitsForBothDeliveryAndGathering() {
        var fast = DictationPillPlayback(phase: .processing, since: 10)
        let duration = fast.complete(at: 10.01)
        XCTAssertEqual(fast.frame(at: 10.02).phase, .processing)
        XCTAssertEqual(fast.frame(at: 10.3).phase, .completed)
        XCTAssertLessThan(duration, 0.28)
        var slow = DictationPillPlayback(phase: .processing, since: 20)
        XCTAssertEqual(slow.frame(at: 29).phase, .processing)
        let closing = slow.complete(at: 30)
        XCTAssertEqual(slow.frame(at: 30).phase, .completed)
        XCTAssertLessThan(closing, 0.16, "Finish fading within the paste verification window")
    }
}
