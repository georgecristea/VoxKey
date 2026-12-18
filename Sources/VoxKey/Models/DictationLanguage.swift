import Foundation

/// Spoken-language choices for the multilingual models (Parakeet Ultra, Whisper Large v3).
/// English-only models ignore this. "auto" lets the model detect the language (which can
/// mis-fire on short clips — hence English is the default).
enum DictationLanguage {
    static let defaultCode = "en"

    /// Auto-detect, English, then the other 24 languages Parakeet Ultra knows, by name.
    static let options: [(code: String, name: String)] = [
        ("auto", "Auto-detect"),
        ("en", "English"),
        ("bg", "Bulgarian"),
        ("hr", "Croatian"),
        ("cs", "Czech"),
        ("da", "Danish"),
        ("nl", "Dutch"),
        ("et", "Estonian"),
        ("fi", "Finnish"),
        ("fr", "French"),
        ("de", "German"),
        ("el", "Greek"),
        ("hu", "Hungarian"),
        ("it", "Italian"),
        ("lv", "Latvian"),
        ("lt", "Lithuanian"),
        ("mt", "Maltese"),
        ("pl", "Polish"),
        ("pt", "Portuguese"),
        ("ro", "Romanian"),
        ("ru", "Russian"),
        ("sk", "Slovak"),
        ("sl", "Slovenian"),
        ("es", "Spanish"),
        ("sv", "Swedish"),
        ("uk", "Ukrainian"),
    ]

    static func name(for code: String) -> String {
        options.first { $0.code == code }?.name ?? code
    }
}
