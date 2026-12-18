import AVFoundation

/// Converts mono audio to the 16 kHz the speech models expect. Keeps its state between calls, so
/// consecutive chunks join without a seam.
final class Resampler {
    static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init?(sampleRate: Double) {
        guard
            let input = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: input, to: Self.format)
        else { return nil }
        inputFormat = input
        self.converter = converter
    }

    func buffer(_ samples: [Float], isLast: Bool = false) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
            let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let output = AVAudioPCMBuffer(
                pcmFormat: Self.format,
                frameCapacity: AVAudioFrameCount(Double(samples.count) * 16_000 / inputFormat.sampleRate) + 1024)
        else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                // Ending the stream flushes the last samples out of the filter.
                inputStatus.pointee = isLast ? .endOfStream : .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    func convert(_ samples: [Float], isLast: Bool) -> [Float] {
        guard let output = buffer(samples, isLast: isLast), let channel = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }
}
