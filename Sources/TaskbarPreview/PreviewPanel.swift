import Cocoa
import QuartzCore

@MainActor
final class PreviewPanel: NSPanel {
    var onWindowActivated: ((PreviewWindowInfo) -> Void)?
    var onCloseRequest: ((PreviewWindowInfo) -> Void)?
    var onCardHover: ((CGWindowID?) -> Void)?
    var onViewportChanged: (() -> Void)?
    private var targets: [CaptureTarget] = []
    private var strideWidth: CGFloat = 1
    private var viewportWidth: CGFloat = 0

    var visibleTargets: [CaptureTarget] {
        let range = previewRange(count: targets.count, offset: scrollView.contentView.bounds.minX,
                                 width: viewportWidth, stride: strideWidth, padding: panelPadding)
        return Array(targets[range])
    }

    @objc private func viewportChanged() {
        guard !targets.isEmpty, !isHiding else { return }
        onViewportChanged?()
    }

    private let rootContainer = NSView()
    private let scrollView = NSScrollView()
    private let stackView = NSStackView()
    private var cards: [CGWindowID: ThumbnailCardView] = [:]
    var currentWindowCount: Int { cards.count }

    private var glassHost: NSView?
    private var visualEffectFallback: NSVisualEffectView?

    private let cornerRadius: CGFloat = 18
    private let panelPadding: CGFloat = 8
    private let cardSpacing: CGFloat = 8
    private let maxPanelWidthRatio: CGFloat = 0.88
    /// Leave comfortable clearance above the Dock so macOS's native tooltip bubble renders cleanly without clipping.
    private let dockGap: CGFloat = 38

    private var isHiding = false
    private var hideGeneration: UInt64 = 0
    private var lastDockPosition: DockPosition = .bottom

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )

        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        acceptsMouseMovedEvents = true
        animationBehavior = .none

        rootContainer.wantsLayer = true
        rootContainer.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = rootContainer

        stackView.orientation = .horizontal
        stackView.spacing = cardSpacing
        // Always top-align so every window title bar sits on one crisp horizontal line (Windows style).
        stackView.alignment = .top
        stackView.distribution = .gravityAreas
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedDocumentView()
        docView.translatesAutoresizingMaskIntoConstraints = true
        docView.addSubview(stackView)

        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = docView
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: panelPadding),
            stackView.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -panelPadding),
            stackView.topAnchor.constraint(equalTo: docView.topAnchor, constant: panelPadding),
            stackView.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -panelPadding)
        ])

        installGlassSurface(wrapping: scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    private func installGlassSurface(wrapping innerView: NSView) {
        let host: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.style = (AppSettings.shared.glassStyle == .clear) ? .clear : .regular
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = true
            }
            glass.contentView = innerView
            host = glass
            glassHost = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.maskImage = Self.roundedMaskImage(cornerRadius: cornerRadius)
            effect.addSubview(innerView)
            NSLayoutConstraint.activate([
                innerView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                innerView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                innerView.topAnchor.constraint(equalTo: effect.topAnchor),
                innerView.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
            ])
            host = effect
            visualEffectFallback = effect
        }

        host.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
            host.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            host.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor)
        ])
    }

    func refreshTitles(_ windows: [PreviewWindowInfo]) {
        for window in windows { cards[window.id]?.updateTitle(window.title) }
    }

    func refreshVisualStyle() {
        applyAppearanceAndGlassStyle()
    }

    private func resolvedIsDark() -> Bool {
        switch AppSettings.shared.appearanceMode {
        case .dark:
            return true
        case .light:
            return false
        case .system:
            let match = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua
        }
    }

    private func applyAppearanceAndGlassStyle() {
        let isDark = resolvedIsDark()
        let glassStyle = AppSettings.shared.glassStyle

        switch AppSettings.shared.appearanceMode {
        case .system:
            appearance = nil
        case .light:
            appearance = NSAppearance(named: .aqua)
        case .dark:
            appearance = NSAppearance(named: .darkAqua)
        }

        if #available(macOS 26.0, *), let glass = glassHost as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
            glass.style = (glassStyle == .clear) ? .clear : .regular
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = true
            }
            // Keep light mode untinted so native Liquid Glass refraction shines clearly;
            // apply only a subtle dark tint in dark mode to prevent wash-out over white pages.
            switch (isDark, glassStyle) {
            case (true, .regular):
                glass.tintColor = NSColor(calibratedWhite: 0.08, alpha: 0.42)
            case (true, .clear):
                glass.tintColor = NSColor(calibratedWhite: 0.04, alpha: 0.12)
            case (false, .regular):
                glass.tintColor = nil
            case (false, .clear):
                glass.tintColor = nil
            }
        } else if let effect = visualEffectFallback {
            effect.material = (glassStyle == .clear) ? .underWindowBackground : .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.layer?.backgroundColor = isDark
                ? NSColor(calibratedWhite: 0.08, alpha: glassStyle == .clear ? 0.25 : 0.50).cgColor
                : NSColor(calibratedWhite: 0.98, alpha: glassStyle == .clear ? 0.12 : 0.35).cgColor
            rootContainer.layer?.cornerRadius = cornerRadius
            rootContainer.layer?.borderWidth = 0.5
            rootContainer.layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.16)
                : NSColor.black.withAlphaComponent(0.10)).cgColor
            return
        }

        // Let native NSGlassEffectView draw its own clean rim highlight & shadow with zero dark border artifact.
        rootContainer.layer?.borderWidth = 0
        rootContainer.layer?.borderColor = nil
        rootContainer.layer?.cornerRadius = cornerRadius
    }

    func show(
        windows: [PreviewWindowInfo],
        hovered: HoveredDockApp
    ) {
        let oldOffset = targets.first?.window.pid == hovered.app.processIdentifier ? scrollView.contentView.bounds.minX : 0
        hideGeneration &+= 1
        let wasVisible = isVisible && !isHiding && alphaValue > 0.05
        isHiding = false
        lastDockPosition = hovered.dockPosition

        applyAppearanceAndGlassStyle()
        clearCards()

        let sizeMode = AppSettings.shared.sizeMode
        let preferredThumbSize = AppSettings.shared.thumbnailSize
        let preferredCardWidth = AppSettings.shared.cardWidth
        let maxPanelWidth = hovered.screen.visibleFrame.width * maxPanelWidthRatio
        let count = CGFloat(windows.count)
        let rawTotalWidth = panelPadding * 2 + count * preferredCardWidth + max(0, count - 1) * cardSpacing
        let needsScroll = rawTotalWidth > maxPanelWidth
        let cardWidth: CGFloat = needsScroll
            ? max(168, preferredCardWidth * 0.88).rounded(.down)
            : preferredCardWidth
        let innerWidth = cardWidth - ThumbnailCardView.cardPadding * 2
        let scale = innerWidth / max(1, preferredThumbSize.width)
        let fixedThumbSize = CGSize(
            width: innerWidth.rounded(.down),
            height: (preferredThumbSize.height * scale).rounded(.down)
        )
        let icon = hovered.app.icon

        var newTargets: [CaptureTarget] = []

        for window in windows {
            let thumbSize: CGSize
            switch sizeMode {
            case .fixed:
                thumbSize = fixedThumbSize
            case .dynamic:
                thumbSize = Self.thumbnailSize(for: window.bounds, targetWidth: innerWidth)
            }
            let card = ThumbnailCardView(
                window: window,
                appIcon: icon,
                cardWidth: cardWidth,
                thumbnailSize: thumbSize,
                hasMultipleWindows: windows.count > 1
            )
            card.onHover = { [weak self] id in self?.onCardHover?(id) }
            card.onSelect = { [weak self] info in
                self?.onWindowActivated?(info)
            }
            card.onClose = { [weak self] info in
                self?.onCloseRequest?(info)
            }
            cards[window.id] = card
            stackView.addArrangedSubview(card)
            newTargets.append((window, card.thumbnailLayer, thumbSize))
        }

        scrollView.hasHorizontalScroller = needsScroll
        stackView.layoutSubtreeIfNeeded()
        let contentSize = stackView.fittingSize
        let totalDocWidth = contentSize.width + panelPadding * 2
        let totalDocHeight = contentSize.height + panelPadding * 2
        let panelWidth = min(maxPanelWidth, totalDocWidth)
        let panelHeight = totalDocHeight
        if let docView = scrollView.documentView {
            docView.setFrameSize(CGSize(width: max(panelWidth, totalDocWidth), height: panelHeight))
            docView.layoutSubtreeIfNeeded()
        }
        let finalSize = CGSize(width: panelWidth.rounded(.up), height: panelHeight.rounded(.up))
        let finalOrigin = calculateOrigin(panelSize: finalSize, hovered: hovered)
        let finalFrame = CGRect(origin: finalOrigin, size: finalSize)

        let animate = AppSettings.shared.animationsEnabled

        if wasVisible && animate {
            // Smooth cross-icon slide & resize transition.
            scrollView.alphaValue = 0.0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.19
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                self.animator().setFrame(finalFrame, display: true)
                self.animator().alphaValue = 1.0
                self.scrollView.animator().alphaValue = 1.0
            }
        } else if animate {
            // Slide gently out from the Dock edge + fade in.
            let offset = entryOffset(for: hovered.dockPosition, distance: 10)
            let startFrame = finalFrame.offsetBy(dx: offset.dx, dy: offset.dy)
            alphaValue = 0.0
            setFrame(startFrame, display: true)
            orderFrontRegardless()
            invalidateShadow()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                self.animator().setFrame(finalFrame, display: true)
                self.animator().alphaValue = 1.0
            }
        } else {
            alphaValue = 1.0
            scrollView.alphaValue = 1.0
            setFrame(finalFrame, display: true)
            orderFrontRegardless()
            invalidateShadow()
        }

        strideWidth = cardWidth + cardSpacing
        viewportWidth = panelWidth
        scrollView.contentView.scroll(to: NSPoint(x: min(oldOffset, max(0, totalDocWidth - panelWidth)), y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        targets = newTargets
    }

    func hideAndClear(completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard isVisible else {
            clearCards()
            completion?()
            return
        }

        hideGeneration &+= 1
        let currentGen = hideGeneration
        isHiding = true

        guard AppSettings.shared.animationsEnabled else {
            orderOut(nil)
            clearCards()
            isHiding = false
            completion?()
            return
        }

        let offset = entryOffset(for: lastDockPosition, distance: 6)
        let targetFrame = frame.offsetBy(dx: offset.dx, dy: offset.dy)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            ctx.allowsImplicitAnimation = true
            self.animator().setFrame(targetFrame, display: true)
            self.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.hideGeneration == currentGen else { return }
                self.orderOut(nil)
                self.clearCards()
                self.isHiding = false
                completion?()
            }
        })
    }

    private func clearCards() {
        onCardHover?(nil)
        targets.removeAll()
        for card in cards.values {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            card.thumbnailLayer.contents = nil
            CATransaction.commit()
            stackView.removeArrangedSubview(card)
            card.removeFromSuperview()
        }
        cards.removeAll()
    }

    private func entryOffset(for position: DockPosition, distance: CGFloat) -> CGVector {
        switch position {
        case .left: return CGVector(dx: -distance, dy: 0)
        case .right: return CGVector(dx: distance, dy: 0)
        case .top: return CGVector(dx: 0, dy: distance)
        case .bottom, .unknown: return CGVector(dx: 0, dy: -distance)
        }
    }

    private func calculateOrigin(panelSize: CGSize, hovered: HoveredDockApp) -> CGPoint {
        let screenFrame = hovered.screen.frame
        let icon = hovered.iconFrame

        var origin = CGPoint.zero
        switch hovered.dockPosition {
        case .left:
            origin.x = icon.maxX + dockGap
            origin.y = icon.midY - panelSize.height / 2
        case .right:
            origin.x = icon.minX - panelSize.width - dockGap
            origin.y = icon.midY - panelSize.height / 2
        case .top:
            origin.x = icon.midX - panelSize.width / 2
            origin.y = icon.minY - panelSize.height - dockGap
        case .bottom, .unknown:
            origin.x = icon.midX - panelSize.width / 2
            origin.y = icon.maxY + dockGap
        }

        let margin: CGFloat = 10
        origin.x = min(max(origin.x, screenFrame.minX + margin), screenFrame.maxX - panelSize.width - margin)
        origin.y = min(max(origin.y, screenFrame.minY + margin), screenFrame.maxY - panelSize.height - margin)
        return origin
    }

    /// Match real window aspect ratio so there are no giant gray letterbox bars inside cards.
    private static func thumbnailSize(for bounds: CGRect, targetWidth: CGFloat) -> CGSize {
        let w = max(1, bounds.width)
        let h = max(1, bounds.height)
        let aspect = min(max(h / w, 0.48), 0.92)
        return CGSize(
            width: targetWidth.rounded(.down),
            height: (targetWidth * aspect).rounded(.down)
        )
    }

    /// 9-slice stretchable rounded mask so NSVisualEffectView has clean transparent corners (macOS 14/15 fallback).
    private static func roundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let diameter = cornerRadius * 2 + 2
        let size = NSSize(width: diameter, height: diameter)
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }
}

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Keeps thumbnailLayer strictly synchronized with Auto Layout bounds -> zero gray gap / clipping mismatch.
private final class ThumbnailHostView: NSView {
    let thumbnailLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.clear.cgColor

        thumbnailLayer.actions = ["contents": NSNull()]
        thumbnailLayer.contentsGravity = .resizeAspect
        thumbnailLayer.magnificationFilter = .linear
        thumbnailLayer.minificationFilter = .trilinear
        thumbnailLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        thumbnailLayer.masksToBounds = true
        layer?.addSublayer(thumbnailLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbnailLayer.frame = bounds
        thumbnailLayer.contentsScale = window?.backingScaleFactor ?? 2.0
        CATransaction.commit()
    }
}

// MARK: - Windows 11 Taskbar Style Thumbnail Card

@MainActor
private final class ThumbnailCardView: NSView {
    static let cardPadding: CGFloat = 10

    let windowInfo: PreviewWindowInfo
    private let thumbHost = ThumbnailHostView()
    var thumbnailLayer: CALayer { thumbHost.thumbnailLayer }

    var onHover: ((CGWindowID?) -> Void)?
    var onSelect: ((PreviewWindowInfo) -> Void)?
    var onClose: ((PreviewWindowInfo) -> Void)?

    private let closeButton = CloseLightButton()
    private let titleMarquee: MarqueeTitleView
    func updateTitle(_ title: String) { titleMarquee.updateTitle(title) }
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private let headerHeight: CGFloat = 22
    private let headerToPreviewSpacing: CGFloat = 12

    init(
        window: PreviewWindowInfo,
        appIcon: NSImage?,
        cardWidth: CGFloat,
        thumbnailSize: CGSize,
        hasMultipleWindows: Bool
    ) {
        self.windowInfo = window
        self.titleMarquee = MarqueeTitleView(title: window.title)
        let indicatorExtra: CGFloat = hasMultipleWindows ? 6 : 0
        let totalHeight = Self.cardPadding + headerHeight + headerToPreviewSpacing + thumbnailSize.height + Self.cardPadding + indicatorExtra
        super.init(frame: CGRect(x: 0, y: 0, width: cardWidth, height: totalHeight))

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: cardWidth),
            heightAnchor.constraint(equalToConstant: totalHeight)
        ])

        // Concentric corner radius: outer(18) - panelPadding(8) = inner(10).
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        updateCardHighlight(hovered: false, animated: false)

        let iconView = NSImageView()
        iconView.image = appIcon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleMarquee.translatesAutoresizingMaskIntoConstraints = false

        closeButton.alphaValue = 0
        closeButton.onClick = { [weak self] in
            guard let self else { return }
            self.onClose?(self.windowInfo)
        }
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        thumbHost.translatesAutoresizingMaskIntoConstraints = false
        if window.isMinimized {
            let badge = NSTextField(labelWithString: "已最小化")
            badge.font = .systemFont(ofSize: 10.5, weight: .medium)
            badge.textColor = .secondaryLabelColor
            badge.translatesAutoresizingMaskIntoConstraints = false
            thumbHost.addSubview(badge)
            NSLayoutConstraint.activate([
                badge.centerXAnchor.constraint(equalTo: thumbHost.centerXAnchor),
                badge.centerYAnchor.constraint(equalTo: thumbHost.centerYAnchor)
            ])
        }

        addSubview(iconView)
        addSubview(titleMarquee)
        addSubview(closeButton)
        addSubview(thumbHost)

        if hasMultipleWindows && window.isFocused {
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 1.5
            pill.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
            pill.translatesAutoresizingMaskIntoConstraints = false
            addSubview(pill)
            NSLayoutConstraint.activate([
                pill.centerXAnchor.constraint(equalTo: centerXAnchor),
                pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
                pill.widthAnchor.constraint(equalToConstant: 24),
                pill.heightAnchor.constraint(equalToConstant: 3)
            ])
        }

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.cardPadding),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: Self.cardPadding),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.cardPadding),
            closeButton.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),

            titleMarquee.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleMarquee.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            titleMarquee.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            titleMarquee.heightAnchor.constraint(equalToConstant: 18),

            thumbHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.cardPadding),
            thumbHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.cardPadding),
            thumbHost.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: headerToPreviewSpacing),
            thumbHost.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(Self.cardPadding + indicatorExtra))
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCardHighlight(hovered: isHovered, animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        onHover?(windowInfo.id)
        updateCardHighlight(hovered: true, animated: true)
        titleMarquee.startScrollingIfNeeded()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        onHover?(nil)
        updateCardHighlight(hovered: false, animated: true)
        titleMarquee.stopAndReset()
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) {
            onSelect?(windowInfo)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        // Middle-click closes the window (Windows Taskbar muscle memory).
        if event.buttonNumber == 2 {
            let loc = convert(event.locationInWindow, from: nil)
            if bounds.contains(loc) {
                onClose?(windowInfo)
            }
        }
    }

    private func updateCardHighlight(hovered: Bool, animated: Bool) {
        let accent = NSColor.controlAccentColor
        let bgColor = hovered
            ? accent.withAlphaComponent(0.14)
            : NSColor.clear
        let borderColor = hovered
            ? accent.withAlphaComponent(0.85)
            : NSColor.clear
        let borderWidth: CGFloat = hovered ? 1.5 : 0.5

        let apply = {
            self.layer?.backgroundColor = bgColor.cgColor
            self.layer?.borderColor = borderColor.cgColor
            self.layer?.borderWidth = borderWidth
            self.closeButton.alphaValue = hovered ? 1.0 : 0.0
            self.titleMarquee.setHighlighted(hovered)
        }

        if animated && AppSettings.shared.animationsEnabled {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.allowsImplicitAnimation = true
                apply()
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply()
            CATransaction.commit()
        }
    }

    @objc private func handleClose() {
        onClose?(windowInfo)
    }
}

/// Native macOS-style glossy red close button with centered vector × glyph on hover.
private final class CloseLightButton: NSView {
    var onClick: (() -> Void)?
    private let glyphLayer = CAShapeLayer()
    private var trackingAreaRef: NSTrackingArea?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor(srgbRed: 1.000, green: 0.373, blue: 0.341, alpha: 1.0).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(srgbRed: 0.882, green: 0.251, blue: 0.216, alpha: 0.6).cgColor

        let highlight = CAGradientLayer()
        highlight.frame = bounds
        highlight.cornerRadius = 8
        highlight.colors = [
            NSColor.white.withAlphaComponent(0.32).cgColor,
            NSColor.clear.cgColor
        ]
        highlight.startPoint = CGPoint(x: 0.5, y: 1.0)
        highlight.endPoint = CGPoint(x: 0.5, y: 0.25)
        layer?.addSublayer(highlight)

        let path = CGMutablePath()
        let cx = bounds.midX
        let cy = bounds.midY
        let d: CGFloat = 3.2
        path.move(to: CGPoint(x: cx - d, y: cy - d))
        path.addLine(to: CGPoint(x: cx + d, y: cy + d))
        path.move(to: CGPoint(x: cx - d, y: cy + d))
        path.addLine(to: CGPoint(x: cx + d, y: cy - d))

        glyphLayer.path = path
        glyphLayer.strokeColor = NSColor.black.withAlphaComponent(0.60).cgColor
        glyphLayer.lineWidth = 1.4
        glyphLayer.lineCap = .round
        glyphLayer.fillColor = nil
        glyphLayer.opacity = 0
        glyphLayer.frame = bounds
        layer?.addSublayer(glyphLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyphLayer.opacity = 1.0
        CATransaction.commit()
    }

    override func mouseExited(with event: NSEvent) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyphLayer.opacity = 0.0
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) {
            onClick?()
        }
    }
}

/// Zero-idle-overhead title view powered by CATextLayer:
/// truncates cleanly at rest, smoothly scrolls full unwrapped text on hover without clipping.
final class MarqueeTitleView: NSView {
    private let textLayer = CATextLayer()
    private var titleText: String
    private let normalFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    private let highlightedFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private var currentFont: NSFont
    private(set) var isScrolling = false
    private var wantsScrolling = false

    init(title: String) {
        self.titleText = title
        self.currentFont = normalFont
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        textLayer.string = title
        textLayer.font = normalFont
        textLayer.fontSize = 13
        textLayer.alignmentMode = .left
        textLayer.truncationMode = .end
        textLayer.isWrapped = false
        textLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        textLayer.foregroundColor = NSColor.labelColor.cgColor
        layer?.addSublayer(textLayer)
    }

    func updateTitle(_ title: String) {
        guard title != titleText else { return }
        titleText = title
        textLayer.string = title
        needsLayout = true
    }

    func setHighlighted(_ highlighted: Bool) {
        currentFont = highlighted ? highlightedFont : normalFont
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.font = currentFont
        effectiveAppearance.performAsCurrentDrawingAppearance {
            textLayer.foregroundColor = (highlighted ? NSColor.labelColor : NSColor.secondaryLabelColor).cgColor
        }
        CATransaction.commit()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        textLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            textLayer.foregroundColor = (currentFont == highlightedFont ? NSColor.labelColor : NSColor.secondaryLabelColor).cgColor
        }
    }

    private func measuredTextSize() -> CGSize {
        let attr = NSAttributedString(string: titleText, attributes: [.font: currentFont])
        let size = attr.size()
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    override func layout() {
        super.layout()
        if wantsScrolling {
            configureScroll()
            if isScrolling { return }
        }
        let lineHeight = measuredTextSize().height
        let y = ((bounds.height - lineHeight) / 2).rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.frame = CGRect(x: 0, y: y, width: bounds.width, height: lineHeight)
        textLayer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    func startScrollingIfNeeded() {
        wantsScrolling = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    private func configureScroll() {
        let textSize = measuredTextSize()
        let visibleWidth = floor(bounds.width)
        let overflow = textSize.width - visibleWidth
        guard visibleWidth > 0, overflow > 0 else {
            textLayer.removeAnimation(forKey: "marqueeScroll")
            textLayer.truncationMode = .end
            isScrolling = false
            return
        }

        textLayer.removeAnimation(forKey: "marqueeScroll")
        isScrolling = true

        let y = ((bounds.height - textSize.height) / 2).rounded()
        let scrollDistance = overflow + 12

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.truncationMode = .none
        textLayer.transform = CATransform3DIdentity
        textLayer.frame = CGRect(x: 0, y: y, width: textSize.width + 12, height: textSize.height)
        CATransaction.commit()

        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        animation.fromValue = 0
        animation.toValue = -scrollDistance
        animation.duration = max(1.8, Double(scrollDistance) / 38.0)
        animation.beginTime = CACurrentMediaTime() + 0.3
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.fillMode = .backwards
        textLayer.add(animation, forKey: "marqueeScroll")
    }

    func stopAndReset() {
        wantsScrolling = false
        guard isScrolling else { return }
        isScrolling = false
        let lineHeight = measuredTextSize().height
        let y = ((bounds.height - lineHeight) / 2).rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.removeAnimation(forKey: "marqueeScroll")
        textLayer.transform = CATransform3DIdentity
        textLayer.truncationMode = .end
        textLayer.frame = CGRect(x: 0, y: y, width: bounds.width, height: lineHeight)
        CATransaction.commit()
    }
}
