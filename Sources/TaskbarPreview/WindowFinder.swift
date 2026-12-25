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
    private static let minWindowDimension: CGFloat = 60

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
                  bounds.width >= minWindowDimension,
                  bounds.height >= minWindowDimension
            else { continue }

            guard seen.insert(windowID).inserted else { continue }

            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.01 { continue }

            let axEntry = axMap[windowID]
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false

            let isStandardLayer = (layer == 0)
            let isMainFloatingLayer = (layer >= 1 && layer <= 3) && isOnScreen && bounds.width >= 160 && bounds.height >= 120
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
              let closeBtnRef
        else { return false }
        let closeBtn = closeBtnRef as! AXUIElement
        return AXUIElementPerformAction(closeBtn, kAXPressAction as CFString) == .success
    }

    private struct AXWindowEntry {
        let element: AXUIElement
        let title: String?
        let isMinimized: Bool
    }

    private struct AXWindowScan {
        let entries: [CGWindowID: AXWindowEntry]
        let focusedWindowID: CGWindowID?
    }

    private static func axWindowInfo(for pid: pid_t) -> AXWindowScan {
        let appElement = AXUIElementCreateApplication(pid)

        var focusedID: CGWindowID?
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focusedRef {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(focusedRef as! AXUIElement, &wid) == .success, wid != 0 {
                focusedID = wid
            }
        }
        if focusedID == nil {
            var mainRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainRef) == .success,
               let mainRef {
                var wid: CGWindowID = 0
                if _AXUIElementGetWindow(mainRef as! AXUIElement, &wid) == .success, wid != 0 {
                    focusedID = wid
                }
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
            let title: String?
            if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success {
                title = titleRef as? String
            } else {
                title = nil
            }

            var minRef: CFTypeRef?
            let isMinimized: Bool
            if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minRef) == .success,
               let num = minRef as? NSNumber {
                isMinimized = num.boolValue
            } else {
                isMinimized = false
            }

            map[wid] = AXWindowEntry(element: element, title: title, isMinimized: isMinimized)
        }
        return AXWindowScan(entries: map, focusedWindowID: focusedID)
    }
}
