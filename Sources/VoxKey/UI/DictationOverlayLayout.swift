import ApplicationServices
import CoreGraphics
import Foundation

/// Where the dictation bubble goes and how much of a long transcript it renders. Pure geometry
/// and text, in Cocoa screen coordinates (origin bottom-left).
enum DictationOverlayLayout {
    static let maxWidth: CGFloat = 1040
    static let maxHeight: CGFloat = 320
    private static let caretGap: CGFloat = 10
    private static let margin: CGFloat = 12

    struct Placement: Equatable {
        /// The area the bubble may grow into.
        var area: CGRect
        /// True: pinned to the bottom of `area`, growing up. False: pinned to the top.
        var growsUp: Bool
        /// True: the small pill sits at the leading edge (next to the caret) instead of centered.
        var leading: Bool
    }

    static func place(caret: CGRect?, window: CGRect?, visible: CGRect) -> Placement {
        let width = min(maxWidth, visible.width - 2 * margin)
        let height = min(maxHeight, visible.height * 0.45)
        func clampX(_ x: CGFloat) -> CGFloat {
            min(max(x, visible.minX + margin), visible.maxX - margin - width)
        }

        if let caret {
            let above = visible.maxY - margin - (caret.maxY + caretGap)
            let below = caret.minY - caretGap - (visible.minY + margin)
            let growsUp = above >= height || above >= below
            let fitted = max(60, min(height, growsUp ? above : below))
            let y = growsUp ? caret.maxY + caretGap : caret.minY - caretGap - fitted
            return Placement(
                area: CGRect(x: clampX(caret.minX - 24), y: y, width: width, height: fitted),
                growsUp: growsUp, leading: true)
        }

        // No caret: low in the active window, clear of a prompt or input bar at its bottom edge.
        let base = window.map { $0.intersection(visible) }.flatMap { $0.isEmpty ? nil : $0 } ?? visible
        let inset: CGFloat = base.height > 500 ? 110 : 24
        let y = min(max(base.minY + inset, visible.minY + margin), visible.maxY - margin - height)
        return Placement(
            area: CGRect(x: clampX(base.midX - width / 2), y: y, width: width, height: height),
            growsUp: true, leading: false)
    }

    /// The tail of a long transcript: far more than fits in the bubble. Cut in big steps, so the
    /// visible lines don't rewrap on every update.
    static func tail(of text: String, keep: Int = 3000) -> String {
        guard text.count > 2 * keep else { return text }
        let dropped = text.dropFirst((text.count / keep - 1) * keep)
        guard let space = dropped.firstIndex(of: " ") else { return String(dropped) }
        return String(dropped[dropped.index(after: space)...])
    }

    /// Asks the frontmost app where its caret and window are. Slow apps are cut off quickly;
    /// call it off the main thread.
    static func locate(pid: pid_t, primaryHeight: CGFloat) -> (caret: CGRect?, window: CGRect?) {
        func flip(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
        }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], .zero) as? [[CFString: Any]] ?? []
        // Frontmost real window: some apps (Herdr) keep an invisible strip in front of theirs.
        let window = list.lazy
            .filter {
                $0[kCGWindowOwnerPID] as? pid_t == pid && $0[kCGWindowLayer] as? Int == 0
                    && ($0[kCGWindowAlpha] as? Double ?? 0) > 0
            }
            .compactMap { ($0[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
            .first { $0.width >= 200 && $0.height >= 100 }

        // Some apps answer with a made-up rectangle: only trust a line-sized one inside the window.
        guard let window else { return (nil, nil) }
        guard let caret = caretRect(pid: pid), caret.height >= 6, caret.height <= 120,
            window.contains(CGPoint(x: caret.minX, y: caret.midY))
        else { return (nil, flip(window)) }
        return (flip(caret), flip(window))
    }

    private static func caretRect(pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)

        var range: CFTypeRef?
        var bounds: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
            let range,
            AXUIElementCopyParameterizedAttributeValue(
                element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds) == .success,
            let bounds, CFGetTypeID(bounds) == AXValueGetTypeID()
        else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(bounds as! AXValue, .cgRect, &rect) ? rect : nil
    }
}
