import AppKit
import ApplicationServices
import QuartzCore

enum Chord: String, CaseIterable {
    case controlCommand = "⌃⌘"
    case controlCommandShift = "⌃⇧⌘"
    case optionCommand = "⌥⌘"
    case shiftCommand = "⇧⌘"
    case optionCommandShift = "⌥⇧⌘"
    case controlOption = "⌃⌥"
    case controlOptionShift = "⌃⌥⇧"

    static let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn]

    var flags: CGEventFlags {
        switch self {
        case .controlCommand: return [.maskControl, .maskCommand]
        case .controlCommandShift: return [.maskControl, .maskCommand, .maskShift]
        case .shiftCommand: return [.maskShift, .maskCommand]
        case .optionCommand: return [.maskAlternate, .maskCommand]
        case .optionCommandShift: return [.maskAlternate, .maskCommand, .maskShift]
        case .controlOption: return [.maskControl, .maskAlternate]
        case .controlOptionShift: return [.maskControl, .maskAlternate, .maskShift]
        }
    }
}

final class Controller {
    private enum Mode { case move, resize }

    private struct SettingsSnapshot {
        var moveFlags: CGEventFlags
        var resizeFlags: CGEventFlags
        var hideFlags: CGEventFlags?
        var smartResize: Bool
        var focusWindow: Bool
        var snapToNearbyWindows: Bool
        var edgeSnapping: Bool
        var gapSize: CGFloat
        var resizeStep: CGFloat
        var ignoredGestureApps: Set<String>

        init(config: ConfigStore) {
            self.moveFlags = config.moveChord.flags
            self.resizeFlags = config.resizeChord.flags
            self.hideFlags = config.hideChord?.flags
            self.smartResize = config.smartResize
            self.focusWindow = config.focusWindow
            self.snapToNearbyWindows = config.snapToNearbyWindows
            self.edgeSnapping = config.edgeSnapping
            self.gapSize = config.gapSize
            self.resizeStep = config.resizeStep
            self.ignoredGestureApps = Set(config.ignoredApps).union(config.ignoredGestureApps)
        }
    }

    private struct InputEvent {
        let type: CGEventType
        let point: CGPoint
        let modifiers: CGEventFlags
        var targetPID: pid_t? = nil
    }

    private struct Gesture {
        let mode: Mode
        let window: AXUIElement
        let enhancedUIApp: AXUIElement?
        let start: CGPoint
        let frame: CGRect
        let neighbors: [CGRect]
        var lastOrigin: CGPoint
        var lastSize: CGSize
    }

    private struct Drag {
        let window: AXUIElement
        let frame: CGRect
        var moved = false
    }

    private struct Placement {
        let window: AXUIElement
        var original: CGRect
        var applied: CGRect
        var layout: Layout
        var cycle: Int
    }

    private let config: ConfigStore
    private let stateLock = NSCondition()
    private let workerQueue = DispatchQueue(label: "dev.windowshift.ax", qos: .userInteractive)
    private let preview = SnapPreview()

    // Protected by stateLock.
    private var settings: SettingsSnapshot
    private var screens: [ScreenInfo] = []
    private var running = false
    private var workerActive = false
    private var modeIsActive = false
    private var dragIsActive = false
    private var suppressingRightClick = false
    private var discreteQueue: [InputEvent] = []
    private var pendingPointer: InputEvent?
    private var tap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var tapExited: DispatchSemaphore?

    // Owned exclusively by workerQueue.
    private var gesture: Gesture?
    private var drag: Drag?
    private var placements: [Placement] = []
    private var mode: Mode?
    private var anchor: CGPoint?
    private var shownPreviewFrame: CGRect?
    private var nextPointerTime: CFTimeInterval = 0

    private var screenObserver: NSObjectProtocol?

    init(config: ConfigStore = .shared) {
        self.config = config
        self.settings = SettingsSnapshot(config: config)
        self.screens = ScreenInfo.current()
        self.screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshScreens()
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        stop()
    }

    func refreshCachedPreferences() {
        let next = SettingsSnapshot(config: config)
        stateLock.lock()
        settings = next
        stateLock.unlock()
        if !next.edgeSnapping {
            workerQueue.async { [weak self] in self?.hidePreview() }
        }
    }

    var moveChord: Chord {
        get { config.moveChord }
        set { config.moveChord = newValue; refreshCachedPreferences() }
    }
    var resizeChord: Chord {
        get { config.resizeChord }
        set { config.resizeChord = newValue; refreshCachedPreferences() }
    }
    var hideChord: Chord? {
        get { config.hideChord }
        set { config.hideChord = newValue; refreshCachedPreferences() }
    }
    var smartResize: Bool {
        get { config.smartResize }
        set { config.smartResize = newValue; refreshCachedPreferences() }
    }
    var focusWindow: Bool {
        get { config.focusWindow }
        set { config.focusWindow = newValue; refreshCachedPreferences() }
    }
    var snapToNearbyWindows: Bool {
        get { config.snapToNearbyWindows }
        set { config.snapToNearbyWindows = newValue; refreshCachedPreferences() }
    }
    var edgeSnapping: Bool {
        get { config.edgeSnapping }
        set { config.edgeSnapping = newValue; refreshCachedPreferences() }
    }
    var gapSize: CGFloat {
        get { config.gapSize }
        set { config.gapSize = newValue; refreshCachedPreferences() }
    }
    var resizeStep: CGFloat {
        get { config.resizeStep }
        set { config.resizeStep = newValue; refreshCachedPreferences() }
    }

    func hidePreviewIfDisabled() {
        refreshCachedPreferences()
    }

    var isRunning: Bool {
        stateLock.lock()
        let active = running
        stateLock.unlock()
        return active
    }

    private func refreshScreens() {
        let updated = ScreenInfo.current()
        stateLock.lock()
        screens = updated
        stateLock.unlock()
    }

    private func snapshot() -> (SettingsSnapshot, [ScreenInfo]) {
        stateLock.lock()
        let current = (settings, screens)
        stateLock.unlock()
        return current
    }

    private func setModeActive(_ active: Bool) {
        stateLock.lock()
        modeIsActive = active
        stateLock.unlock()
    }

    private func setDragActive(_ active: Bool) {
        stateLock.lock()
        dragIsActive = active
        stateLock.unlock()
    }

    private func acceptsGesture(on window: AXUIElement, ignored: Set<String>) -> Bool {
        guard !ignored.isEmpty else { return true }
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success,
              let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return true }
        return !ignored.contains(bundleID)
    }

    func start() -> Bool {
        if isRunning { return true }
        refreshScreens()
        refreshCachedPreferences()

        let ready = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        var started = false

        stateLock.lock()
        running = true
        tapExited = exited
        stateLock.unlock()

        let thread = Thread { [self] in
            defer { exited.signal() }
            let types: [CGEventType] = [
                .flagsChanged, .mouseMoved,
                .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                .rightMouseDown, .rightMouseDragged, .rightMouseUp
            ]
            let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let createdTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, info in
                    guard let info else { return Unmanaged.passUnretained(event) }
                    let controller = Unmanaged<Controller>.fromOpaque(info).takeUnretainedValue()
                    return controller.receive(type, event: event) ? Unmanaged.passUnretained(event) : nil
                },
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ), let createdSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, createdTap, 0) else {
                ready.signal()
                return
            }

            let runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(runLoop, createdSource, .commonModes)

            stateLock.lock()
            let shouldRun = running
            if shouldRun {
                tap = createdTap
                tapRunLoop = runLoop
            }
            stateLock.unlock()

            if !shouldRun {
                CFRunLoopRemoveSource(runLoop, createdSource, .commonModes)
                CFMachPortInvalidate(createdTap)
                ready.signal()
                return
            }

            started = true
            ready.signal()
            CFRunLoopRun()

            CFRunLoopRemoveSource(runLoop, createdSource, .commonModes)
            CFMachPortInvalidate(createdTap)
            stateLock.lock()
            tap = nil
            tapRunLoop = nil
            stateLock.unlock()
        }
        thread.name = "dev.windowshift.event-tap"
        thread.qualityOfService = .userInteractive
        thread.start()

        ready.wait()
        if !started {
            stateLock.lock()
            running = false
            tapExited = nil
            stateLock.unlock()
            return false
        }
        return true
    }

    func stop() {
        stateLock.lock()
        let wasRunning = running
        running = false
        discreteQueue.removeAll()
        pendingPointer = nil
        modeIsActive = false
        dragIsActive = false
        suppressingRightClick = false
        let runLoop = tapRunLoop
        let exited = tapExited
        tapExited = nil
        stateLock.broadcast()
        stateLock.unlock()

        if let runLoop { CFRunLoopStop(runLoop) }
        if wasRunning, let exited {
            _ = exited.wait(timeout: .now() + 1)
        }
        workerQueue.async { [weak self] in self?.resetWorker() }
    }

    private func receive(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let activeTap = tap
            let active = running
            suppressingRightClick = false
            stateLock.unlock()
            if active, let activeTap {
                CGEvent.tapEnable(tap: activeTap, enable: true)
                // Re-sync modifier state in case a chord was released while disabled.
                let syncedFlags = CGEventSource.flagsState(.combinedSessionState).intersection(Chord.modifiers)
                let point = CGEvent(source: nil)?.location ?? event.location
                enqueueDiscrete(InputEvent(type: .flagsChanged, point: point, modifiers: syncedFlags))
            }
            return true
        }

        let modifiers = event.flags.intersection(Chord.modifiers)
        switch type {
        case .mouseMoved, .leftMouseDragged:
            enqueuePointer(InputEvent(type: type, point: event.location, modifiers: modifiers))
        case .flagsChanged:
            stateLock.lock()
            let interested = running && (modeIsActive || !discreteQueue.isEmpty
                || modifiers == settings.moveFlags || modifiers == settings.resizeFlags)
            stateLock.unlock()
            guard interested else { return true }
            let point = CGEvent(source: nil)?.location ?? event.location
            enqueueDiscrete(InputEvent(type: .flagsChanged, point: point, modifiers: modifiers))
        case .leftMouseDown, .leftMouseUp:
            stateLock.lock()
            let interested = running && (dragIsActive || modeIsActive || settings.edgeSnapping || !discreteQueue.isEmpty)
            stateLock.unlock()
            guard interested else { return true }
            enqueueDiscrete(InputEvent(type: type, point: event.location, modifiers: modifiers))
        case .rightMouseDown:
            stateLock.lock()
            let active = running
            let dragging = dragIsActive
            let hideFlags = settings.hideFlags
            let ignored = settings.ignoredGestureApps
            stateLock.unlock()
            guard active, !dragging, let hideFlags, modifiers == hideFlags,
                  let pid = Windows.hideablePID(at: event.location, ignored: ignored) else { return true }
            stateLock.lock()
            guard running else {
                stateLock.unlock()
                return true
            }
            suppressingRightClick = true
            stateLock.unlock()
            enqueueDiscrete(InputEvent(type: .rightMouseDown, point: event.location, modifiers: modifiers, targetPID: pid))
            return false
        case .rightMouseDragged:
            stateLock.lock()
            let suppress = suppressingRightClick
            stateLock.unlock()
            return !suppress
        case .rightMouseUp:
            stateLock.lock()
            let suppress = suppressingRightClick
            suppressingRightClick = false
            stateLock.unlock()
            return !suppress
        default:
            break
        }
        return true
    }

    private func enqueuePointer(_ event: InputEvent) {
        var needKick = false
        stateLock.lock()
        guard running else {
            stateLock.unlock()
            return
        }
        if event.type == .leftMouseDragged, !dragIsActive, discreteQueue.isEmpty {
            stateLock.unlock()
            return
        }
        if event.type == .mouseMoved, !modeIsActive, discreteQueue.isEmpty,
           event.modifiers != settings.moveFlags, event.modifiers != settings.resizeFlags {
            stateLock.unlock()
            return
        }
        pendingPointer = event
        if !workerActive {
            workerActive = true
            needKick = true
        }
        stateLock.unlock()
        if needKick {
            workerQueue.async { [weak self] in self?.drainEvents() }
        }
    }

    private func enqueueDiscrete(_ event: InputEvent) {
        var needKick = false
        stateLock.lock()
        guard running else {
            stateLock.unlock()
            return
        }
        pendingPointer = nil
        discreteQueue.append(event)
        stateLock.signal()
        if !workerActive {
            workerActive = true
            needKick = true
        }
        stateLock.unlock()
        if needKick {
            workerQueue.async { [weak self] in self?.drainEvents() }
        }
    }

    private func frameIntervalLocked(at point: CGPoint) -> CFTimeInterval {
        let fps = ScreenInfo.containing(point, in: screens)?.maxFPS ?? screens.first?.maxFPS ?? 60
        // Cap at >=120Hz so 60Hz displays don't miss VSync and ProMotion/high-refresh displays stay native.
        return 1.0 / Double(max(120, fps))
    }

    static func nextDeadline(start: CFTimeInterval, end: CFTimeInterval,
                             baseInterval: CFTimeInterval, isResize: Bool) -> CFTimeInterval {
        let elapsed = max(0, end - start)
        let regular = start + baseInterval
        // Fast native apps (< 4ms per AX IPC) stay at full native display cadence.
        guard elapsed > 0.004 else { return regular }
        // Slow apps (e.g. Gecko/Firefox/Zen or heavy Electron) need a brief post-IPC
        // breathing gap so their main RunLoop and GPU compositor can flush frames instead
        // of getting starved by back-to-back synchronous Mach AX RPCs.
        let cooldown: CFTimeInterval
        if isResize {
            cooldown = min(0.045, max(0.012, elapsed * 0.75))
        } else {
            cooldown = min(0.024, max(0.006, elapsed * 0.5))
        }
        return max(regular, end + cooldown)
    }

    private func drainEvents() {
        while true {
            stateLock.lock()
            if !running {
                discreteQueue.removeAll()
                pendingPointer = nil
                workerActive = false
                stateLock.unlock()
                return
            }
            if !discreteQueue.isEmpty {
                let event = discreteQueue.removeFirst()
                let currentSettings = settings
                let currentScreens = screens
                stateLock.unlock()
                handle(event, settings: currentSettings, screens: currentScreens)
                continue
            }
            if let pointer = pendingPointer {
                let interval = frameIntervalLocked(at: pointer.point)
                let remaining = nextPointerTime - CACurrentMediaTime()
                if remaining > 0.0005 {
                    _ = stateLock.wait(until: Date(timeIntervalSinceNow: remaining))
                    stateLock.unlock()
                    continue
                }
                pendingPointer = nil
                let currentSettings = settings
                let currentScreens = screens
                stateLock.unlock()
                let start = CACurrentMediaTime()
                handle(pointer, settings: currentSettings, screens: currentScreens)
                let end = CACurrentMediaTime()
                nextPointerTime = Self.nextDeadline(
                    start: start,
                    end: end,
                    baseInterval: interval,
                    isResize: mode == .resize
                )
                continue
            }
            workerActive = false
            stateLock.unlock()
            return
        }
    }

    private func endGesture() {
        Windows.restoreEnhancedUI(gesture?.enhancedUIApp)
        gesture = nil
    }

    private func resetWorker() {
        endGesture()
        mode = nil
        anchor = nil
        drag = nil
        nextPointerTime = 0
        setModeActive(false)
        setDragActive(false)
        hidePreview()
    }

    private func handle(_ event: InputEvent, settings: SettingsSnapshot, screens: [ScreenInfo]) {
        switch event.type {
        case .flagsChanged:
            updateMode(at: event.point, modifiers: event.modifiers, settings: settings, screens: screens)
        case .mouseMoved:
            updateMode(at: event.point, modifiers: event.modifiers, settings: settings, screens: screens)
            updateGesture(at: event.point, settings: settings, screens: screens)
        case .leftMouseDown:
            resetWorker()
            guard settings.edgeSnapping, let (window, frame) = Windows.at(event.point, maxTitlebarHeight: 64),
                  frame.contains(event.point), event.point.y <= frame.minY + 64,
                  Windows.prepare(window, resizing: true) else { return }
            drag = Drag(window: window, frame: frame)
            setDragActive(true)
        case .leftMouseDragged:
            guard var activeDrag = drag else { return }
            if !activeDrag.moved {
                guard let current = Windows.frame(activeDrag.window), current.origin != activeDrag.frame.origin,
                      current.size == activeDrag.frame.size else { return }
                activeDrag.moved = true
                drag = activeDrag
            }
            showSnap(at: event.point, for: activeDrag.frame, settings: settings, screens: screens)
        case .leftMouseUp:
            if let activeDrag = drag, activeDrag.moved {
                commitSnap(at: event.point, window: activeDrag.window, original: activeDrag.frame,
                           settings: settings, screens: screens)
            }
            resetWorker()
        case .rightMouseDown:
            guard let pid = event.targetPID else { return }
            if let active = gesture {
                if active.mode == .move,
                   hypot(active.lastOrigin.x - active.frame.origin.x,
                         active.lastOrigin.y - active.frame.origin.y) <= 12,
                   active.lastOrigin != active.frame.origin {
                    Windows.move(active.window, to: active.frame.origin)
                }
                endGesture()
            }
            hidePreview()
            anchor = nil
            Windows.hideApp(pid: pid)
        default:
            break
        }
    }

    private func updateMode(at point: CGPoint, modifiers: CGEventFlags,
                            settings: SettingsSnapshot, screens: [ScreenInfo]) {
        guard drag == nil else { return }
        let next: Mode? = modifiers == settings.moveFlags ? .move : modifiers == settings.resizeFlags ? .resize : nil
        guard next != mode else { return }
        if next == nil, var active = gesture {
            if active.mode == .move, snapTarget(point, settings: settings, screens: screens) != nil {
                endGesture()
                commitSnap(at: point, window: active.window, original: active.frame,
                           settings: settings, screens: screens)
            } else {
                applyGesture(&active, at: point, settings: settings, screens: screens, showPreview: false)
                gesture = active
                endGesture()
            }
        } else {
            endGesture()
        }
        hidePreview()
        mode = next
        anchor = next == nil ? nil : point
        setModeActive(next != nil)
    }

    private func updateGesture(at point: CGPoint, settings: SettingsSnapshot, screens: [ScreenInfo]) {
        guard let mode, let start = anchor else { return }
        if gesture == nil {
            guard hypot(point.x - start.x, point.y - start.y) >= 2 else { return }
            let target = Windows.at(start) ?? Windows.at(point)
            // Disarm until the chord changes if there is no eligible window at gesture start.
            guard let (window, frame) = target,
                  acceptsGesture(on: window, ignored: settings.ignoredGestureApps),
                  Windows.prepare(window, resizing: mode == .resize, moving: mode == .move || settings.smartResize) else {
                anchor = nil
                return
            }
            if settings.focusWindow { Windows.focus(window) }
            let neighbors = mode == .move && settings.snapToNearbyWindows
                ? Windows.nearbyFrames(excluding: window, frame: frame) : []
            let enhancedUIApp = Windows.suspendEnhancedUI(for: window)
            gesture = Gesture(mode: mode, window: window, enhancedUIApp: enhancedUIApp, start: start,
                              frame: frame, neighbors: neighbors, lastOrigin: frame.origin, lastSize: frame.size)
        }
        guard var active = gesture else { return }
        applyGesture(&active, at: point, settings: settings, screens: screens, showPreview: true)
        gesture = active
    }

    private func applyGesture(_ gesture: inout Gesture, at point: CGPoint,
                              settings: SettingsSnapshot, screens: [ScreenInfo], showPreview: Bool) {
        let delta = CGPoint(x: point.x - gesture.start.x, y: point.y - gesture.start.y)
        switch gesture.mode {
        case .move:
            let frame = gesture.frame.offsetBy(dx: delta.x, dy: delta.y)
            let rawOrigin = Layout.align(frame, to: gesture.neighbors)
            let origin = CGPoint(x: rawOrigin.x.rounded(), y: rawOrigin.y.rounded())
            if origin != gesture.lastOrigin {
                Windows.move(gesture.window, to: origin)
                gesture.lastOrigin = origin
            }
            if showPreview {
                showSnap(at: point, for: gesture.frame, settings: settings, screens: screens)
            }
        case .resize:
            let proposed = Layout.resize(gesture.frame, from: gesture.start, by: delta, smart: settings.smartResize)
            let targetSize = CGSize(width: proposed.width.rounded(), height: proposed.height.rounded())
            guard targetSize != gesture.lastSize else { return }
            guard Windows.resize(gesture.window, to: targetSize) else { return }
            gesture.lastSize = targetSize
            guard settings.smartResize,
                  gesture.start.x < gesture.frame.midX || gesture.start.y < gesture.frame.midY,
                  let actual = Windows.size(gesture.window) else { return }
            let x = (gesture.start.x < gesture.frame.midX
                ? gesture.frame.maxX - actual.width : gesture.frame.minX).rounded()
            let y = (gesture.start.y < gesture.frame.midY
                ? gesture.frame.maxY - actual.height : gesture.frame.minY).rounded()
            let origin = CGPoint(x: x, y: y)
            if origin != gesture.lastOrigin {
                Windows.move(gesture.window, to: origin)
                gesture.lastOrigin = origin
            }
        }
    }

    private func snapTarget(_ point: CGPoint, settings: SettingsSnapshot,
                            screens: [ScreenInfo]) -> (Layout, ScreenInfo)? {
        guard settings.edgeSnapping, let screen = ScreenInfo.containing(point, in: screens),
              let layout = Layout.snap(at: point, in: screen.quartzFrame) else { return nil }
        return (layout, screen)
    }

    private func showSnap(at point: CGPoint, for original: CGRect,
                          settings: SettingsSnapshot, screens: [ScreenInfo]) {
        guard let (layout, screen) = snapTarget(point, settings: settings, screens: screens) else {
            hidePreview()
            return
        }
        let targetFrame = layout.frame(in: screen.quartzVisibleFrame, window: original, gap: settings.gapSize)
        guard shownPreviewFrame != targetFrame else { return }
        shownPreviewFrame = targetFrame
        DispatchQueue.main.async { [weak self] in self?.preview.show(targetFrame) }
    }

    private func hidePreview() {
        guard shownPreviewFrame != nil else { return }
        shownPreviewFrame = nil
        DispatchQueue.main.async { [weak self] in self?.preview.hide() }
    }

    private func commitSnap(at point: CGPoint, window: AXUIElement, original: CGRect,
                            settings: SettingsSnapshot, screens: [ScreenInfo]) {
        guard let (layout, screen) = snapTarget(point, settings: settings, screens: screens),
              Windows.prepare(window, resizing: true) else { return }
        let visible = screen.quartzVisibleFrame
        place(layout, window: window,
              target: layout.frame(in: visible, window: original, gap: settings.gapSize),
              bounds: visible, previous: original, cycle: 0)
    }

    func perform(_ layout: Layout, on window: AXUIElement? = nil) {
        refreshScreens()
        workerQueue.async { [weak self] in
            self?.performOnWorker(layout, on: window)
        }
    }

    private func performOnWorker(_ layout: Layout, on window: AXUIElement?) {
        let (currentSettings, screens) = snapshot()
        let target = window ?? Windows.focused()
        guard let target, let current = Windows.frame(target),
              let screen = ScreenInfo.best(for: current, in: screens) else { return }
        let resizing = layout != .center
        guard Windows.prepare(target, resizing: resizing) else { return }
        let history = placements.first { CFEqual($0.window, target) }
        if layout == .restore {
            guard let history else { return }
            Windows.apply(history.original, to: target, within: screen.quartzVisibleFrame)
            placements.removeAll { CFEqual($0.window, target) }
            return
        }
        if layout == .nextDisplay || layout == .previousDisplay {
            guard screens.count > 1,
                  let index = screens.firstIndex(where: { $0.quartzFrame == screen.quartzFrame }) else { return }
            let step = layout == .nextDisplay ? 1 : -1
            let destination = screens[(index + step + screens.count) % screens.count].quartzVisibleFrame
            let source = screen.quartzVisibleFrame
            let width = min(current.width, destination.width)
            let height = min(current.height, destination.height)
            let fractionX = min(1, max(0, (current.minX - source.minX) / max(1, source.width - current.width)))
            let fractionY = min(1, max(0, (current.minY - source.minY) / max(1, source.height - current.height)))
            let next = CGRect(x: destination.minX + fractionX * (destination.width - width),
                              y: destination.minY + fractionY * (destination.height - height),
                              width: width, height: height)
            place(layout, window: target, target: next, bounds: destination, previous: current, cycle: 0)
            return
        }
        var cycle = 0
        if layout.cycles, let history, history.layout == layout, close(current, history.applied) {
            cycle = (history.cycle + 1) % 3
        }
        let visible = screen.quartzVisibleFrame
        let frame = layout.frame(in: visible, window: current, cycle: cycle,
                                 gap: currentSettings.gapSize, resizeStep: currentSettings.resizeStep)
        place(layout, window: target, target: frame, bounds: visible, previous: current, cycle: cycle)
    }

    private func place(_ layout: Layout, window: AXUIElement, target: CGRect, bounds: CGRect, previous: CGRect, cycle: Int) {
        let history = placements.first { CFEqual($0.window, window) }
        let original = history.map { close(previous, $0.applied) ? $0.original : previous } ?? previous
        if layout == .center {
            Windows.withEnhancedUISuspended(for: window) { Windows.move(window, to: target.origin) }
        } else {
            Windows.apply(target, to: window, within: bounds, layout: layout)
        }
        guard let applied = Windows.frame(window) else { return }
        placements.removeAll { CFEqual($0.window, window) }
        placements.append(Placement(window: window, original: original, applied: applied, layout: layout, cycle: cycle))
        if placements.count > 64 { placements.removeFirst() }
    }

    private func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2
            && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }
}

private final class SnapPreview {
    private var panel: NSPanel?
    private var shownFrame: CGRect?

    func show(_ quartzFrame: CGRect) {
        if shownFrame == quartzFrame { return }
        shownFrame = quartzFrame
        let frame = NSScreen.flipped(quartzFrame).insetBy(dx: 4, dy: 4)
        if panel == nil {
            let newPanel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = false
            newPanel.ignoresMouseEvents = true
            newPanel.level = .floating
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let fill = NSView()
            fill.wantsLayer = true
            fill.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.23).cgColor
            fill.layer?.borderColor = NSColor.controlAccentColor.cgColor
            fill.layer?.borderWidth = 2
            fill.layer?.cornerRadius = 10
            newPanel.contentView = fill
            panel = newPanel
        }
        panel?.setFrame(frame, display: true)
        panel?.orderFrontRegardless()
    }

    func hide() {
        guard shownFrame != nil else { return }
        shownFrame = nil
        panel?.orderOut(nil)
    }
}
