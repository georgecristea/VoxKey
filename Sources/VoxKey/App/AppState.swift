import AppKit
import Combine
import MacUtilityKit
import MUKUpdater
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    struct DictationOutput: Equatable {
        let id = UUID()
        let text: String
    }

    enum CaptureState: Equatable {
        case idle
        case recording
        case transcribing
        case pasted
        case error

        var title: String {
            switch self {
            case .idle: "Ready"
            case .recording: "Recording"
            case .transcribing: "Transcribing"
            case .pasted: "Pasted"
            case .error: "Needs attention"
            }
        }
    }

    @Published private(set) var captureState: CaptureState = .idle
    @Published private(set) var lastMessage: MUKStatusMessage?
    @Published private(set) var microphonePermission = MUKPermissions.microphone
    @Published private(set) var accessibilityPermission = MUKPermissions.accessibility
    @Published private(set) var latestDictation: DictationOutput?
    @Published private(set) var isDictationTestActive = false
    @Published private(set) var inputLevel: Double = 0
    @Published private(set) var recordingElapsed: TimeInterval = 0
    /// Live transcript shown while streaming dictation (volatile + confirmed text).
    @Published private(set) var partialText: String = ""
    /// True once the microphone is running (models may still be loading when recording starts).
    @Published private(set) var isListening = false
    /// Model currently being loaded into memory (warmed onto the engine). Drives the
    /// "loading…" progress indicator in the model list.
    @Published private(set) var loadingModelID: String?
    /// When true, the dictation hotkey is inert until resumed.
    @Published private(set) var dictationPaused: Bool

    let settings = AppSettings()
    /// Self-updates (nil in demo mode).
    var updater: MUKUpdater?
    let launchAtLoginManager = MUKLaunchAtLoginManager(label: "com.georgecristea.VoxKey")
    let engine = TranscriptionCoordinator()
    private let hardware = MUKHardware.current

    private let pasteInjector = PasteInjector()
    private var hotkeyEngine: MUKHotkeyEngine?
    private let streamer = DictationStreamer()
    private var onboardingWindowController: OnboardingWindowController?
    private var meterTask: Task<Void, Never>?
    /// Loads the selected model while the user is already speaking.
    private var warmTask: Task<Void, Never>?
    private var recordingStart: Date?
    /// Once per launch, so a second request can't wipe a grant the user is just switching on.
    private var didResetAccessibility = false

    private var engineObserver: AnyCancellable?

    init() {
        dictationPaused = settings.dictationPaused
        // Views observe AppState, so model status changes (downloads, loading) are passed on.
        engineObserver = engine.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var selectedModel: SpeechModel {
        SpeechModel.catalog.first { $0.id == settings.selectedModelID } ?? SpeechModel.catalog[0]
    }

    func setDictationPaused(_ paused: Bool) {
        settings.setDictationPaused(paused)
        dictationPaused = paused
        if paused, captureState == .recording {
            cancelCapture()
        }
        showMessage(paused ? "Dictation paused." : "Dictation resumed.")
    }

    /// Model recommended for this Mac (chip + language coverage).
    var recommendedModelID: String { HardwareRecommender.recommendedModelID() }
    /// One-line description of the detected hardware for the models UI.
    var hardwareRationale: String { HardwareRecommender.rationale() }

    func start() {
        // A model id persisted by an older build (e.g. a Whisper id) may no longer be in
        // the catalog after the engine migration — fall back to the default.
        if !SpeechModel.catalog.contains(where: { $0.id == settings.selectedModelID }) {
            settings.setSelectedModelID(SpeechModel.defaultID)
        }
        // A retired model stays only while it is on disk; it can't be downloaded again.
        if selectedModel.retired, !engine.fluid.isDownloaded(selectedModel.id) {
            settings.setSelectedModelID(SpeechModel.defaultID)
        }
        // On first run, auto-pick the model recommended for this Mac (unless the user has
        // already chosen something other than the default).
        if !settings.hasCompletedSetup, settings.selectedModelID == SpeechModel.defaultID {
            settings.setSelectedModelID(recommendedModelID)
        }
        engine.start(selectedModelID: settings.selectedModelID)
        hotkeyEngine = MUKHotkeyEngine(
            binding: settings.hotkey,
            onDown: { [weak self] in self?.beginCapture() },
            onUp: { [weak self] in self?.endCapture() }
        )
        hotkeyEngine?.start()
        refreshPermissions()
        lastMessage = MUKStatusMessage("Hold \(hotkeyLabel) to dictate.")
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            loadingModelID = settings.selectedModelID
            await engine.warmSelectedModel()
            loadingModelID = nil
            // Warm the low-latency live-preview model (Neural Engine only).
            if hardware.isAppleSilicon {
                try? await preparePreview()
            }
        }
        if !settings.hasCompletedSetup {
            showOnboarding()
        }
    }

    private func modelsRoot() -> URL {
        (try? AppPaths.modelsDirectory) ?? FileManager.default.temporaryDirectory
    }

    func showOnboarding() {
        if onboardingWindowController == nil {
            onboardingWindowController = OnboardingWindowController(appState: self) { [weak self] in
                self?.completeOnboarding()
            }
        }
        onboardingWindowController?.showWindow(nil)
        onboardingWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func completeOnboarding() {
        settings.setHasCompletedSetup(true)
        onboardingWindowController?.close()
        refreshPermissions()
    }

    func stop() {
        hotkeyEngine?.stop()
        streamer.cancel()
        engine.stop()
    }

    /// Display label for the current push-to-talk hotkey (e.g. "fn ⌃").
    var hotkeyLabel: String { settings.hotkey.displayString }

    /// Apply a new hotkey binding live and persist it.
    func reconfigureHotkey(_ hotkey: MUKHotkey) {
        settings.setHotkey(hotkey)
        hotkeyEngine?.update(binding: hotkey)
        showMessage("Hotkey set to \(hotkey.displayString).", tone: .success)
    }

    func refreshPermissions() {
        microphonePermission = MUKPermissions.microphone
        accessibilityPermission = MUKPermissions.accessibility
    }

    func requestMicrophonePermission() {
        Task {
            microphonePermission = await MUKPermissions.requestMicrophone()
            if microphonePermission != .granted {
                showMessage("Microphone \(microphonePermission.label.lowercased()).", tone: microphonePermission.tone)
            }
        }
    }

    func requestAccessibilityPermission() {
        refreshPermissions()
        if accessibilityPermission != .granted, !didResetAccessibility {
            didResetAccessibility = true
            resetStaleAccessibilityGrant()
        }
        MUKPermissions.promptForAccessibility()
        if accessibilityPermission != .granted {
            openAccessibilitySettings()
        }
        Task {
            await pollAccessibilityPermission()
        }
    }

    func beginCapture() {
        guard !dictationPaused else { return }
        if captureState == .transcribing {
            // Pressed again while the last words were still coming in: same dictation.
            // A press during the final pass itself would be overwritten by that pass finishing.
            if streamer.resume() { captureState = .recording }
            return
        }
        refreshPermissions()
        guard microphonePermission == .granted else {
            captureState = .error
            showMessage("Grant Microphone permission before dictating.", tone: .warning)
            requestMicrophonePermission()
            return
        }
        guard accessibilityPermission == .granted else {
            captureState = .error
            showMessage("Grant Accessibility permission so VoxKey can paste.", tone: .warning)
            requestAccessibilityPermission()
            return
        }

        // Before anything else: whatever is said until the microphone is live is lost.
        streamer.start { [weak self] error in self?.microphoneStarted(error) }
        partialText = ""
        isListening = false
        captureState = .recording
        startMetering()
        lastMessage = MUKStatusMessage("Listening… release \(hotkeyLabel) to paste.")
        warmTask = Task { await engine.warmSelectedModel() }
        Task { await beginPreview() }
    }

    private func microphoneStarted(_ error: Error?) {
        guard captureState == .recording else { return }
        if let error {
            streamer.cancel()
            stopMetering()
            captureState = .error
            showMessage(error.localizedDescription, tone: .error)
        } else {
            isListening = true
        }
    }

    private func beginPreview() async {
        guard hardware.isAppleSilicon else { return }
        try? await preparePreview()
        // The user may have released the key while the model was loading.
        guard captureState == .recording else { return }
        streamer.startPreview { [weak self] text in self?.handlePartial(text) }
    }

    func endCapture() {
        guard captureState == .recording else { return }
        captureState = .transcribing
        Task {
            guard await streamer.captureTail() else { return }  // pressed again
            stopMetering()
            await finishStreaming()
        }
    }

    func cancelCapture() {
        stopMetering()
        partialText = ""
        streamer.cancel()
        captureState = .idle
        showMessage("Recording canceled.")
    }

    private func handlePartial(_ text: String) {
        // The last partials arrive just after release, while the final pass runs.
        guard captureState == .recording || captureState == .transcribing else { return }
        partialText = text
    }

    func setDictationTestActive(_ active: Bool) {
        isDictationTestActive = active
    }

    func selectModel(_ model: SpeechModel) {
        settings.setSelectedModelID(model.id)
        Task {
            await engine.selectModel(model)
            loadingModelID = model.id
            await engine.warmSelectedModel()
            loadingModelID = nil
        }
    }

    func downloadModel(_ model: SpeechModel) {
        Task {
            await engine.downloadModel(model)
            await pollModelDownload(model)
            if model.id == engine.runtimeStatus.selectedModelID {
                loadingModelID = model.id
                await engine.warmSelectedModel()
                loadingModelID = nil
            }
        }
    }

    func deleteModel(_ model: SpeechModel) {
        Task {
            await engine.deleteModel(model)
        }
    }

    func refreshModelStatus() {
        Task {
            await engine.refreshStatus()
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try launchAtLoginManager.setEnabled(enabled)
            settings.setLaunchAtLogin(launchAtLoginManager.isEnabled)
            showMessage(enabled ? "Launch at login enabled." : "Launch at login disabled.")
        } catch {
            showMessage("Could not update launch at login: \(error.localizedDescription)", tone: .error)
        }
    }

    func setSendEnterAfterDictation(_ enabled: Bool) {
        settings.setSendEnterAfterDictation(enabled)
        showMessage(enabled ? "Return after dictation enabled." : "Return after dictation disabled.")
    }

    func setStreamingLatencyMs(_ value: Int) {
        settings.setStreamingLatencyMs(value)
        Task { try? await preparePreview() }
    }

    func setDictationLanguage(_ code: String) {
        settings.setDictationLanguage(code)
        showMessage("Language set to \(DictationLanguage.name(for: code)).")
        Task { try? await preparePreview() }
    }

    /// Loads the live preview model for the language being dictated. English-only models keep
    /// the English preview whatever the language setting says.
    private func preparePreview() async throws {
        guard hardware.isAppleSilicon else { return }
        let language = selectedModel.multilingual ? settings.dictationLanguage : "en"
        let chunk = settings.streamingLatencyMs
        // The first time, the model for other languages is a 620 MB download: say so.
        let announce = language != "en" && !streamer.isPrepared(chunkSizeMs: chunk, language: language)
        if announce, captureState == .idle {
            showMessage("Getting the live preview ready for \(DictationLanguage.name(for: language))…")
        }
        try await streamer.prepare(chunkSizeMs: chunk, language: language, modelsRoot: modelsRoot())
        if announce, captureState == .idle {
            showMessage("Live preview ready for \(DictationLanguage.name(for: language)).")
        }
    }

    func quit() {
        NSApp.terminate(nil)
    }

    private func finishStreaming() async {
        let samples = await streamer.finish()
        do {
            let text: String
            // A quick tap: under 0.3 s of 16 kHz audio, which Parakeet refuses and nobody can speak in.
            if samples.count < 4_800 {
                text = ""
            } else {
                await warmTask?.value
                let result = try await engine.transcribe(samples: samples, language: settings.dictationLanguage)
                text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            partialText = ""
            // Nothing said is not a problem: close the bubble quietly (a neutral message shows no notice).
            guard !text.isEmpty else {
                showMessage("Nothing to paste.")
                captureState = .idle
                return
            }
            if isDictationTestActive {
                latestDictation = DictationOutput(text: settings.sendEnterAfterDictation ? "\(text)\n" : text)
            }
            try pasteInjector.paste(text, sendEnterAfterPaste: settings.sendEnterAfterDictation)
            captureState = .pasted
            showMessage("Dictated \(text.count) characters using \(selectedModel.displayName).", tone: .success)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                if self.captureState == .pasted {
                    self.captureState = .idle
                }
            }
        } catch {
            partialText = ""
            captureState = .error
            showMessage(error.localizedDescription, tone: .error)
        }
    }

    private func startMetering() {
        recordingStart = Date()
        recordingElapsed = 0
        inputLevel = 0
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let start = self.recordingStart {
                    self.recordingElapsed = Date().timeIntervalSince(start)
                    self.inputLevel = self.streamer.level
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
        recordingStart = nil
        inputLevel = 0
    }

    private func showMessage(_ text: String, tone: MUKStatusMessage.Tone = .neutral) {
        lastMessage = MUKStatusMessage(text, tone: tone)
    }

    /// A grant left by a build with another signature shows as on in System Settings but is
    /// refused, and switching it off and on keeps the old signature. Removing VoxKey's own
    /// entry lets the prompt that follows create a fresh one.
    private func resetStaleAccessibilityGrant() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let tccutil = Process()
        tccutil.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        tccutil.arguments = ["reset", "Accessibility", bundleID]
        guard (try? tccutil.run()) != nil else { return }
        tccutil.waitUntilExit()
    }

    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func pollAccessibilityPermission() async {
        for _ in 0..<30 {
            refreshPermissions()
            if accessibilityPermission == .granted {
                showMessage("Accessibility permission allowed.", tone: .success)
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        showMessage("VoxKey still needs Accessibility permission to paste.", tone: .warning)
    }

    private func pollModelDownload(_ model: SpeechModel) async {
        for _ in 0..<120 {
            let status = engine.runtimeStatus.availability(for: model)
            guard status == .downloading else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await engine.refreshStatus()
        }
    }
}

// MARK: - Demo (README screenshot)

extension AppState {
    /// `VoxKey --demo --snapshot out.png` shows a sample "listening" state for the README
    /// screenshot. Nothing is started: no microphone, no hotkey, no downloads.
    func showDemoState() {
        captureState = .recording
        inputLevel = 0.55
        recordingElapsed = 4
        partialText = "Hold the key, say what you mean, and it lands right at your cursor"
        lastMessage = MUKStatusMessage("Hold \(hotkeyLabel) to dictate.")
        Task { await engine.refreshStatus() }  // read-only: which models are on disk
    }
}
