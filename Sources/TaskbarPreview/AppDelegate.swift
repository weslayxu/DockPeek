import ApplicationServices
import Cocoa

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let dockWatcher = DockWatcher()
    private let previewPanel = PreviewPanel()
    private let captureManager = LiveCaptureManager()
    private let settingsController = SettingsWindowController()
    private var statusItem: NSStatusItem?
    private var activePreviewPID: pid_t?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        requestPermissionsIfNeeded()

        settingsController.onStyleChanged = { [weak self] in
            self?.previewPanel.refreshVisualStyle()
        }

        dockWatcher.panelFrameProvider = { [weak self] in
            guard let self, self.previewPanel.isVisible else { return nil }
            return self.previewPanel.frame
        }

        dockWatcher.windowCountProvider = { [weak self] in
            self?.previewPanel.currentWindowCount ?? 0
        }

        dockWatcher.onHoverApp = { [weak self] hovered in
            self?.handleHover(hovered)
        }

        dockWatcher.onClickMultiWindowApp = { [weak self] hovered in
            self?.handleHover(hovered)
        }

        dockWatcher.onLeaveDockAndPanel = { [weak self] in
            self?.dismissPreview()
        }

        previewPanel.onWindowActivated = { [weak self] info in
            self?.dismissPreview()
            WindowFinder.activate(window: info)
        }

        previewPanel.onWindowClosed = { [weak self] windowID in
            self?.captureManager.stop(windowID: windowID)
            if self?.previewPanel.isVisible == false {
                self?.dockWatcher.stopDismissMonitoring()
            }
        }

        dockWatcher.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        captureManager.stopAll()
        dockWatcher.stop()
    }

    private func handleHover(_ hovered: HoveredDockApp) {
        if activePreviewPID == hovered.app.processIdentifier && previewPanel.isVisible {
            return
        }

        let windows = WindowFinder.windows(for: hovered.app)
        guard !windows.isEmpty else {
            dismissPreview()
            return
        }

        activePreviewPID = hovered.app.processIdentifier
        let targets = previewPanel.show(windows: windows, hovered: hovered)
        dockWatcher.beginDismissMonitoring()
        captureManager.start(
            targets: targets,
            backingScaleFactor: hovered.screen.backingScaleFactor
        )
    }

    private func dismissPreview() {
        activePreviewPID = nil
        dockWatcher.stopDismissMonitoring()
        previewPanel.hideAndClear { [weak self] in
            self?.captureManager.stopAll()
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let symbol = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "TaskbarPreview") {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            let configured = symbol.withSymbolConfiguration(config) ?? symbol
            configured.isTemplate = true
            item.button?.image = configured
            item.button?.imagePosition = .imageOnly
        } else {
            item.button?.title = "◫"
        }
        item.button?.toolTip = "TaskbarPreview"

        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 TaskbarPreview", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
    }

    private func requestPermissionsIfNeeded() {
        let axOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let axGranted = AXIsProcessTrustedWithOptions(axOptions)
        let screenGranted = CGPreflightScreenCaptureAccess()
        if !axGranted || !screenGranted {
            settingsController.show()
        }
    }

    @objc private func openSettings() {
        settingsController.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

@main
struct TaskbarPreviewMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
