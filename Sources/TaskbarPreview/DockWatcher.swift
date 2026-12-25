import ApplicationServices
import Cocoa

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

@MainActor
final class DockWatcher {
    var onHoverApp: ((HoveredDockApp) -> Void)?
    var onLeaveDockAndPanel: (() -> Void)?
    /// Current preview panel frame in AppKit coordinates, queried when deciding whether to hide.
    var panelFrameProvider: (() -> CGRect?)?
    /// Current number of preview cards shown. Safe-triangle protection activates only when > 1.
    var windowCountProvider: (() -> Int)?

    private let dockBundleID = "com.apple.dock"
    private var hoverDebounceInterval: TimeInterval { Double(AppSettings.shared.hoverDelayMs) / 1000.0 }
    private var hideDelayInterval: TimeInterval { Double(AppSettings.shared.hideDelayMs) / 1000.0 }

    private var axObserver: AXObserver?
    private var dockListElement: AXUIElement?
    private var dockPID: pid_t?
    private var healthTimer: Timer?

    private var hoverWorkItem: DispatchWorkItem?
    private var hideWorkItem: DispatchWorkItem?
    private var lastHoveredPID: pid_t?
    private var activeDockItemFrame: CGRect?
    private var cachedDockListFrame: CGRect?
    private var activeDockPosition: DockPosition = .bottom

    // Mouse monitors exist ONLY while the preview panel is active -> 0% idle overhead.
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
        hoverWorkItem?.cancel()
        hideWorkItem?.cancel()
        stopDismissMonitoring()
        teardownObserver()
    }

    func beginDismissMonitoring() {
        refreshCachedDockListFrame()
        guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor in
                self?.handlePointerEvent(event)
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.handlePointerEvent(event)
            return event
        }
    }

    func stopDismissMonitoring() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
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
    }

    private func refreshCachedDockListFrame() {
        if let list = dockListElement, let listFrameAX = Self.frame(of: list) {
            cachedDockListFrame = Self.convertAXRectToAppKit(listFrameAX).insetBy(dx: -6, dy: -6)
        } else {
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
    }

    private func teardownObserver() {
        if let observer = axObserver, let list = dockListElement {
            AXObserverRemoveNotification(observer, list, kAXSelectedChildrenChangedNotification as CFString)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        dockListElement = nil
        dockPID = nil
    }

    fileprivate func handleSelectionChanged() {
        hoverWorkItem?.cancel()
        hideWorkItem?.cancel()

        guard let selected = selectedDockItem() else {
            scheduleHideIfOutside()
            return
        }

        guard Self.subrole(of: selected) == "AXApplicationDockItem" else {
            scheduleHideIfOutside()
            return
        }

        guard let app = resolveRunningApplication(for: selected),
              let iconFrameAX = Self.frame(of: selected)
        else {
            scheduleHideIfOutside()
            return
        }

        let position = PrivateAPIs.dockPosition()
        let iconFrame = Self.convertAXRectToAppKit(iconFrameAX)

        // Do NOT rebuild cards or restart SCStream if we are already previewing this exact app.
        if lastHoveredPID == app.processIdentifier && panelFrameProvider?() != nil {
            activeDockItemFrame = iconFrame
            activeDockPosition = position
            refreshCachedDockListFrame()
            return
        }

        let screen = Self.screenContaining(rect: iconFrame) ?? NSScreen.main ?? NSScreen.screens[0]

        let hovered = HoveredDockApp(
            app: app,
            iconFrame: iconFrame,
            dockPosition: position,
            screen: screen
        )

        // Determine hover / cross-icon switch delay.
        // - Single-window previews sit directly above the icon -> keep snappy switching.
        // - Multi-window previews expand wide -> raise debounce and apply Safe Triangle diagonal-aiming protection.
        let delay: TimeInterval
        let isSwitching = (lastHoveredPID != nil && lastHoveredPID != app.processIdentifier && panelFrameProvider?() != nil)
        if isSwitching {
            let count = windowCountProvider?() ?? 0
            if count > 1, isPointInsideSafeTriangle(DockObserverMath.mouseLocation(), panelFrame: panelFrameProvider?()) {
                delay = 0.34
            } else if count > 1 {
                delay = max(hoverDebounceInterval, 0.18)
            } else {
                delay = max(hoverDebounceInterval, 0.08)
            }
        } else {
            delay = hoverDebounceInterval
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lastHoveredPID = app.processIdentifier
            self.activeDockItemFrame = iconFrame
            self.activeDockPosition = position
            self.refreshCachedDockListFrame()
            self.onHoverApp?(hovered)
        }
        hoverWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func handlePointerEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            let loc = NSEvent.mouseLocation
            if let panelFrame = panelFrameProvider?(), panelFrame.contains(loc) {
                return
            }
            hoverWorkItem?.cancel()
            stopDismissMonitoring()
            onLeaveDockAndPanel?()
            return
        }

        let loc = NSEvent.mouseLocation
        if isPointerInSafeZone(loc) {
            hideWorkItem?.cancel()
            hideWorkItem = nil
        } else {
            scheduleHideIfOutside()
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

    private func isPointInsideSafeTriangle(_ point: CGPoint, panelFrame: CGRect?) -> Bool {
        guard let panelFrame, let iconFrame = activeDockItemFrame else { return false }
        let apex = CGPoint(x: iconFrame.midX, y: iconFrame.midY)
        let cornerA: CGPoint
        let cornerB: CGPoint
        switch activeDockPosition {
        case .left:
            cornerA = CGPoint(x: panelFrame.minX, y: panelFrame.minY)
            cornerB = CGPoint(x: panelFrame.minX, y: panelFrame.maxY)
        case .right:
            cornerA = CGPoint(x: panelFrame.maxX, y: panelFrame.minY)
            cornerB = CGPoint(x: panelFrame.maxX, y: panelFrame.maxY)
        case .top:
            cornerA = CGPoint(x: panelFrame.minX, y: panelFrame.maxY)
            cornerB = CGPoint(x: panelFrame.maxX, y: panelFrame.maxY)
        case .bottom, .unknown:
            cornerA = CGPoint(x: panelFrame.minX, y: panelFrame.minY)
            cornerB = CGPoint(x: panelFrame.maxX, y: panelFrame.minY)
        }
        return DockObserverMath.point(point, inTriangle: apex, cornerA, cornerB)
    }

    private func scheduleHideIfOutside() {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let loc = NSEvent.mouseLocation
            if !self.isPointerInSafeZone(loc) {
                self.hoverWorkItem?.cancel()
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
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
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
