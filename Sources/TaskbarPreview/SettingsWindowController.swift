import ApplicationServices
import Cocoa
import CoreGraphics

@MainActor
final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    var onStyleChanged: (() -> Void)?

    private let fpsValues: [Int32] = [10, 15, 20, 30]

    private let fpsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let hoverSlider = NSSlider(value: 80, minValue: 0, maxValue: 400, target: nil, action: nil)
    private let hoverValueLabel = NSTextField(labelWithString: "80 ms")
    private let sizeSlider = NSSlider(value: 236, minValue: 160, maxValue: 380, target: nil, action: nil)
    private let sizeValueLabel = NSTextField(labelWithString: "236 pt")
    private let sizeModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let appearanceControl = NSSegmentedControl()
    private let glassStylePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let animationSwitch = NSSwitch()
    private let placeholderSwitch = NSSwitch()
    private let clickPreviewSwitch = NSSwitch()

    private let axBadge = PermissionBadgeView()
    private let screenBadge = PermissionBadgeView()
    private var refreshTimer: Timer?

    private let cardCornerRadius: CGFloat = 12
    private let sliderWidth: CGFloat = 160
    private let valueLabelWidth: CGFloat = 86

    private enum Pane: String, CaseIterable {
        case general, appearance, permissions
        var title: String {
            switch self { case .general: "通用"; case .appearance: "外观"; case .permissions: "权限" }
        }
        var symbol: String {
            switch self { case .general: "gearshape"; case .appearance: "circle.lefthalf.filled"; case .permissions: "hand.raised" }
        }
        var identifier: NSToolbarItem.Identifier { .init(rawValue) }
    }

    private var panes: [Pane: NSStackView] = [:]
    private let toolbar = NSToolbar(identifier: "SettingsToolbar")
    private let paneKey = "lastSettingsPane"
    private var selected: Pane = .general

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 508, height: 320),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.toolbarStyle = .preference
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        window.delegate = self
        buildUI()
        loadValues()
        select(Pane(rawValue: UserDefaults.standard.string(forKey: paneKey) ?? "") ?? .general)
        if !window.setFrameUsingName("PreviewSettings", force: false) { window.center() }
        window.setFrameAutosaveName("PreviewSettings")
    }

    required init?(coder: NSCoder) { nil }

    func show(permissions: Bool = false) {
        loadValues()
        if permissions { select(.permissions) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshPermissions()
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func refreshPermissions() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard selected == .permissions, window?.isVisible == true else { return }
        updatePermissionLabels()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePermissionLabels() }
        }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = Pane(rawValue: id.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = pane.title
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
        item.target = self
        item.action = #selector(changePane)
        return item
    }

    @objc private func changePane(_ sender: NSToolbarItem) {
        if let pane = Pane(rawValue: sender.itemIdentifier.rawValue) { select(pane) }
    }

    private func select(_ pane: Pane) {
        guard let window, let stack = panes[pane] else { return }
        selected = pane
        toolbar.selectedItemIdentifier = pane.identifier
        window.title = pane.title
        UserDefaults.standard.set(pane.rawValue, forKey: paneKey)
        let host = NSView()
        host.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 18)
        ])
        let top = window.frame.maxY
        let size = NSSize(width: 508, height: ceil(stack.fittingSize.height) + 40)
        host.setFrameSize(size)
        window.contentView = host
        window.setContentSize(size)
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
        window.recalculateKeyViewLoop()
        refreshPermissions()
    }

    private func page(_ sections: [(String, [NSView])]) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: 468).isActive = true
        for (name, rows) in sections {
            stack.addArrangedSubview(makeSectionLabel(name))
            let group = makeGroupCard(rows: rows)
            stack.addArrangedSubview(group)
            group.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            stack.setCustomSpacing(18, after: group)
        }
        return stack
    }

    private func buildUI() {
        clickPreviewSwitch.target = self
        clickPreviewSwitch.action = #selector(clickPreviewChanged)
        animationSwitch.target = self
        animationSwitch.action = #selector(animationChanged)
        placeholderSwitch.target = self
        placeholderSwitch.action = #selector(placeholderChanged)
        hoverSlider.setAccessibilityLabel("悬停延迟")
        sizeSlider.setAccessibilityLabel("预览宽度")
        panes[.general] = page([
            ("Dock 交互", [
                makeRow(symbol: "timer", title: "悬停延迟", control: configureHoverControl()),
                makeRow(symbol: "cursorarrow.click.2", title: "点击显示预览", subtitle: "点按有多个窗口的应用时，先显示窗口预览。", control: clickPreviewSwitch)
            ]),
            ("实时预览", [
                makeRow(symbol: "speedometer", title: "最高帧率", subtitle: "多窗口时优先刷新指针下的预览。", control: configureFPSControl()),
                makeRow(symbol: "bolt", title: "快速显示预览", subtitle: "实时画面加载前，先显示窗口快照。", control: placeholderSwitch)
            ])
        ])
        panes[.appearance] = page([
            ("预览窗口", [
                makeRow(symbol: "circle.lefthalf.filled", title: "外观", control: configureAppearanceControl()),
                makeRow(symbol: "sparkles", title: "玻璃材质", control: configureGlassControl()),
                makeRow(symbol: "rectangle.on.rectangle", title: "过渡动画", control: animationSwitch)
            ]),
            ("缩略图", [
                makeRow(symbol: "rectangle.grid.2x2", title: "尺寸模式", control: configureSizeModeControl()),
                makeRow(symbol: "arrow.left.and.right", title: "预览宽度", control: configureSizeSlider())
            ])
        ])
        panes[.permissions] = page([
            ("系统权限", [
                makePermissionRow(symbol: "accessibility", title: "辅助功能", subtitle: "识别 Dock 图标，切换和关闭窗口。", badge: axBadge,
                                  button: makeCompactButton(title: "打开设置…", action: #selector(openAccessibility))),
                makePermissionRow(symbol: "record.circle", title: "屏幕录制", subtitle: "获取窗口画面以显示实时预览。", badge: screenBadge,
                                  button: makeCompactButton(title: "打开设置…", action: #selector(openScreenRecording)))
            ])
        ])
        updatePermissionLabels()
    }

    private func makeSectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func makeGroupCard(rows: [NSView]) -> NSView {
        let card = GroupCardView(cornerRadius: cardCornerRadius)
        card.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        for (idx, row) in rows.enumerated() {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            if idx < rows.count - 1 {
                let dividerWrapper = NSView()
                dividerWrapper.translatesAutoresizingMaskIntoConstraints = false
                dividerWrapper.heightAnchor.constraint(equalToConstant: 1).isActive = true

                let line = NSView()
                line.wantsLayer = true
                line.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.12).cgColor
                line.translatesAutoresizingMaskIntoConstraints = false
                dividerWrapper.addSubview(line)

                NSLayoutConstraint.activate([
                    line.leadingAnchor.constraint(equalTo: dividerWrapper.leadingAnchor, constant: 42),
                    line.trailingAnchor.constraint(equalTo: dividerWrapper.trailingAnchor, constant: -14),
                    line.topAnchor.constraint(equalTo: dividerWrapper.topAnchor),
                    line.bottomAnchor.constraint(equalTo: dividerWrapper.bottomAnchor)
                ])
                stack.addArrangedSubview(dividerWrapper)
                dividerWrapper.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])
        return card
    }

    /// Explicit leading/trailing pinned row: guarantees every right-side control aligns flush to the right edge.
    private func makeRow(symbol: String, title: String, subtitle: String? = nil, control: NSView) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = makeRowIcon(symbol)
        let textStack = makeRowTextStack(title: title, subtitle: subtitle)
        if let field = control as? NSControl {
            field.setAccessibilityLabel(title)
            if let subtitle { field.setAccessibilityHelp(subtitle) }
        }
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(icon)
        row.addSubview(textStack)
        row.addSubview(control)

        let minHeight: CGFloat = subtitle == nil ? 46 : 60
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),

            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -12),
            textStack.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 8),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -8),

            control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    private func makePermissionRow(symbol: String, title: String, subtitle: String, badge: PermissionBadgeView, button: NSButton) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = makeRowIcon(symbol)
        let textStack = makeRowTextStack(title: title, subtitle: subtitle)
        button.setAccessibilityLabel("打开“\(title)”系统设置")
        badge.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        badge.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)

        row.addSubview(icon)
        row.addSubview(textStack)
        row.addSubview(badge)
        row.addSubview(button)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 66),

            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -12),

            button.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
            button.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            badge.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -10),
            badge.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    private func makeRowTextStack(title: String, subtitle: String?) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        let stack = NSStackView(views: [titleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let subtitle {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = .systemFont(ofSize: 12)
            sub.textColor = .secondaryLabelColor
            stack.addArrangedSubview(sub)
        }
        return stack
    }

    private func makeRowIcon(_ name: String) -> NSImageView {
        let iv = NSImageView()
        if let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            iv.image = sym.withSymbolConfiguration(cfg)
            iv.contentTintColor = .secondaryLabelColor
        }
        iv.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iv.widthAnchor.constraint(equalToConstant: 18),
            iv.heightAnchor.constraint(equalToConstant: 18)
        ])
        return iv
    }

    private func makeCompactButton(title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        return btn
    }

    private func makeSliderControl(slider: NSSlider, valueLabel: NSTextField) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        slider.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right

        container.addSubview(slider)
        container.addSubview(valueLabel)
        NSLayoutConstraint.activate([
            slider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            slider.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            slider.widthAnchor.constraint(equalToConstant: sliderWidth),

            valueLabel.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 10),
            valueLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: valueLabelWidth),

            container.heightAnchor.constraint(equalToConstant: 24)
        ])
        return container
    }

    private func configureFPSControl() -> NSView {
        fpsPopup.removeAllItems()
        for fps in fpsValues {
            fpsPopup.addItem(withTitle: "\(fps) fps")
        }
        fpsPopup.target = self
        fpsPopup.action = #selector(fpsChanged)
        return fpsPopup
    }

    private func configureHoverControl() -> NSView {
        hoverSlider.target = self
        hoverSlider.action = #selector(hoverChanged)
        return makeSliderControl(slider: hoverSlider, valueLabel: hoverValueLabel)
    }

    private func configureSizeSlider() -> NSView {
        sizeSlider.target = self
        sizeSlider.action = #selector(sizeSliderChanged)
        return makeSliderControl(slider: sizeSlider, valueLabel: sizeValueLabel)
    }

    private func configureSizeModeControl() -> NSView {
        sizeModePopup.removeAllItems()
        sizeModePopup.addItems(withTitles: ["统一尺寸", "按窗口比例"])
        sizeModePopup.target = self
        sizeModePopup.action = #selector(sizeModeChanged)
        return sizeModePopup
    }

    private func configureAppearanceControl() -> NSView {
        appearanceControl.segmentCount = 3
        appearanceControl.setLabel("跟随系统", forSegment: 0)
        appearanceControl.setLabel("浅色", forSegment: 1)
        appearanceControl.setLabel("深色", forSegment: 2)
        appearanceControl.setWidth(82, forSegment: 0)
        appearanceControl.setWidth(56, forSegment: 1)
        appearanceControl.setWidth(56, forSegment: 2)
        appearanceControl.target = self
        appearanceControl.action = #selector(appearanceChanged)
        return appearanceControl
    }

    private func configureGlassControl() -> NSView {
        glassStylePopup.removeAllItems()
        glassStylePopup.addItems(withTitles: ["标准玻璃", "清透玻璃"])
        glassStylePopup.target = self
        glassStylePopup.action = #selector(glassStyleChanged)
        return glassStylePopup
    }

    private func loadValues() {
        let settings = AppSettings.shared
        fpsPopup.selectItem(at: fpsValues.firstIndex(of: settings.fps) ?? 1)

        hoverSlider.integerValue = settings.hoverDelayMs
        hoverValueLabel.stringValue = "\(settings.hoverDelayMs) ms"

        sizeSlider.doubleValue = settings.previewWidth
        let thumb = settings.thumbnailSize
        sizeValueLabel.stringValue = "\(Int(thumb.width)) pt"

        sizeModePopup.selectItem(at: settings.sizeMode.rawValue)
        appearanceControl.selectedSegment = settings.appearanceMode.rawValue
        glassStylePopup.selectItem(at: settings.glassStyle.rawValue)
        animationSwitch.state = settings.animationsEnabled ? .on : .off
        placeholderSwitch.state = settings.usePrivatePlaceholder ? .on : .off
        clickPreviewSwitch.state = settings.clickToShowPreview ? .on : .off
    }

    private func updatePermissionLabels() {
        axBadge.setGranted(AXIsProcessTrusted())
        screenBadge.setGranted(CGPreflightScreenCaptureAccess())
    }

    @objc private func fpsChanged() {
        let idx = fpsPopup.indexOfSelectedItem
        guard fpsValues.indices.contains(idx) else { return }
        AppSettings.shared.fps = fpsValues[idx]
    }

    @objc private func hoverChanged() {
        let ms = (hoverSlider.integerValue / 10) * 10
        AppSettings.shared.hoverDelayMs = ms
        hoverValueLabel.stringValue = "\(ms) ms"
    }

    @objc private func sizeSliderChanged() {
        let w = (sizeSlider.doubleValue / 4).rounded() * 4
        AppSettings.shared.previewWidth = w
        let thumb = AppSettings.shared.thumbnailSize
        sizeValueLabel.stringValue = "\(Int(thumb.width)) pt"
    }

    @objc private func sizeModeChanged() {
        AppSettings.shared.sizeMode = PreviewSizeMode(rawValue: sizeModePopup.indexOfSelectedItem) ?? .fixed
    }

    @objc private func appearanceChanged() {
        AppSettings.shared.appearanceMode = PreviewAppearanceMode(rawValue: appearanceControl.selectedSegment) ?? .system
        onStyleChanged?()
    }

    @objc private func glassStyleChanged() {
        AppSettings.shared.glassStyle = PreviewGlassStyle(rawValue: glassStylePopup.indexOfSelectedItem) ?? .regular
        onStyleChanged?()
    }

    @objc private func animationChanged() {
        AppSettings.shared.animationsEnabled = (animationSwitch.state == .on)
    }

    @objc private func placeholderChanged() {
        AppSettings.shared.usePrivatePlaceholder = (placeholderSwitch.state == .on)
    }

    @objc private func clickPreviewChanged() {
        AppSettings.shared.clickToShowPreview = (clickPreviewSwitch.state == .on)
    }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Clean macOS System Settings grouped container adapting automatically to Light/Dark appearance.
private final class GroupCardView: NSView {
    private let radius: CGFloat

    init(cornerRadius: CGFloat) {
        self.radius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.borderWidth = 0.5
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.72).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.15).cgColor
        }
    }
}

private final class PermissionBadgeView: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 12, weight: .medium)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setGranted(_ granted: Bool) {
        guard label.stringValue != (granted ? "已授权" : "未授权") else { return }
        let symName = granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
        let color: NSColor = granted ? .systemGreen : .systemOrange
        if let sym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            icon.image = sym.withSymbolConfiguration(cfg)
            icon.contentTintColor = color
        }
        label.stringValue = granted ? "已授权" : "未授权"
        label.textColor = color
    }
}
