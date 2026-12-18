import FluidAudio
import Foundation
import OSLog

/// Captures one dictation at a time. The microphone opens first and nothing waits in front of it;
/// FluidAudio's low-latency Parakeet EOU model follows along for the live preview, and the whole
/// recording goes to the selected model for the accurate final pass on release. The EOU model is
/// loaded once and reused across dictations.
@MainActor
final class DictationStreamer {
    /// How long after release to wait for the speaker to finish, at most.
    private static let maxTail = 0.8
    /// The least audio, in seconds, handed to the live preview model at a time.
    private static let previewFeed = 0.02

    private var manager: StreamingEouAsrManager?
    private var loadedChunkSize: StreamingChunkSize?
    private var microphone: MicrophoneCapture?
    private var pressed = ContinuousClock.now
    private var hasPreviewText = false
    private var previewTask: Task<Void, Never>?
    /// Changes whenever a wait for the last words is over or called off.
    private var tailID = 0
    private var isCapturingTail = false
    private let log = Logger(subsystem: "com.georgecristea.VoxKey", category: "capture")

    static func chunkSize(forMs milliseconds: Int) -> StreamingChunkSize {
        switch milliseconds {
        case 160: return .ms160
        case 1280: return .ms1280
        default: return .ms320
        }
    }

    /// Ensures the EOU streaming model for the requested latency is downloaded + loaded.
    /// Idempotent — returns immediately if already loaded for that chunk size.
    func prepare(chunkSizeMs: Int, modelsRoot: URL) async throws {
        let chunkSize = Self.chunkSize(forMs: chunkSizeMs)
        if manager != nil, loadedChunkSize == chunkSize { return }
        let newManager = StreamingEouAsrManager(chunkSize: chunkSize)
        try await newManager.loadModels(to: modelsRoot)
        manager = newManager
        loadedChunkSize = chunkSize
    }

    /// Input level right now, 0...1.
    var level: Double { microphone.map { Self.level($0.latest(seconds: 0.05)) } ?? 0 }

    /// Opens the microphone and returns at once; audio is kept from its first sample.
    func start(completion: @escaping @MainActor (Error?) -> Void) {
        cancel()
        let pressed = ContinuousClock.now
        self.pressed = pressed
        hasPreviewText = false
        let microphone = MicrophoneCapture()
        self.microphone = microphone
        microphone.start { [weak self, log] error in
            log.info("Microphone live \(pressed.duration(to: .now).formatted(.units(allowed: [.milliseconds])), privacy: .public) after the press")
            Task { @MainActor in
                if self?.microphone === microphone { completion(error) }
            }
        }
    }

    /// Feeds the recording so far, then the rest as it arrives, to the live preview model.
    /// Without that model (Intel) there is no preview.
    func startPreview(onPartial: @escaping @MainActor (String) -> Void) {
        guard let manager, let microphone else { return }
        let previous = previewTask
        previous?.cancel()
        previewTask = Task { [weak self] in
            await previous?.value  // one dictation at a time in the shared model
            await manager.reset()
            await manager.setPartialTranscriptCallback { text in
                Task { @MainActor in
                    // A late partial must not show up in the next dictation.
                    guard let self, self.microphone === microphone else { return }
                    if !self.hasPreviewText {
                        self.hasPreviewText = true
                        let spoken = Self.speechStart(microphone.samples(), sampleRate: microphone.sampleRate)
                            .map { "\(Int((microphone.duration - $0) * 1000)) ms" } ?? "unknown"
                        self.log.info(
                            "First preview words \(self.pressed.duration(to: .now).formatted(.units(allowed: [.milliseconds])), privacy: .public) after the press, \(spoken, privacy: .public) after speech began")
                    }
                    onPartial(text)
                }
            }
            var read = 0
            var resampler: Resampler?
            var feeds = 0
            var waited = 0.0
            var longestWait = 0.0
            while !Task.isCancelled {
                let chunk = microphone.samples(from: read)
                let rate = microphone.sampleRate
                // Audio waiting here is preview delay, so it goes to the model in small pieces.
                guard Double(chunk.count) >= rate * Self.previewFeed else {
                    try? await Task.sleep(for: .milliseconds(10))
                    continue
                }
                read += chunk.count
                let wait = Double(chunk.count) / rate * 1000
                feeds += 1
                waited += wait
                longestWait = max(longestWait, wait)
                if resampler == nil { resampler = Resampler(sampleRate: rate) }
                if let buffer = resampler?.buffer(chunk) { _ = try? await manager.process(audioBuffer: buffer) }
            }
            guard feeds > 0 else { return }
            self?.log.info(
                "Preview got audio \(feeds) times, \(Int(waited / Double(feeds))) ms old on average, \(Int(longestWait)) ms at most")
        }
    }

    /// After release: keeps recording until the last word is out. False when the key was pressed
    /// again meanwhile (see `resume`) and the dictation goes on.
    func captureTail() async -> Bool {
        // A quick tap has no last word to wait for.
        guard let microphone, microphone.duration >= 0.3 else { return true }
        tailID += 1
        let id = tailID
        isCapturingTail = true
        let released = ContinuousClock.now
        repeat {
            try? await Task.sleep(for: .milliseconds(30))
            guard id == tailID else { return false }
            if SpeechTail.hasEnded(microphone.latest(seconds: 10), sampleRate: microphone.sampleRate) { break }
        } while released.duration(to: .now) < .seconds(Self.maxTail)
        isCapturingTail = false
        log.info("Recording ended \(released.duration(to: .now).formatted(.units(allowed: [.milliseconds])), privacy: .public) after release")
        return true
    }

    /// The key is down again before the last words were in: carry on with the same dictation.
    func resume() -> Bool {
        guard isCapturingTail else { return false }
        isCapturingTail = false
        tailID += 1
        return true
    }

    /// Stops capture and returns the recording as 16 kHz mono for the accurate final pass.
    func finish() async -> [Float] {
        guard let microphone else { return [] }
        microphone.stop()
        previewTask?.cancel()
        self.microphone = nil  // nothing keeps the recording after this
        let samples = microphone.samples()
        let rate = microphone.sampleRate
        return await Task.detached(priority: .userInitiated) {
            Resampler(sampleRate: rate)?.convert(samples, isLast: true) ?? []
        }.value
    }

    func cancel() {
        microphone?.stop()
        microphone = nil
        previewTask?.cancel()
        isCapturingTail = false
        tailID += 1
    }

    /// Where speech begins in a recording, in seconds: the first 60 ms that are clearly louder
    /// than the room. For the timing log only.
    private static func speechStart(_ samples: [Float], sampleRate: Double) -> Double? {
        let size = Int(sampleRate * 0.02)
        guard size > 0, samples.count >= size * 10 else { return nil }
        let levels = stride(from: 0, to: samples.count - size + 1, by: size).map { start -> Float in
            var sum: Float = 0
            for i in start..<(start + size) { sum += samples[i] * samples[i] }
            return 10 * log10(max(sum / Float(size), 1e-10))
        }
        let heard = levels.filter { $0 > -99 }.sorted()
        guard !heard.isEmpty else { return nil }
        let room = heard[heard.count / 10]
        let voice = heard[heard.count * 95 / 100]
        guard voice - room > 10 else { return nil }
        let threshold = room + (voice - room) * 0.35
        guard let first = levels.indices.dropLast(2).first(where: { i in (i..<(i + 3)).allSatisfy { levels[$0] > threshold } })
        else { return nil }
        return Double(first * size) / sampleRate
    }

    private static func level(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = (max(-55, min(0, db)) + 55) / 55
        return Double(pow(normalized, 1.5))
    }
}
