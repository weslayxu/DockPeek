import ApplicationServices
import Cocoa
import CoreGraphics

@MainActor
final class SettingsWindowController: NSWindowController {
    var onStyleChanged: (() -> Void)?

    private let fpsValues: [Int32] = [10, 15, 20, 30]

    private let fpsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let hoverSlider = NSSlider(value: 80, minValue: 0, maxValue: 400, target: nil, action: nil)
    private let hoverValueLabel = NSTextField(labelWithString: "80 ms")
    private let sizeSlider = NSSlider(value: 236, minValue: 160, maxValue: 380, target: nil, action: nil)
    private let sizeValueLabel = NSTextField(labelWithString: "236 × 142 pt")
    private let sizeModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let appearanceControl = NSSegmentedControl()
    private let glassStylePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let animationSwitch = NSSwitch()
    private let placeholderSwitch = NSSwitch()
    private let clickPreviewSwitch = NSSwitch()

    private let axBadge = PermissionBadgeView()
    private let screenBadge = PermissionBadgeView()
    private var refreshTimer: Timer?

    private let contentHorizontalInset: CGFloat = 22
    private let cardCornerRadius: CGFloat = 12
    private let sliderWidth: CGFloat = 160
    private let valueLabelWidth: CGFloat = 86

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 590),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.title = "TaskbarPreview 设置"
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        buildUI()
        loadValues()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        loadValues()
        updatePermissionLabels()
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.window?.isVisible == true else {
                    self?.refreshTimer?.invalidate()
                    self?.refreshTimer = nil
                    return
                }
                self.updatePermissionLabels()
            }
        }
    }

    private func buildUI() {
        guard let window, let contentView = window.contentView else { return }

        let backdrop = NSVisualEffectView()
        backdrop.material = .windowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: contentView.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false

        let header = makeHeader()
        root.addArrangedSubview(header)
        root.setCustomSpacing(18, after: header)

        // Group 1: 预览
        clickPreviewSwitch.target = self
        clickPreviewSwitch.action = #selector(clickPreviewChanged)

        let previewCard = makeGroupCard(rows: [
            makeRow(symbol: "speedometer", title: "动态帧率", control: configureFPSControl()),
            makeRow(symbol: "timer", title: "悬停延迟", control: configureHoverControl()),
            makeRow(symbol: "arrow.up.left.and.arrow.down.right", title: "预览大小", control: configureSizeSlider()),
            makeRow(symbol: "rectangle.grid.2x2", title: "尺寸模式", control: configureSizeModeControl()),
            makeRow(symbol: "cursorarrow.click.2", title: "点击弹出预览", subtitle: "多窗口应用点击 Dock 图标时显示预览", control: clickPreviewSwitch)
        ])
        root.addArrangedSubview(makeSectionLabel("预览"))
        root.addArrangedSubview(previewCard)
        root.setCustomSpacing(16, after: previewCard)

        // Group 2: 外观与性能
        var appearanceRows: [NSView] = [
            makeRow(symbol: "circle.lefthalf.filled", title: "外观风格", control: configureAppearanceControl())
        ]
        if #available(macOS 26.0, *) {
            appearanceRows.append(makeRow(symbol: "sparkles", title: "玻璃材质", control: configureGlassControl()))
        }
        animationSwitch.target = self
        animationSwitch.action = #selector(animationChanged)
        appearanceRows.append(makeRow(symbol: "wand.and.stars", title: "过渡动画", subtitle: "弹出、退场与跨图标滑动", control: animationSwitch))

        placeholderSwitch.target = self
        placeholderSwitch.action = #selector(placeholderChanged)
        appearanceRows.append(makeRow(symbol: "bolt.fill", title: "秒开首帧", subtitle: "使用 CGSHWCaptureWindowList 占位", control: placeholderSwitch))

        let appearanceCard = makeGroupCard(rows: appearanceRows)
        root.addArrangedSubview(makeSectionLabel("Liquid Glass 与性能"))
        root.addArrangedSubview(appearanceCard)
        root.setCustomSpacing(16, after: appearanceCard)

        // Group 3: 系统权限
        let axBtn = makeCompactButton(title: "打开设置", action: #selector(openAccessibility))
        let screenBtn = makeCompactButton(title: "打开设置", action: #selector(openScreenRecording))
        let permCard = makeGroupCard(rows: [
            makePermissionRow(symbol: "figure.stand", title: "辅助功能", subtitle: "监听 Dock 图标悬停", badge: axBadge, button: axBtn),
            makePermissionRow(symbol: "record.circle", title: "屏幕录制", subtitle: "零拷贝 IOSurface 捕获", badge: screenBadge, button: screenBtn)
        ])
        root.addArrangedSubview(makeSectionLabel("系统权限"))
        root.addArrangedSubview(permCard)
        root.setCustomSpacing(12, after: permCard)

        let footer = NSTextField(labelWithString: "已绑定固定开发证书签名 · 纯 AppKit + CoreAnimation + IOSurface 零拷贝")
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor
        root.addArrangedSubview(footer)

        contentView.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: contentHorizontalInset),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -contentHorizontalInset),
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 42),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20),

            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            previewCard.widthAnchor.constraint(equalTo: root.widthAnchor),
            appearanceCard.widthAnchor.constraint(equalTo: root.widthAnchor),
            permCard.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])

        contentView.layoutSubtreeIfNeeded()
        let fitHeight = contentView.fittingSize.height
        window.setContentSize(NSSize(width: 520, height: max(fitHeight, 560)))
    }

    private func makeHeader() -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let iconTile = NSView()
        iconTile.wantsLayer = true
        iconTile.layer?.cornerRadius = 10
        iconTile.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        iconTile.translatesAutoresizingMaskIntoConstraints = false

        let iconImg = NSImageView()
        if let sym = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
            iconImg.image = sym.withSymbolConfiguration(cfg)
            iconImg.contentTintColor = .controlAccentColor
        }
        iconImg.translatesAutoresizingMaskIntoConstraints = false
        iconTile.addSubview(iconImg)

        let title = NSTextField(labelWithString: "TaskbarPreview")
        title.font = .systemFont(ofSize: 17, weight: .semibold)

        let subtitle = NSTextField(labelWithString: "极简轻量 macOS Dock 动态预览")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [title, subtitle])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(iconTile)
        row.addSubview(textStack)
        NSLayoutConstraint.activate([
            iconTile.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            iconTile.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            iconTile.widthAnchor.constraint(equalToConstant: 40),
            iconTile.heightAnchor.constraint(equalToConstant: 40),

            iconImg.centerXAnchor.constraint(equalTo: iconTile.centerXAnchor),
            iconImg.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
            textStack.topAnchor.constraint(equalTo: row.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor),

            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 42)
        ])
        return row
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
                line.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.32).cgColor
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
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(icon)
        row.addSubview(textStack)
        row.addSubview(control)

        let minHeight: CGFloat = subtitle == nil ? 42 : 52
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
        badge.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        badge.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)

        row.addSubview(icon)
        row.addSubview(textStack)
        row.addSubview(badge)
        row.addSubview(button)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),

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
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let subtitle {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = .systemFont(ofSize: 11)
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
        sizeModePopup.addItems(withTitles: ["固定统一 (Windows 风格)", "按窗口比例动态"])
        sizeModePopup.target = self
        sizeModePopup.action = #selector(sizeModeChanged)
        return sizeModePopup
    }

    private func configureAppearanceControl() -> NSView {
        appearanceControl.segmentCount = 3
        appearanceControl.setLabel("自动", forSegment: 0)
        appearanceControl.setLabel("浅色", forSegment: 1)
        appearanceControl.setLabel("深色", forSegment: 2)
        appearanceControl.setWidth(56, forSegment: 0)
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
        sizeValueLabel.stringValue = "\(Int(thumb.width)) × \(Int(thumb.height)) pt"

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
        sizeValueLabel.stringValue = "\(Int(thumb.width)) × \(Int(thumb.height)) pt"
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
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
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
