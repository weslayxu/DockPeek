import ApplicationServices
import Cocoa
import QuartzCore

struct HoveredDockApp {
    let app: NSRunningApplication
    /// Dock icon frame in AppKit screen coordinates (origin bottom-left).
    let iconFrame: CGRect
    let dockPosition: DockPosition
    let screen: NSScreen
}

private func dockSelectedChildrenCallback(
    observer _: AXObserver,
    element _: AXUIElement,
    notification _: CFString,
    context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    let watcher = Unmanaged<DockWatcher>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        watcher.handleSelectionChanged()
    }
}

private func dockClickEventTapCallback(
    proxy _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let watcher = Unmanaged<DockWatcher>.fromOpaque(userInfo).takeUnretainedValue()
    // The tap source is installed exclusively on the main run loop. Keep the borrowed event synchronous.
    nonisolated(unsafe) let borrowed = event
    let forward = MainActor.assumeIsolated {
        watcher.handleClickEvent(type: type, event: borrowed) != nil
    }
    return forward ? Unmanaged.passUnretained(event) : nil
}

@MainActor
final class DockWatcher {
    var onHoverApp: ((HoveredDockApp, [PreviewWindowInfo]) -> Void)?
    private var selectedWindows: [PreviewWindowInfo] = []
    private var scanTask: Task<Void, Never>?
    private var pendingHover: Task<Void, Never>?
    private var holdTimer: DispatchWorkItem?

    func updateSnapshot(pid: pid_t, windows: [PreviewWindowInfo]) {
        guard cachedSelectedApp?.app.processIdentifier == pid else { return }
        selectedWindows = windows
    }
    var onLeaveDockAndPanel: (() -> Void)?
    /// Current preview panel frame in AppKit coordinates, queried when deciding whether to hide.
    var panelFrameProvider: (() -> CGRect?)?
    /// Current number of preview cards shown. Safe-triangle protection activates only when > 1.
    var windowCountProvider: (() -> Int)?

    private static let syntheticEventMarker: Int64 = 0x4450_454B // "DPEK"
    private let dragThreshold: CGFloat = 4.0

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var heldMouseDown: CGEvent?
    private var heldMouseDownLocation: CGPoint = .zero
    private var heldHoveredApp: HoveredDockApp?

    // Pure in-memory caches used by CGEventTap so leftMouseDown never blocks on AX IPC or full window scans.
    private var cachedDockListFrameAX: CGRect?
    private var cachedSelectedIconFrameAX: CGRect?
    private var cachedSelectedApp: HoveredDockApp?

    private let dockBundleID = "com.apple.dock"
    private var hoverDebounceInterval: TimeInterval { Double(AppSettings.shared.hoverDelayMs) / 1000.0 }
    private var hideDelayInterval: TimeInterval { Double(AppSettings.shared.hideDelayMs) / 1000.0 }

    private var axObserver: AXObserver?
    private var dockListElement: AXUIElement?
    private var dockPID: pid_t?
    private var healthTimer: Timer?

    private var hideWorkItem: DispatchWorkItem?
    private var lastHoveredPID: pid_t?
    private var activeDockItemFrame: CGRect?
    private var cachedDockListFrame: CGRect?
    private var activeDockPosition: DockPosition = .bottom
    private var lastPointerLocation: CGPoint?
    private var lastPointerTimestamp: TimeInterval = 0
    private var lastTowardPanelTime: TimeInterval = 0

    // Mouse monitors exist ONLY while the preview panel is active -> 0% idle overhead.
    private var dismissalTimer: Timer?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?

    func start() {
        setupObserverIfNeeded()
        // Lightweight health check only to re-attach if Dock restarts or AX permission is newly granted.
        healthTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkHealth()
            }
        }
    }

    func stop() {
        healthTimer?.invalidate()
        healthTimer = nil
        pendingHover?.cancel()
        pendingHover = nil
        cancelHideWorkItem()
        stopDismissMonitoring()
        teardownObserver()
    }

    func beginDismissMonitoring() {
        refreshCachedDockListFrame()
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
        // A fast move into another application or our settings window can miss the
        // final mouseMoved event. Recheck in common modes only while a preview is up.
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.dismissalTimer != nil else { return }
                self.checkPointer(NSEvent.mouseLocation)
            }
        }
        timer.tolerance = 0.012
        RunLoop.main.add(timer, forMode: .common)
        dismissalTimer = timer
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor in
                self?.handlePointerEvent(event)
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.handlePointerEvent(event)
            return event
        }
    }

    func stopDismissMonitoring() {
        dismissalTimer?.invalidate()
        dismissalTimer = nil
        cancelHideWorkItem()
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
        lastHoveredPID = nil
        activeDockItemFrame = nil
        cachedDockListFrame = nil
        lastPointerLocation = nil
        lastTowardPanelTime = 0
    }

    private func cancelHideWorkItem() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func refreshCachedDockListFrame() {
        if let list = dockListElement, let listFrameAX = Self.frame(of: list) {
            cachedDockListFrameAX = listFrameAX.insetBy(dx: -6, dy: -6)
            cachedDockListFrame = Self.convertAXRectToAppKit(listFrameAX).insetBy(dx: -6, dy: -6)
        } else {
            cachedDockListFrameAX = nil
            cachedDockListFrame = nil
        }
    }

    private func checkHealth() {
        guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: dockBundleID).first else {
            teardownObserver()
            return
        }
        if dockPID != dockApp.processIdentifier || axObserver == nil {
            teardownObserver()
            setupObserverIfNeeded()
        }
    }

    private func setupObserverIfNeeded() {
        guard AXIsProcessTrusted() else { return }
        guard let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: dockBundleID).first else {
            return
        }

        let pid = dockApp.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        guard let listElement = Self.children(of: appElement).first(where: { Self.role(of: $0) == kAXListRole }) else {
            return
        }

        var observer: AXObserver?
        guard AXObserverCreate(pid, dockSelectedChildrenCallback, &observer) == .success, let observer else {
            return
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let err = AXObserverAddNotification(observer, listElement, kAXSelectedChildrenChangedNotification as CFString, context)
        guard err == .success else { return }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)

        self.axObserver = observer
        self.dockListElement = listElement
        self.dockPID = pid
        setupEventTapIfNeeded()
    }

    private func setupEventTapIfNeeded() {
        guard eventTap == nil, AXIsProcessTrusted() else { return }
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: dockClickEventTapCallback,
            userInfo: context
        ) else { return }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source
    }

    private func teardownEventTap() {
        holdTimer?.cancel()
        heldMouseDown = nil
        heldHoveredApp = nil
        if let source = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        eventTapSource = nil
        eventTap = nil
    }

    fileprivate func handleClickEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            holdTimer?.cancel()
            heldMouseDown = nil
            heldHoveredApp = nil
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Ignore our own replayed events.
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventMarker {
            return Unmanaged.passUnretained(event)
        }

        guard AppSettings.shared.clickToShowPreview else {
            replayHeldMouseDownIfNeeded()
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .leftMouseDown:
            holdTimer?.cancel()
            heldMouseDown = nil
            heldHoveredApp = nil

            // Skip immediately if modifiers are pressed (preserve Cmd+click reveal in Finder, etc.).
            let blockedMods: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            if !event.flags.intersection(blockedMods).isEmpty {
                return Unmanaged.passUnretained(event)
            }

            // Pure in-memory hit test — zero AX IPC and zero window enumeration inside the event tap callback.
            guard let listRectAX = cachedDockListFrameAX,
                  listRectAX.contains(event.location),
                  let iconRectAX = cachedSelectedIconFrameAX,
                  iconRectAX.insetBy(dx: -4, dy: -4).contains(event.location),
                  let hovered = cachedSelectedApp,
                  selectedWindows.count >= 2
            else {
                return Unmanaged.passUnretained(event)
            }

            guard let copy = event.copy() else { return Unmanaged.passUnretained(event) }
            heldMouseDown = copy
            let timer = DispatchWorkItem { [weak self] in
                self?.pendingHover?.cancel()
                self?.replayHeldMouseDownIfNeeded()
            }
            holdTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: timer)
            heldMouseDownLocation = event.location
            heldHoveredApp = hovered
            return nil

        case .leftMouseDragged:
            guard heldMouseDown != nil else {
                return Unmanaged.passUnretained(event)
            }
            let dx = event.location.x - heldMouseDownLocation.x
            let dy = event.location.y - heldMouseDownLocation.y
            if hypot(dx, dy) >= dragThreshold {
                // Replay original mouseDown followed by this drag event so macOS receives a valid drag sequence.
                replayHeldMouseDownAndEvent(event)
            }
            // Swallow drags below threshold so Dock never sees a mouseDragged without a preceding mouseDown.
            return nil

        case .leftMouseUp:
            guard let hovered = heldHoveredApp else {
                return Unmanaged.passUnretained(event)
            }
            guard cachedSelectedApp?.app == hovered.app, selectedWindows.count >= 2 else {
                replayHeldMouseDownAndEvent(event)
                return nil
            }
            holdTimer?.cancel()
            heldMouseDown = nil
            heldHoveredApp = nil
            pendingHover?.cancel()

            let snapshot = selectedWindows
            DispatchQueue.main.async { [weak self] in
                guard let self, self.cachedSelectedApp?.app == hovered.app else { return }
                self.lastHoveredPID = hovered.app.processIdentifier
                self.activeDockItemFrame = hovered.iconFrame
                self.activeDockPosition = hovered.dockPosition
                self.refreshCachedDockListFrame()
                self.onHoverApp?(hovered, snapshot)
            }
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func replayHeldMouseDownIfNeeded() {
        guard let mouseDown = heldMouseDown else { return }
        holdTimer?.cancel()
        heldMouseDown = nil
        heldHoveredApp = nil
        mouseDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        mouseDown.post(tap: .cgSessionEventTap)
    }

    private func replayHeldMouseDownAndEvent(_ trailingEvent: CGEvent) {
        replayHeldMouseDownIfNeeded()
        if let copy = trailingEvent.copy() {
            copy.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
            copy.post(tap: .cgSessionEventTap)
        }
    }

    private func teardownObserver() {
        pendingHover?.cancel()
        scanTask?.cancel()
        teardownEventTap()
        cachedDockListFrameAX = nil
        cachedSelectedIconFrameAX = nil
        cachedSelectedApp = nil
        selectedWindows = []
        if let observer = axObserver, let list = dockListElement {
            AXObserverRemoveNotification(observer, list, kAXSelectedChildrenChangedNotification as CFString)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        dockListElement = nil
        dockPID = nil
    }

    func handleSelectionChanged() {
        scanTask?.cancel()
        pendingHover?.cancel()
        guard let selected = selectedDockItem() else {
            cachedSelectedIconFrameAX = nil
            cachedSelectedApp = nil
            selectedWindows = []
            scheduleHideIfOutside()
            return
        }

        guard Self.subrole(of: selected) == "AXApplicationDockItem" else {
            cachedSelectedIconFrameAX = nil
            cachedSelectedApp = nil
            selectedWindows = []
            scheduleHideIfOutside()
            return
        }

        guard let app = resolveRunningApplication(for: selected),
              let iconFrameAX = Self.frame(of: selected)
        else {
            cachedSelectedIconFrameAX = nil
            cachedSelectedApp = nil
            selectedWindows = []
            scheduleHideIfOutside()
            return
        }

        let position = PrivateAPIs.dockPosition()
        let iconFrame = Self.convertAXRectToAppKit(iconFrameAX)
        let screen = Self.screenContaining(rect: iconFrame) ?? NSScreen.main ?? NSScreen.screens[0]

        let hovered = HoveredDockApp(
            app: app,
            iconFrame: iconFrame,
            dockPosition: position,
            screen: screen
        )

        cancelHideWorkItem()
        // Refresh unified in-memory cache (same WindowFinder rules as hover preview).
        refreshCachedDockListFrame()
        cachedSelectedIconFrameAX = iconFrameAX
        if cachedSelectedApp?.app != app { selectedWindows = [] }
        cachedSelectedApp = hovered
        let scan = Task { @MainActor [weak self] in
            let windows = await WindowFinder.scan(app)
            guard !Task.isCancelled else { return }
            self?.updateSnapshot(pid: app.processIdentifier, windows: windows)
        }
        scanTask = scan

        // Do NOT rebuild cards or restart SCStream if we are already previewing this exact app.
        if lastHoveredPID == app.processIdentifier && panelFrameProvider?() != nil {
            activeDockItemFrame = iconFrame
            activeDockPosition = position
            return
        }

        // Determine hover / cross-icon switch delay.
        // - Single-window previews sit directly above the icon -> keep snappy switching.
        // - Multi-window previews expand wide -> if pointer is inside the wide Safe Trapezoid
        //   AND recently moving toward the panel, lock hard (wait 0.55s idle on new icon before switching).
        let delay: TimeInterval
        let isSwitching = (lastHoveredPID != nil && lastHoveredPID != app.processIdentifier && panelFrameProvider?() != nil)
        if isSwitching {
            let count = windowCountProvider?() ?? 0
            let now = CACurrentMediaTime()
            let movingTowardRecently = (now - lastTowardPanelTime) < 0.35
            if count > 1, isPointInsideSafeZoneCone(DockObserverMath.mouseLocation(), panelFrame: panelFrameProvider?(), windowCount: count) {
                delay = movingTowardRecently ? 0.65 : 0.42
            } else if count > 1 {
                delay = max(hoverDebounceInterval, 0.22)
            } else {
                delay = max(hoverDebounceInterval, 0.08)
            }
        } else {
            delay = hoverDebounceInterval
        }

        pendingHover = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await scan.value
            guard !Task.isCancelled, let self, self.cachedSelectedApp?.app == app else { return }
            self.lastHoveredPID = app.processIdentifier
            self.activeDockItemFrame = iconFrame
            self.activeDockPosition = position
            self.onHoverApp?(hovered, self.selectedWindows)
        }
    }

    private func handlePointerEvent(_ event: NSEvent) {
        guard dismissalTimer != nil else { return }
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            let loc = NSEvent.mouseLocation
            if let panelFrame = panelFrameProvider?(), panelFrame.contains(loc) {
                return
            }
            pendingHover?.cancel()
            stopDismissMonitoring()
            onLeaveDockAndPanel?()
            return
        }

        let loc = NSEvent.mouseLocation
        trackPointerDirection(loc)
        checkPointer(loc)
    }

    private func checkPointer(_ loc: CGPoint) {
        if isPointerInSafeZone(loc) {
            cancelHideWorkItem()
        } else {
            scheduleHideIfOutside()
        }
    }

    private func trackPointerDirection(_ loc: CGPoint) {
        let now = CACurrentMediaTime()
        defer {
            lastPointerLocation = loc
            lastPointerTimestamp = now
        }
        guard let prev = lastPointerLocation else { return }
        let dx = loc.x - prev.x
        let dy = loc.y - prev.y
        let towardPanel: Bool
        switch activeDockPosition {
        case .left: towardPanel = dx > 0.5
        case .right: towardPanel = dx < -0.5
        case .top: towardPanel = dy < -0.5
        case .bottom, .unknown: towardPanel = dy > 0.5
        }
        if towardPanel {
            lastTowardPanelTime = now
            // Cancel any pending accidental icon-switch timer while actively aiming toward the preview strip.
            if let count = windowCountProvider?(), count > 1,
               isPointInsideSafeZoneCone(loc, panelFrame: panelFrameProvider?(), windowCount: count) {
                pendingHover?.cancel()
            }
        }
    }

    private func isPointerInSafeZone(_ point: NSPoint) -> Bool {
        if let panelFrame = panelFrameProvider?() {
            let expandedPanel = panelFrame.insetBy(dx: -8, dy: -8)
            if expandedPanel.contains(point) {
                return true
            }
            // Bridge gap between dock icon and preview panel so moving cursor into panel won't flicker-dismiss.
            if let iconFrame = activeDockItemFrame {
                let bridge = iconFrame.union(panelFrame)
                if bridge.contains(point) {
                    return true
                }
            }
        }

        // Pure in-memory hit test — zero cross-process AX IPC during pointer movement.
        if let dockRect = cachedDockListFrame, dockRect.contains(point) {
            return true
        }
        return false
    }

    /// Extra-wide Safe Trapezoid aiming zone scaled by panel width & window count so diagonal moves
    /// across 1-3 neighboring icons toward outer preview cards stay locked.
    private func isPointInsideSafeZoneCone(_ point: CGPoint, panelFrame: CGRect?, windowCount: Int) -> Bool {
        guard let panelFrame, let iconFrame = activeDockItemFrame else { return false }
        let span = activeDockPosition == .left || activeDockPosition == .right ? panelFrame.height : panelFrame.width
        let basePad = max(iconFrame.width * 1.2, min(span * 0.35, 220))
        let panelPad = max(36, min(80, CGFloat(windowCount) * 14))

        let p1: CGPoint
        let p2: CGPoint
        let p3: CGPoint
        let p4: CGPoint
        switch activeDockPosition {
        case .left:
            p1 = CGPoint(x: iconFrame.midX, y: iconFrame.minY - basePad)
            p2 = CGPoint(x: iconFrame.midX, y: iconFrame.maxY + basePad)
            p3 = CGPoint(x: panelFrame.minX, y: panelFrame.maxY + panelPad)
            p4 = CGPoint(x: panelFrame.minX, y: panelFrame.minY - panelPad)
        case .right:
            p1 = CGPoint(x: iconFrame.midX, y: iconFrame.minY - basePad)
            p2 = CGPoint(x: iconFrame.midX, y: iconFrame.maxY + basePad)
            p3 = CGPoint(x: panelFrame.maxX, y: panelFrame.maxY + panelPad)
            p4 = CGPoint(x: panelFrame.maxX, y: panelFrame.minY - panelPad)
        case .top:
            p1 = CGPoint(x: iconFrame.minX - basePad, y: iconFrame.midY)
            p2 = CGPoint(x: iconFrame.maxX + basePad, y: iconFrame.midY)
            p3 = CGPoint(x: panelFrame.maxX + panelPad, y: panelFrame.maxY)
            p4 = CGPoint(x: panelFrame.minX - panelPad, y: panelFrame.maxY)
        case .bottom, .unknown:
            p1 = CGPoint(x: iconFrame.minX - basePad, y: iconFrame.midY)
            p2 = CGPoint(x: iconFrame.maxX + basePad, y: iconFrame.midY)
            p3 = CGPoint(x: panelFrame.maxX + panelPad, y: panelFrame.minY)
            p4 = CGPoint(x: panelFrame.minX - panelPad, y: panelFrame.minY)
        }
        return DockObserverMath.point(point, inTriangle: p1, p2, p3)
            || DockObserverMath.point(point, inTriangle: p1, p3, p4)
    }

    private func scheduleHideIfOutside() {
        // Keep the existing countdown running so continuous pointer movement outside
        // the safe zone never postpones dismissal indefinitely.
        guard hideWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWorkItem = nil
            let loc = NSEvent.mouseLocation
            if !self.isPointerInSafeZone(loc) {
                self.pendingHover?.cancel()
                self.stopDismissMonitoring()
                self.onLeaveDockAndPanel?()
            }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + hideDelayInterval, execute: item)
    }

    private func selectedDockItem() -> AXUIElement? {
        guard let list = dockListElement else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(list, kAXSelectedChildrenAttribute as CFString, &value) == .success,
              let items = value as? [AXUIElement]
        else { return nil }
        return items.first
    }

    private func resolveRunningApplication(for dockItem: AXUIElement) -> NSRunningApplication? {
        var urlRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(dockItem, kAXURLAttribute as CFString, &urlRef) == .success,
              let url = (urlRef as? URL) ?? (urlRef as? NSURL)?.absoluteURL
        else { return nil }

        let targetPath = url.standardizedFileURL.path
        let running = NSWorkspace.shared.runningApplications

        if let match = running.first(where: { $0.bundleURL?.standardizedFileURL.path == targetPath }) {
            return match
        }

        if let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier {
            return running.first(where: { $0.bundleIdentifier == bundleID })
        }

        return nil
    }

    // MARK: - AX Helpers

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement]
        else { return [] }
        return children
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func subrole(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef
        else { return nil }

        var pos = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        let posVal = unsafeDowncast(posRef, to: AXValue.self)
        let sizeVal = unsafeDowncast(sizeRef, to: AXValue.self)
        guard AXValueGetValue(posVal, .cgPoint, &pos),
              AXValueGetValue(sizeVal, .cgSize, &size)
        else { return nil }

        return CGRect(origin: pos, size: size)
    }

    /// AX coordinates have origin at top-left of primary screen; AppKit uses bottom-left of primary screen.
    private static func convertAXRectToAppKit(_ axRect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(
            x: axRect.origin.x,
            y: primaryHeight - axRect.origin.y - axRect.height,
            width: axRect.width,
            height: axRect.height
        )
    }

    private static func screenContaining(rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(rect) })
    }
}

private enum DockObserverMath {
    static func mouseLocation() -> CGPoint {
        NSEvent.mouseLocation
    }

    static func point(_ p: CGPoint, inTriangle a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
        let d1 = sign(p, a, b)
        let d2 = sign(p, b, c)
        let d3 = sign(p, c, a)
        let hasNeg = (d1 < 0) || (d2 < 0) || (d3 < 0)
        let hasPos = (d1 > 0) || (d2 > 0) || (d3 > 0)
        return !(hasNeg && hasPos)
    }

    private static func sign(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> CGFloat {
        (p1.x - p3.x) * (p2.y - p3.y) - (p2.x - p3.x) * (p1.y - p3.y)
    }
}
