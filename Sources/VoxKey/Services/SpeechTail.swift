import Foundation

/// Decides whether the speaker has finished. People let go of the key while still saying the last
/// word, so capture goes on after release until this says the speech has ended. Pure arithmetic.
enum SpeechTail {
    /// A pause this long is the end; shorter ones occur inside and between words.
    private static let quiet = 0.2
    private static let frame = 0.02

    /// Judges the end of `samples` against the room and voice levels heard in the same recording.
    static func hasEnded(_ samples: [Float], sampleRate: Double) -> Bool {
        let size = Int(sampleRate * frame)
        let quietFrames = Int((quiet / frame).rounded())
        guard size > 0, samples.count >= size * quietFrames else { return false }

        // Frames counted back from the newest sample, newest first.
        let levels = stride(from: samples.count, to: size - 1, by: -size).map { end -> Float in
            var sum: Float = 0
            for i in (end - size)..<end { sum += samples[i] * samples[i] }
            return 10 * log10(max(sum / Float(size), 1e-10))
        }
        // Digital silence (a Bluetooth mic waking up) says nothing about the room.
        let heard = levels.filter { $0 > -99 }.sorted()
        guard !heard.isEmpty else { return true }
        let room = heard[heard.count / 10]
        let voice = heard[heard.count * 95 / 100]
        // No contrast: non-stop speech or a loud room. Keep listening rather than cut a word.
        guard voice - room > 10 else { return false }

        let threshold = room + (voice - room) * 0.35
        // Two loud frames are allowed: the key coming up is a click the microphone hears.
        return levels.prefix(quietFrames).filter { $0 > threshold }.count <= 2
    }
}
