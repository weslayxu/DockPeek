import ApplicationServices
import Cocoa

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let dockWatcher = DockWatcher()
    private let previewPanel = PreviewPanel()
    private let captureManager = LiveCaptureManager()
    private lazy var settingsController = SettingsWindowController()
    private var statusItem: NSStatusItem?
    private var active: HoveredDockApp?
    private var snapshot: [PreviewWindowInfo] = []
    private var refreshTask: Task<Void, Never>?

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

        dockWatcher.onHoverApp = { [weak self] hovered, windows in
            self?.present(hovered, windows)
        }

        dockWatcher.onLeaveDockAndPanel = { [weak self] in
            self?.dismissPreview()
        }

        previewPanel.onWindowActivated = { [weak self] info in
            self?.dismissPreview()
            WindowFinder.activate(window: info)
        }

        previewPanel.onCloseRequest = { [weak self] info in
            Task { @MainActor in
                let pressed = await Task.detached { WindowFinder.close(window: info) }.value
                guard pressed, let self, self.active?.app == info.app else { return }
                // A successful press may only open a save sheet. Rescan instead of removing the card.
                self.scheduleRefresh(after: .milliseconds(150))
            }
        }
        previewPanel.onCardHover = { [weak self] id in self?.captureManager.hoveredID = id }
        previewPanel.onViewportChanged = { [weak self] in self?.updateCapture() }

        dockWatcher.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        captureManager.stopAll()
        dockWatcher.stop()
    }

    private func present(_ hovered: HoveredDockApp, _ windows: [PreviewWindowInfo]) {
        guard !windows.isEmpty else { dismissPreview(); return }
        let changed = active?.app != hovered.app || active?.screen != hovered.screen
            || !snapshot.elementsEqual(windows, by: { $0.hasSameCardLayout($1) })
        active = hovered
        snapshot = windows
        if changed {
            previewPanel.show(windows: windows, hovered: hovered)
            dockWatcher.beginDismissMonitoring()
            updateCapture()
        } else {
            previewPanel.refreshTitles(windows)
        }
        scheduleRefresh(after: .seconds(1))
    }

    private func updateCapture() {
        guard let active else { return }
        captureManager.update(targets: previewPanel.visibleTargets, backingScaleFactor: active.screen.backingScaleFactor)
    }

    private func scheduleRefresh(after delay: Duration) {
        refreshTask?.cancel()
        guard let active else { return }
        refreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            let windows = await WindowFinder.scan(active.app)
            guard !Task.isCancelled, let self else { return }
            self.dockWatcher.updateSnapshot(pid: active.app.processIdentifier, windows: windows)
            self.present(active, windows)
        }
    }

    private func dismissPreview() {
        refreshTask?.cancel()
        active = nil
        snapshot = []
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
        let axOptions = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let axGranted = AXIsProcessTrustedWithOptions(axOptions)
        let screenGranted = CGPreflightScreenCaptureAccess()
        if !axGranted || !screenGranted {
            settingsController.show(permissions: true)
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
