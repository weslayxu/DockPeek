import ApplicationServices
import Cocoa

// MARK: - Dock Orientation (CoreDock Private API)

enum DockPosition {
    case top
    case bottom
    case left
    case right
    case unknown
}

@_silgen_name("CoreDockGetOrientationAndPinning")
private func CoreDockGetOrientationAndPinning(
    _ outOrientation: UnsafeMutablePointer<Int32>,
    _ outPinning: UnsafeMutablePointer<Int32>
)

// MARK: - Accessibility Private API

@_silgen_name("_AXUIElementGetWindow")
@discardableResult
func _AXUIElementGetWindow(_ axUiElement: AXUIElement, _ wid: inout CGWindowID) -> AXError

// MARK: - SkyLight / CGS Private APIs

typealias CGSConnectionID = UInt32
typealias CGSWindowCount = UInt32
typealias CGSSpaceID = UInt64
typealias CGSSpaceMask = UInt64

/// kCGSSpaceIncludesCurrent | kCGSSpaceIncludesOthers | kCGSSpaceIncludesUser
/// Wider masks return empty results for windows on other Spaces.
let kCGSAllSpacesMask: CGSSpaceMask = 7

struct CGSWindowCaptureOptions: OptionSet {
    let rawValue: UInt32
    static let ignoreGlobalClipShape = CGSWindowCaptureOptions(rawValue: 1 << 11)
    static let nominalResolution = CGSWindowCaptureOptions(rawValue: 1 << 9)
    static let bestResolution = CGSWindowCaptureOptions(rawValue: 1 << 8)
    static let fullSize = CGSWindowCaptureOptions(rawValue: 1 << 19)
}

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSHWCaptureWindowList")
func CGSHWCaptureWindowList(
    _ cid: CGSConnectionID,
    _ windowList: UnsafePointer<UInt32>,
    _ count: CGSWindowCount,
    _ options: CGSWindowCaptureOptions
) -> CFArray?

@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(
    _ cid: CGSConnectionID,
    _ mask: CGSSpaceMask,
    _ windowIDs: CFArray
) -> CFArray?

@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> CFArray?

enum PrivateAPIs {
    static func dockPosition() -> DockPosition {
        var orientation: Int32 = 0
        var pinning: Int32 = 0
        CoreDockGetOrientationAndPinning(&orientation, &pinning)
        switch orientation {
        case 1: return .top
        case 2: return .bottom
        case 3: return .left
        case 4: return .right
        default: return .unknown
        }
    }

    /// Synchronous low-resolution placeholder frame via SkyLight.
    /// Zero CPU scaling and zero alpha readback.
    static func capturePlaceholderImage(windowID: CGWindowID) -> CGImage? {
        let cid = CGSMainConnectionID()
        var wid = UInt32(windowID)
        let options: CGSWindowCaptureOptions = [
            .ignoreGlobalClipShape,
            .fullSize,
            .nominalResolution
        ]
        guard let result = CGSHWCaptureWindowList(cid, &wid, 1, options) as? [CGImage] else {
            return nil
        }
        return result.first
    }

    static func spaces(for windowID: CGWindowID) -> [CGSSpaceID] {
        let cid = CGSMainConnectionID()
        let ids = [NSNumber(value: windowID)] as CFArray
        guard let spaces = CGSCopySpacesForWindows(cid, kCGSAllSpacesMask, ids) as? [NSNumber] else {
            return []
        }
        return spaces.map { $0.uint64Value }
    }

    static func activeSpaceIDs() -> Set<CGSSpaceID> {
        let cid = CGSMainConnectionID()
        guard let displays = CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]] else {
            return []
        }
        var active = Set<CGSSpaceID>()
        for display in displays {
            if let current = display["Current Space"] as? [String: Any],
               let id = current["id64"] as? NSNumber {
                active.insert(id.uint64Value)
            }
        }
        return active
    }
}
