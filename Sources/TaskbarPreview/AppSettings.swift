import Foundation

enum PreviewAppearanceMode: Int {
    case system = 0
    case light = 1
    case dark = 2
}

enum PreviewGlassStyle: Int {
    case regular = 0
    case clear = 1
}

enum PreviewSizeMode: Int {
    case fixed = 0
    case dynamic = 1
}

@MainActor
final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let fps = "previewFPS"
        static let hoverDelayMs = "hoverDelayMs"
        static let previewWidth = "previewWidth"
        static let sizeMode = "sizeMode"
        static let usePrivatePlaceholder = "usePrivatePlaceholder"
        static let hideDelayMs = "hideDelayMs"
        static let animationsEnabled = "animationsEnabled"
        static let appearanceMode = "appearanceMode"
        static let glassStyle = "glassStyle"
        static let clickToShowPreview = "clickToShowPreview"
    }

    var fps: Int32 {
        get {
            let value = defaults.integer(forKey: Keys.fps)
            return value > 0 ? Int32(value) : 15
        }
        set { defaults.set(Int(newValue), forKey: Keys.fps) }
    }

    var hoverDelayMs: Int {
        get {
            defaults.object(forKey: Keys.hoverDelayMs) == nil ? 80 : defaults.integer(forKey: Keys.hoverDelayMs)
        }
        set { defaults.set(max(0, min(500, newValue)), forKey: Keys.hoverDelayMs) }
    }

    var hideDelayMs: Int {
        get {
            defaults.object(forKey: Keys.hideDelayMs) == nil ? 160 : defaults.integer(forKey: Keys.hideDelayMs)
        }
        set { defaults.set(max(50, min(600, newValue)), forKey: Keys.hideDelayMs) }
    }

    /// Thumbnail width in points (slider range 160...380). Height derives cleanly at 16:9.6 (~0.60) ratio in fixed mode.
    var previewWidth: Double {
        get {
            let val = defaults.double(forKey: Keys.previewWidth)
            return val > 0 ? min(max(val, 160), 380) : 236
        }
        set {
            defaults.set(min(max(newValue, 160), 380), forKey: Keys.previewWidth)
        }
    }

    var thumbnailSize: CGSize {
        let w = CGFloat(previewWidth).rounded()
        let h = (w * 0.60).rounded()
        return CGSize(width: w, height: h)
    }

    var cardWidth: CGFloat {
        CGFloat(previewWidth).rounded() + 12
    }

    var sizeMode: PreviewSizeMode {
        get {
            PreviewSizeMode(rawValue: defaults.integer(forKey: Keys.sizeMode)) ?? .fixed
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.sizeMode) }
    }

    var usePrivatePlaceholder: Bool {
        get {
            defaults.object(forKey: Keys.usePrivatePlaceholder) == nil ? true : defaults.bool(forKey: Keys.usePrivatePlaceholder)
        }
        set { defaults.set(newValue, forKey: Keys.usePrivatePlaceholder) }
    }

    var animationsEnabled: Bool {
        get {
            defaults.object(forKey: Keys.animationsEnabled) == nil ? true : defaults.bool(forKey: Keys.animationsEnabled)
        }
        set { defaults.set(newValue, forKey: Keys.animationsEnabled) }
    }

    var appearanceMode: PreviewAppearanceMode {
        get { PreviewAppearanceMode(rawValue: defaults.integer(forKey: Keys.appearanceMode)) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: Keys.appearanceMode) }
    }

    var glassStyle: PreviewGlassStyle {
        get { PreviewGlassStyle(rawValue: defaults.integer(forKey: Keys.glassStyle)) ?? .regular }
        set { defaults.set(newValue.rawValue, forKey: Keys.glassStyle) }
    }

    var clickToShowPreview: Bool {
        get {
            defaults.object(forKey: Keys.clickToShowPreview) == nil ? true : defaults.bool(forKey: Keys.clickToShowPreview)
        }
        set { defaults.set(newValue, forKey: Keys.clickToShowPreview) }
    }
}
