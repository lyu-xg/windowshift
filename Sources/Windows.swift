import AppKit
import ApplicationServices

struct ScreenInfo: Equatable {
    let quartzFrame: CGRect
    let quartzVisibleFrame: CGRect
    let maxFPS: Int

    static func current() -> [ScreenInfo] {
        NSScreen.screens.map {
            ScreenInfo(quartzFrame: $0.quartzFrame,
                       quartzVisibleFrame: $0.quartzVisibleFrame,
                       maxFPS: max(60, $0.maximumFramesPerSecond))
        }
    }

    static func containing(_ point: CGPoint, in screens: [ScreenInfo]) -> ScreenInfo? {
        screens.first {
            let f = $0.quartzFrame
            return point.x >= f.minX && point.x <= f.maxX && point.y >= f.minY && point.y <= f.maxY
        }
    }

    static func best(for frame: CGRect, in screens: [ScreenInfo]) -> ScreenInfo? {
        func overlap(_ screen: ScreenInfo) -> CGFloat {
            let intersection = screen.quartzFrame.intersection(frame)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }
        guard let best = screens.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 else {
            return screens.first
        }
        return best
    }
}

enum Windows {
    static let system: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(element, 0.2)
        return element
    }()

    static func attribute<T>(_ element: AXUIElement, _ name: String, as _: T.Type = T.self) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        let value: CFTypeRef? = attribute(element, name)
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func at(_ point: CGPoint, maxTitlebarHeight: CGFloat? = nil) -> (window: AXUIElement, frame: CGRect)? {
        // Prefer fast WindowServer hit-testing over AXUIElementCopyElementAtPosition,
        // which can trigger expensive DOM/accessibility tree walks in Electron/Chromium/Gecko apps
        // and fails on apps that do not implement AX hit testing (e.g. WeChat).
        if let visibleWindow = visibleWindows().first(where: { $0.frame.contains(point) }) {
            let bounds = visibleWindow.frame
            if let maxTitlebarHeight, point.y > bounds.minY + maxTitlebarHeight {
                return nil
            }
            let app = AXUIElementCreateApplication(visibleWindow.pid)
            _ = AXUIElementSetMessagingTimeout(app, 0.2)

            var seen: [(AXUIElement, CGRect)] = []
            func inspect(_ candidate: AXUIElement) -> (AXUIElement, CGRect)? {
                _ = AXUIElementSetMessagingTimeout(candidate, 0.2)
                guard let frame = usableFrame(candidate), frame.contains(point) else { return nil }
                if abs(bounds.minX - frame.minX) <= 8 && abs(bounds.minY - frame.minY) <= 8
                    && abs(bounds.width - frame.width) <= 8 && abs(bounds.height - frame.height) <= 8 {
                    return (candidate, frame)
                }
                seen.append((candidate, frame))
                return nil
            }

            for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                if let candidate = element(app, attr), let matched = inspect(candidate) {
                    return matched
                }
            }
            let reportedWindows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
            for candidate in reportedWindows {
                if let matched = inspect(candidate) {
                    return matched
                }
            }
            // Avoid falling through to AXUIElementCopyElementAtPosition (which wakes full
            // Gecko/Chromium accessibility trees) when the app already reported a window at point.
            if let best = seen.min(by: {
                abs($0.1.width - bounds.width) + abs($0.1.height - bounds.height)
                    < abs($1.1.width - bounds.width) + abs($1.1.height - bounds.height)
            }) {
                return best
            }
            if maxTitlebarHeight != nil { return nil }
        } else if maxTitlebarHeight != nil {
            return nil
        }

        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
           let hit, let window = enclosingWindow(hit) {
            _ = AXUIElementSetMessagingTimeout(window, 0.2)
            if let frame = usableFrame(window), frame.contains(point) {
                return (window, frame)
            }
        }
        return nil
    }

    static func focused() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(application, 0.2)
        if let focused = element(application, kAXFocusedWindowAttribute), isUsable(focused) { return focused }
        if let focused = element(application, kAXFocusedUIElementAttribute),
           let window = enclosingWindow(focused), isUsable(window) { return window }
        if let main = element(application, kAXMainWindowAttribute), isUsable(main) { return main }
        let windows: [AXUIElement] = attribute(application, kAXWindowsAttribute) ?? []
        return windows.first(where: { isUsable($0) })
    }

    private static func enclosingWindow(_ hit: AXUIElement) -> AXUIElement? {
        if (attribute(hit, kAXRoleAttribute) as String?) == kAXWindowRole { return hit }
        if let window = element(hit, kAXWindowAttribute) { return window }
        if let top = element(hit, kAXTopLevelUIElementAttribute),
           (attribute(top, kAXRoleAttribute) as String?) == kAXWindowRole { return top }
        var child = hit
        for _ in 0..<12 {
            guard let parent = element(child, kAXParentAttribute), !CFEqual(child, parent) else { break }
            let role: String? = attribute(parent, kAXRoleAttribute)
            if role == kAXWindowRole { return parent }
            if role == kAXApplicationRole { break }
            child = parent
        }
        return nil
    }

    private static func isUsable(_ window: AXUIElement) -> Bool {
        usableFrame(window) != nil
    }

    private static func usableFrame(_ window: AXUIElement) -> CGRect? {
        let keys = [kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        if AXUIElementCopyMultipleAttributeValues(window, keys, [], &values) == .success,
           let list = values as? [AnyObject], list.count == 3 {
            if let minimized = list[0] as? Bool, minimized { return nil }
            let rawPos = list[1] as CFTypeRef
            let rawSize = list[2] as CFTypeRef
            guard CFGetTypeID(rawPos) == AXValueGetTypeID(),
                  CFGetTypeID(rawSize) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(rawPos as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(rawSize as! AXValue, .cgSize, &size) else { return nil }
            let bounds = CGRect(origin: origin, size: size)
            return bounds.isEmpty ? nil : bounds
        }
        let minimized: Bool? = attribute(window, kAXMinimizedAttribute)
        guard minimized != true, let bounds = frame(window), !bounds.isEmpty else { return nil }
        return bounds
    }

    static func prepare(_ window: AXUIElement, resizing: Bool, moving: Bool = true) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success,
              pid != ProcessInfo.processInfo.processIdentifier else { return false }
        _ = AXUIElementSetMessagingTimeout(window, 0.2)
        let fullscreen: Bool? = attribute(window, "AXFullScreen")
        return fullscreen != true && (!moving || writable(window, kAXPositionAttribute))
            && (!resizing || writable(window, kAXSizeAttribute))
    }

    static func writable(_ window: AXUIElement, _ name: String) -> Bool {
        var writable = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(window, name as CFString, &writable)
        // Some apps accept writes even when they cannot answer the settable query.
        return result == .success ? writable.boolValue : result == .cannotComplete || result == .notImplemented
    }

    static func nearbyFrames(excluding window: AXUIElement, frame: CGRect) -> [CGRect] {
        var pid: pid_t = 0
        AXUIElementGetPid(window, &pid)
        return visibleWindows().compactMap { candidate in
            let bounds = candidate.frame
            guard candidate.pid != pid || !bounds.insetBy(dx: -2, dy: -2).contains(frame)
                || !frame.insetBy(dx: -2, dy: -2).contains(bounds) else { return nil }
            return bounds
        }
    }

    private static func visibleWindows() -> [(pid: pid_t, frame: CGRect)] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ProcessInfo.processInfo.processIdentifier,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"],
                  width >= 64, height >= 48 else { return nil }
            return (pid, CGRect(x: x, y: y, width: width, height: height))
        }
    }

    static func focus(_ window: AXUIElement) {
        var pid: pid_t = 0
        if AXUIElementGetPid(window, &pid) == .success {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    static func hideablePID(at point: CGPoint, ignored: Set<String>) -> pid_t? {
        guard let pid = visibleWindows().first(where: { $0.frame.contains(point) })?.pid else { return nil }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular else { return nil }
        if let bundleID = app.bundleIdentifier, ignored.contains(bundleID) { return nil }
        return pid
    }

    @discardableResult
    static func hideApp(pid: pid_t) -> Bool {
        guard pid != ProcessInfo.processInfo.processIdentifier else { return false }
        if let app = NSRunningApplication(processIdentifier: pid) {
            if app.isHidden { return true }
            if app.hide() { return true }
        }
        let axApp = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(axApp, 0.2)
        return AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue) == .success
    }

    static func size(_ window: AXUIElement) -> CGSize? {
        guard let s = axValue(window, kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(s, .cgSize, &size) else { return nil }
        return size
    }

    static func frame(_ window: AXUIElement) -> CGRect? {
        guard let p = axValue(window, kAXPositionAttribute),
              let s = axValue(window, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p, .cgPoint, &origin), AXValueGetValue(s, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func axValue(_ window: AXUIElement, _ name: String) -> AXValue? {
        let value: CFTypeRef? = attribute(window, name)
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    @discardableResult
    static func move(_ window: AXUIElement, to point: CGPoint) -> Bool {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    @discardableResult
    static func resize(_ window: AXUIElement, to size: CGSize) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }

    static func suspendEnhancedUI(for window: AXUIElement) -> AXUIElement? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return nil }
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.25)
        guard attribute(app, "AXEnhancedUserInterface", as: Bool.self) == true else { return nil }
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        return app
    }

    static func restoreEnhancedUI(_ app: AXUIElement?) {
        guard let app else { return }
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    static func withEnhancedUISuspended(for window: AXUIElement, _ body: () -> Void) {
        let app = suspendEnhancedUI(for: window)
        defer { restoreEnhancedUI(app) }
        body()
    }

    static func apply(_ frame: CGRect, to window: AXUIElement, within bounds: CGRect? = nil, layout: Layout? = nil) {
        _ = AXUIElementSetMessagingTimeout(window, 0.5)
        defer { _ = AXUIElementSetMessagingTimeout(window, 0.2) }
        withEnhancedUISuspended(for: window) {
            resize(window, to: frame.size)
            move(window, to: frame.origin)
            resize(window, to: frame.size)
            if let actual = Self.frame(window) {
                let desired = bounds.map { Layout.clamp(actual, target: frame, within: $0, layout: layout) } ?? frame.origin
                if abs(actual.minX - desired.x) >= 1 || abs(actual.minY - desired.y) >= 1 {
                    move(window, to: desired)
                }
            }
        }
    }
}

extension NSScreen {
    static var quartzOriginY: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

    static func flipped(_ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: quartzOriginY - frame.maxY, width: frame.width, height: frame.height)
    }

    var quartzFrame: CGRect { Self.flipped(frame) }
    var quartzVisibleFrame: CGRect { Self.flipped(visibleFrame) }

    static func containing(_ point: CGPoint) -> NSScreen? {
        screens.first {
            let f = $0.quartzFrame
            return point.x >= f.minX && point.x <= f.maxX && point.y >= f.minY && point.y <= f.maxY
        }
    }

    static func best(for frame: CGRect) -> NSScreen? {
        func overlap(_ screen: NSScreen) -> CGFloat {
            let intersection = screen.quartzFrame.intersection(frame)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }
        guard let best = screens.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 else { return main }
        return best
    }
}
