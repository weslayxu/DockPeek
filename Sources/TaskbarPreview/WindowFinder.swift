import ApplicationServices
import Cocoa

struct PreviewWindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let app: NSRunningApplication
    let title: String
    let bounds: CGRect
    let axElement: AXUIElement?
    let isMinimized: Bool
    let isOnActiveSpace: Bool
    let isFocused: Bool
}

enum WindowFinder {
    /// Minimum size for standard / untracked windows to exclude tiny internal helper overlays
    /// (e.g. Gemini's 166x118 and 92x69 auxiliary windows).
    private static let minStandardWidth: CGFloat = 180
    private static let minStandardHeight: CGFloat = 140

    /// Fast, AX-free window count check safe for use inside CGEventTap callbacks.
    /// Avoids blocking system-wide mouse input when a target app is unresponsive.
    static func quickWindowCount(for pid: pid_t) -> Int {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return 0
        }
        var count = 0
        var fallbackFloating = 0
        for entry in list {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= minStandardWidth,
                  bounds.height >= minStandardHeight
            else { continue }

            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }

            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            if layer == 0 && isOnScreen {
                count += 1
            } else if layer >= 1 && layer <= 3 && isOnScreen {
                fallbackFloating += 1
            }
        }
        return count > 0 ? count : fallbackFloating
    }

    static func windows(for app: NSRunningApplication) -> [PreviewWindowInfo] {
        let pid = app.processIdentifier
        let axInfo = axWindowInfo(for: pid)
        let axMap = axInfo.entries
        let focusedID = axInfo.focusedWindowID
        let activeSpaces = PrivateAPIs.activeSpaceIDs()

        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var results: [PreviewWindowInfo] = []
        var fallbackFloating: [PreviewWindowInfo] = []
        var seen = Set<CGWindowID>()

        for entry in list {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= minStandardWidth,
                  bounds.height >= minStandardHeight
            else { continue }

            guard seen.insert(windowID).inserted else { continue }

            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }

            let axEntry = axMap[windowID]
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false

            // Exclude known non-standard auxiliary windows (tooltips, helper panels, floating widgets)
            if let subrole = axEntry?.subrole, subrole != "AXStandardWindow" && subrole != "AXDialog" {
                continue
            }

            let isStandardLayer = (layer == 0)
            let isMainFloatingLayer = (layer >= 1 && layer <= 3) && isOnScreen
            guard isStandardLayer || isMainFloatingLayer else { continue }

            // Keep windows that are either on screen or known to AX (covers minimized & other spaces).
            if !isOnScreen && axEntry == nil {
                continue
            }

            let title = axEntry?.title
                ?? (entry[kCGWindowName as String] as? String)
                ?? app.localizedName
                ?? "Window"

            // Skip per-window CGS Space IPC for windows already confirmed on-screen (always on an active Space).
            let isOnActiveSpace: Bool
            if isOnScreen {
                isOnActiveSpace = true
            } else {
                let spaces = PrivateAPIs.spaces(for: windowID)
                isOnActiveSpace = spaces.isEmpty || !activeSpaces.isDisjoint(with: spaces)
            }

            let info = PreviewWindowInfo(
                id: windowID,
                pid: pid,
                app: app,
                title: title.isEmpty ? (app.localizedName ?? "Window") : title,
                bounds: bounds,
                axElement: axEntry?.element,
                isMinimized: axEntry?.isMinimized ?? false,
                isOnActiveSpace: isOnActiveSpace,
                isFocused: focusedID != nil && windowID == focusedID
            )

            if isStandardLayer {
                results.append(info)
            } else {
                // Only use floating-layer windows (e.g., always-on-top Electron apps like Founder Font)
                // when they are AX-tracked or the app has no standard layer-0 windows.
                fallbackFloating.append(info)
            }
        }

        if results.isEmpty && !fallbackFloating.isEmpty {
            results = fallbackFloating
        } else {
            results.append(contentsOf: fallbackFloating.filter { $0.axElement != nil })
        }

        // Prefer active-space, non-minimized windows first.
        results.sort { lhs, rhs in
            if lhs.isMinimized != rhs.isMinimized {
                return !lhs.isMinimized
            }
            if lhs.isOnActiveSpace != rhs.isOnActiveSpace {
                return lhs.isOnActiveSpace
            }
            return lhs.id < rhs.id
        }

        return results
    }

    static func activate(window: PreviewWindowInfo) {
        if let ax = window.axElement {
            if window.isMinimized {
                AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
        }
        window.app.activate(options: [.activateAllWindows])
    }

    static func close(window: PreviewWindowInfo) -> Bool {
        guard let ax = window.axElement else { return false }
        var closeBtnRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &closeBtnRef) == .success,
              let closeBtnRef,
              CFGetTypeID(closeBtnRef) == AXUIElementGetTypeID()
        else { return false }
        let closeBtn = unsafeDowncast(closeBtnRef, to: AXUIElement.self)
        return AXUIElementPerformAction(closeBtn, kAXPressAction as CFString) == .success
    }

    private struct AXWindowEntry {
        let element: AXUIElement
        let title: String?
        let subrole: String?
        let isMinimized: Bool
    }

    private struct AXWindowScan {
        let entries: [CGWindowID: AXWindowEntry]
        let focusedWindowID: CGWindowID?
    }

    private static func axWindowInfo(for pid: pid_t) -> AXWindowScan {
        let appElement = AXUIElementCreateApplication(pid)
        var focusedID: CGWindowID?

        if let focused = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(focused, &wid) == .success, wid != 0 {
                focusedID = wid
            }
        }
        if focusedID == nil, let main = copyAXElement(appElement, attribute: kAXMainWindowAttribute as CFString) {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(main, &wid) == .success, wid != 0 {
                focusedID = wid
            }
        }

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let elements = windowsRef as? [AXUIElement]
        else { return AXWindowScan(entries: [:], focusedWindowID: focusedID) }

        var map: [CGWindowID: AXWindowEntry] = [:]
        for element in elements {
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(element, &wid) == .success, wid != 0 else { continue }

            var titleRef: CFTypeRef?
            let title = (AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success)
                ? (titleRef as? String)
                : nil

            var subroleRef: CFTypeRef?
            let subrole = (AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success)
                ? (subroleRef as? String)
                : nil

            var minRef: CFTypeRef?
            let isMinimized: Bool
            if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minRef) == .success,
               let num = minRef as? NSNumber {
                isMinimized = num.boolValue
            } else {
                isMinimized = false
            }

            map[wid] = AXWindowEntry(element: element, title: title, subrole: subrole, isMinimized: isMinimized)
        }
        return AXWindowScan(entries: map, focusedWindowID: focusedID)
    }

    private static func copyAXElement(_ parent: AXUIElement, attribute: CFString) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute, &ref) == .success,
              let ref,
              CFGetTypeID(ref) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }
}
