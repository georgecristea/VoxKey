import XCTest

@testable import VoxKey

final class SpeechTailTests: XCTestCase {
    private let rate = 48_000.0

    /// Deterministic noise at a given RMS-like amplitude.
    private func noise(_ seconds: Double, amplitude: Float) -> [Float] {
        var state: UInt32 = 12345
        return (0..<Int(seconds * rate)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 16) / 32768 - 1) * amplitude
        }
    }
    private func room(_ seconds: Double) -> [Float] { noise(seconds, amplitude: 0.002) }
    private func voice(_ seconds: Double) -> [Float] { noise(seconds, amplitude: 0.15) }

    func testStillSpeakingAtRelease() {
        XCTAssertFalse(SpeechTail.hasEnded(room(0.3) + voice(1.5), sampleRate: rate))
    }

    func testShortPauseBetweenWordsIsNotTheEnd() {
        XCTAssertFalse(SpeechTail.hasEnded(room(0.3) + voice(1.5) + room(0.1), sampleRate: rate))
    }

    func testQuietAfterSpeechIsTheEnd() {
        XCTAssertTrue(SpeechTail.hasEnded(room(0.3) + voice(1.5) + room(0.25), sampleRate: rate))
    }

    func testKeyClickDoesNotCountAsSpeech() {
        let click = room(0.1) + noise(0.02, amplitude: 0.3) + room(0.1)
        XCTAssertTrue(SpeechTail.hasEnded(room(0.3) + voice(1.5) + room(0.05) + click, sampleRate: rate))
    }

    func testNoisyRoom() {
        let hum = noise(0.4, amplitude: 0.02)
        XCTAssertFalse(SpeechTail.hasEnded(hum + voice(1.5), sampleRate: rate))
        XCTAssertTrue(SpeechTail.hasEnded(hum + voice(1.5) + hum, sampleRate: rate))
    }

    func testDigitalSilenceAtTheStartDoesNotSkewTheRoomLevel() {
        let silent = [Float](repeating: 0, count: Int(rate))
        XCTAssertTrue(SpeechTail.hasEnded(silent + voice(1.5) + room(0.4), sampleRate: rate))
    }

    func testResamplingKeepsTheWholeRecording() {
        for rate in [16_000.0, 24_000, 44_100, 48_000] {
            let samples = (0..<Int(rate * 1.5)).map { sin(Float($0) * 2 * .pi * 440 / Float(rate)) * 0.5 }
            let out = Resampler(sampleRate: rate)?.convert(samples, isLast: true) ?? []
            XCTAssertEqual(Double(out.count), 24_000, accuracy: 32, "\(rate)")
            // Still loud in the last 10 ms: the resampler's own delay must not eat the ending.
            XCTAssertGreaterThan(out.suffix(160).map { abs($0) }.max() ?? 0, 0.4, "\(rate)")
        }
    }
}
