import Foundation
import MacUtilityKit

/// Maps the detected Mac to a recommended speech model. Parakeet Ultra is light enough to run
/// on every Apple Silicon Mac.
enum HardwareRecommender {
    static func recommendedModelID(hardware: MUKHardware = .current) -> String {
        // Parakeet needs the Neural Engine (Apple Silicon); Intel Macs use whisper.cpp on CPU.
        hardware.isAppleSilicon ? "parakeet-ultra" : "whisper-base-en"
    }

    static func rationale(hardware: MUKHardware = .current) -> String {
        guard hardware.isAppleSilicon else {
            return "\(hardware.chipBrand) — Whisper on the CPU (no Neural Engine)."
        }
        return "\(hardware.chipBrand), \(hardware.ramGB) GB — runs on the Neural Engine."
    }
}
