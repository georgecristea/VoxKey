# VoxKey

VoxKey is a macOS menu bar **push-to-talk voice dictation** app. Hold a global hotkey (default
**Fn+Control**), speak, release — the audio is transcribed **on-device** and pasted into the
frontmost app at the cursor. No audio leaves the Mac, and nothing is written to disk except
settings and downloaded models.

## Architecture

SwiftUI + AppKit menu bar app (`LSUIElement`, no Dock icon). Pure Swift, no Python.

```
Sources/VoxKey/
  App/         AppDelegate, AppState (central ObservableObject), AppSettings, VoxKeyMain
  Services/    DictationStreamer (one dictation: mic + live preview), MicrophoneCapture (Core Audio),
               SpeechTail (has the speaker finished?), Resampler, TranscriptionCoordinator (engine routing),
               TranscriptionEngine (protocol), FluidAudioEngine (Parakeet, Neural Engine),
               WhisperCppEngine (whisper.cpp, Metal/CPU), HardwareRecommender, PasteInjector, AppPaths
  UI/          StatusBarController, MainPopoverView, SettingsView, OnboardingWindowController, AboutView
  Models/      SpeechModel (catalog + ModelRuntimeStatus), DictationLanguage
```

- **AppState** orchestrates everything: capture lifecycle, transcription, permissions, model
  select/download, metering. UI observes it. The hotkey is a `MUKHotkeyEngine` (down →
  begin capture, up → end capture).
- **DictationStreamer** opens the mic before anything else on hotkey down (models load while you
  speak) and feeds a streaming model for the live preview (Apple Silicon only): Parakeet EOU 120M
  when the language is English, Nemotron Unified 0.6B (25 languages, words show 0.56 s after they
  are said, 620 MB on first use) for any other language or auto-detect.
  On release it keeps recording until **SpeechTail** hears the last word end (0.8 s at most), then
  the full recording goes to the selected model through **TranscriptionCoordinator**.
- **MicrophoneCapture** uses a Core Audio IOProc, not AVAudioEngine, which opened ~90 ms later and
  dropped up to 100 ms at the end. Each dictation logs both times:
  `/usr/bin/log stream --info --predicate 'subsystem == "com.georgecristea.VoxKey"'`.
- **StatusBarController** owns the `NSStatusItem` + a single `.transient` `NSPopover` hosting
  `MainPopoverView`. Settings and About are **in-popover screens**, not separate windows.
- **PasteInjector** synthesizes ⌘V via `CGEvent` (requires Accessibility) and restores the previous
  clipboard. Nothing is typed into the target app while the hotkey is held.
- **DictationOverlayController** shows the live preview in a floating, non-activating bubble
  (near the caret, or low in the active window); **DictationOverlayLayout** is its pure geometry.
- **Self-updates**: `MUKUpdater` (MacUtilityKit, Sparkle 2) checks daily, downloads in the background and
  installs between dictations. `release.sh` publishes the update zip and `appcast.xml` with each release;
  the EdDSA update key is in the login keychain (`SUPublicEDKey` in Info.plist).
- **HardwareRecommender** picks the first-run model: Whisper Base on Intel, Parakeet Ultra on
  Apple Silicon. Parakeet v3 and v2 are retired (`SpeechModel.retired`): listed and usable only
  while already on disk, never offered for download.

## Shared package: MacUtilityKit

VoxKey depends on **MacUtilityKit** (github.com/georgecristea/MacUtilityKit), a shared macOS
toolkit (theme, popover shell, components, hotkeys, permissions, onboarding, launch-at-login).
**Rule: any UI or behavior that other apps could reuse goes into MacUtilityKit**, not VoxKey. To
change both together: `swift package edit MacUtilityKit --path ../MacUtilityKit`
(`swift package unedit MacUtilityKit` to go back); ship by tagging MacUtilityKit and bumping
`Package.resolved` here. The host app sets `MUKTheme.brand` once at launch (`AppDelegate`).

## Build & run

```sh
swift build -c release          # build
swift run                       # build + launch (dev only)
./scripts/install.sh            # package, install to /Applications, relaunch — use after every change
```

`package-app.sh` embeds the whisper.cpp `whisper.framework` (a binary target) in
`Contents/lib`. Models download on demand to `~/Library/Application Support/VoxKey/Models/`.

## Permissions

Needs **Microphone** (recording) and **Accessibility** (global hotkey + paste). Granted via
Settings/onboarding. Deep-link: `x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility`.
Bundle id `com.georgecristea.VoxKey`. To test a cold-start grant flow:
`tccutil reset All com.georgecristea.VoxKey` (quit the app first), then relaunch.

> TCC keys Accessibility to the code-signing identity — ad-hoc/dev re-signing on each rebuild
> invalidates the grant ("granted-but-stale": the toggle shows on, the app is refused). Local
> builds are therefore signed with the Developer ID certificate (Deepdive Solna AB, team
> `YB7T84U6VS`) when present, else a self-signed "Local Code Signing" certificate
> (`scripts/setup-signing.sh`). Releases are Developer ID only and notarized: `scripts/release.sh`
> runs `scripts/notarize.sh` (keychain profile `DeepDive`).

## Verifying a change

After a change, `swift build` and run the app: open the popover from the menu bar, hold the hotkey,
speak, release, confirm paste. For UI work, also check the popover dismisses on click-away and
Settings/About navigate in place.
