import AVFoundation
import CoreAudio

/// Records the default input device into memory, for one dictation.
///
/// Talks to Core Audio directly because AVAudioEngine loses words at both ends: building one takes
/// about 90 ms more before the first sample, and its input arrives in 100 ms blocks (whatever size
/// is asked for), the last of which is dropped on stop. Here blocks are about 10 ms.
final class MicrophoneCapture: @unchecked Sendable {
    /// Starting and stopping block for tens of milliseconds; serial, so a stop can't overtake a start.
    private let controlQueue = DispatchQueue(label: "com.georgecristea.VoxKey.microphone", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.georgecristea.VoxKey.microphone.audio", qos: .userInteractive)

    // Only touched on controlQueue.
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    // Guarded by lock.
    private let lock = NSLock()
    private var samples: [Float] = []
    private var rate: Double = 48_000

    /// Returns at once. `completion` runs on a background queue when the microphone is live or failed.
    func start(completion: @escaping @Sendable (Error?) -> Void) {
        controlQueue.async {
            do {
                try self.open()
                completion(nil)
            } catch {
                self.close()
                completion(error)
            }
        }
    }

    func stop() {
        controlQueue.async { self.close() }
    }

    var sampleRate: Double { lock.withLock { rate } }
    /// Length of the recording so far, in seconds.
    var duration: Double { lock.withLock { Double(samples.count) / rate } }

    func samples(from start: Int = 0) -> [Float] {
        lock.withLock { start < samples.count ? Array(samples[start...]) : [] }
    }

    func latest(seconds: Double) -> [Float] {
        lock.withLock { Array(samples.suffix(Int(seconds * rate))) }
    }

    // MARK: Core Audio (controlQueue)

    private func open() throws {
        device = try Self.read(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice,
            initial: AudioDeviceID(kAudioObjectUnknown))
        guard device != kAudioObjectUnknown else {
            throw VoxKeyError.transcriberUnavailable("No microphone found.")
        }
        // Room for five minutes, so growing the array doesn't stall the audio queue.
        lock.withLock { samples.reserveCapacity(5 * 60 * 48_000) }

        try Self.check(
            AudioDeviceCreateIOProcIDWithBlock(&procID, device, audioQueue) { [weak self] _, input, _, _, _ in
                self?.append(input)
            })
        try Self.check(AudioDeviceStart(device, procID))
        // Read once running: a Bluetooth headset may change its rate as its microphone opens.
        let format = try Self.read(
            device, kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput,
            initial: AudioStreamBasicDescription())
        if format.mSampleRate > 0 { lock.withLock { rate = format.mSampleRate } }
    }

    private func close() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// Keeps the first channel; Core Audio hands out interleaved 32-bit floats.
    private func append(_ input: UnsafePointer<AudioBufferList>) {
        let buffer = input.pointee.mBuffers
        let channels = Int(buffer.mNumberChannels)
        guard input.pointee.mNumberBuffers > 0, channels > 0,
            let data = buffer.mData?.assumingMemoryBound(to: Float.self)
        else { return }
        let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        lock.withLock {
            if channels == 1 {
                samples.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
            } else {
                for i in stride(from: 0, to: count, by: channels) { samples.append(data[i]) }
            }
        }
    }

    private static func read<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) throws -> T
    {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value))
        return value
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else {
            throw VoxKeyError.transcriberUnavailable("The microphone could not be started (error \(status)).")
        }
    }
}
