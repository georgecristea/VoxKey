import AppKit
import Combine
import MacUtilityKit
import OSLog
import SwiftUI

/// Floating bubble that shows the live transcript while dictating. It never takes focus or
/// clicks, so the target app keeps the keyboard and receives the final paste.
@MainActor
final class DictationOverlayController {
    private static let shadowPadding: CGFloat = 28

    private let appState: AppState
    private let panel: NSPanel
    private var cancellable: AnyCancellable?
    private var hideTask: Task<Void, Never>?
    /// Invalidates a pending caret lookup when the dictation it belongs to is over.
    private var session = 0
    private let log = Logger(subsystem: "com.georgecristea.VoxKey", category: "overlay")

    init(appState: AppState) {
        self.appState = appState
        panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the bubble draws its own; the window is larger than the bubble
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        // Delivered after the change, so lastMessage for the new state is already set.
        cancellable = appState.$captureState.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] state in
            MainActor.assumeIsolated { self?.update(for: state) }
        }
    }

    private func update(for state: AppState.CaptureState) {
        switch state {
        case .recording: begin()
        case .transcribing: break  // stays up until the text is pasted
        case .pasted: hide()
        case .idle, .error: showNoticeOrHide()
        }
    }

    private func begin() {
        hideTask?.cancel()
        session += 1
        let current = session
        panel.orderOut(nil)
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let pressed = ContinuousClock.now
        Task {
            var found: (caret: CGRect?, window: CGRect?) = (nil, nil)
            if let pid, pid != ProcessInfo.processInfo.processIdentifier {
                found = await Task.detached(priority: .userInitiated) {
                    DictationOverlayLayout.locate(pid: pid, primaryHeight: primaryHeight)
                }.value
            }
            let located = pressed.duration(to: .now)
            guard current == session,
                appState.captureState == .recording || appState.captureState == .transcribing
            else { return }
            present(caret: found.caret, window: found.window)
            log.info(
                "Bubble up \(pressed.duration(to: .now).formatted(.units(allowed: [.milliseconds])), privacy: .public) after the press, \(located.formatted(.units(allowed: [.milliseconds])), privacy: .public) of it finding the caret (\(found.caret == nil ? "not found" : "found", privacy: .public))")
        }
    }

    private func present(caret: CGRect?, window: CGRect?) {
        let point = (caret ?? window).map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        let placement = DictationOverlayLayout.place(caret: caret, window: window, visible: screen.visibleFrame)
        let padding = Self.shadowPadding
        let host = NSHostingView(
            rootView: DictationOverlayView(appState: appState, placement: placement).padding(padding))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(placement.area.insetBy(dx: -padding, dy: -padding), display: true)
        panel.orderFrontRegardless()
    }

    /// Problems (no speech, missing permission, failed transcription) stay up briefly.
    private func showNoticeOrHide() {
        guard let message = appState.lastMessage, message.tone == .warning || message.tone == .error,
            appState.captureState == .error || panel.isVisible
        else { return hide() }
        session += 1
        if !panel.isVisible { present(caret: nil, window: nil) }
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled { hide() }
        }
    }

    private func hide() {
        hideTask?.cancel()
        session += 1
        panel.orderOut(nil)
        panel.contentView = nil  // stop rendering while hidden
    }
}

private struct DictationOverlayView: View {
    @ObservedObject var appState: AppState
    let placement: DictationOverlayLayout.Placement

    var body: some View {
        DictationBubble(
            phase: phase, text: appState.partialText, level: appState.inputLevel,
            elapsed: appState.recordingElapsed, maxSize: placement.area.size
        )
        .frame(
            maxWidth: .infinity, maxHeight: .infinity,
            alignment: Alignment(
                horizontal: placement.leading ? .leading : .center,
                vertical: placement.growsUp ? .bottom : .top))
    }

    private var phase: DictationBubble.Phase {
        switch appState.captureState {
        case .recording: appState.isListening ? .listening : .preparing
        case .transcribing: .finishing
        default: .notice(appState.lastMessage ?? MUKStatusMessage(""))
        }
    }
}

/// The bubble itself: a small pill until there is text, then a fixed-width box that grows
/// line by line and, once full, keeps the newest lines in view.
struct DictationBubble: View {
    enum Phase: Equatable {
        case preparing, listening, finishing
        case notice(MUKStatusMessage)
    }

    let phase: Phase
    let text: String
    let level: Double
    let elapsed: TimeInterval
    let maxSize: CGSize

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasText: Bool {
        if case .notice = phase { return false }
        return !text.isEmpty
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: hasText ? MUKTheme.cardRadius : 20, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if hasText {
                OverlayTranscript(
                    text: DictationOverlayLayout.tail(of: text), maxHeight: max(20, maxSize.height - 56))
                    .equatable()
                    .opacity(phase == .finishing ? 0.6 : 1)
            }
            status
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: hasText ? maxSize.width : nil, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            shape.fill(Color(nsColor: .windowBackgroundColor))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4))
        .overlay(
            shape.strokeBorder(
                contrast == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(MUKTheme.accentGradient.opacity(0.55)),
                lineWidth: contrast == .increased ? 1.5 : 1))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hasText)
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 8) {
            switch phase {
            case .preparing:
                ProgressView().controlSize(.small)
                Text("Getting ready…")
            case .listening:
                MUKLevelMeter(level: level, barCount: 7, height: 18)
                Text("Listening…")
                if hasText { Spacer(minLength: 0) }
                Text(Self.clock(elapsed)).monospacedDigit()
            case .finishing:
                ProgressView().controlSize(.small)
                Text("Finishing…")
            case .notice(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(message.color)
                Text(message.text).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(minHeight: 18)
    }

    static func clock(_ elapsed: TimeInterval) -> String {
        String(format: "%d:%02d", Int(elapsed) / 60, Int(elapsed) % 60)
    }
}

/// Equatable so the 20 Hz level updates don't lay the text out again.
private struct OverlayTranscript: View, Equatable {
    let text: String
    let maxHeight: CGFloat
    @State private var textHeight: CGFloat = 20

    nonisolated static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.maxHeight == b.maxHeight }

    var body: some View {
        let overflows = textHeight > maxHeight
        Text(text)
            .font(.system(size: 15))
            .lineSpacing(3)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { textHeight = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, height in textHeight = height }
                })
            .frame(height: min(textHeight, maxHeight), alignment: .bottom)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: overflows ? .clear : .black, location: 0),
                        .init(color: .black, location: overflows ? min(0.3, 28 / maxHeight) : 0),
                    ], startPoint: .top, endPoint: .bottom))
    }
}
