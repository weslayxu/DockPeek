import Cocoa
import CoreMedia
import CoreVideo
import IOSurface
import os
import QuartzCore
import ScreenCaptureKit

typealias CaptureTarget = (window: PreviewWindowInfo, layer: CALayer, targetPointSize: CGSize)

final class CaptureTicket: Sendable {
    let id = UUID()
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    var isActive: Bool { cancelled.withLock { !$0 } }
    func cancel() { cancelled.withLock { $0 = true } }

    static func forEachActive<Item>(_ items: [(Item, CaptureTicket)], perform: (Item, CaptureTicket) -> Void) {
        for (item, ticket) in items where ticket.isActive { perform(item, ticket) }
    }
}

@MainActor
final class LiveCaptureManager {
    var hoveredID: CGWindowID? {
        didSet { if oldValue != hoveredID { rebalance() } }
    }

    private func rebalance() {
        let maximum = AppSettings.shared.fps
        for (id, session) in streams {
            session.setLimit(previewRate(maximum: maximum, count: streams.count, hovered: id == hoveredID))
        }
    }

    private let starts = StartQueue(limit: 4)
    private var tickets: [CGWindowID: (ticket: CaptureTicket, layer: CALayer)] = [:]
    private var streams: [CGWindowID: WindowStreamSession] = [:]
    private var cachedContent: SCShareableContent?
    private var cachedContentTime: Date = .distantPast
    private let contentCacheTTL: TimeInterval = 2.0

    func update(targets: [CaptureTarget], backingScaleFactor: CGFloat) {
        let layers = Dictionary(uniqueKeysWithValues: targets.map { ($0.window.id, $0.layer) })
        for (id, entry) in tickets where layers[id] !== entry.layer { stop(windowID: id) }
        rebalance()
        let added = targets.filter { tickets[$0.window.id] == nil }
        guard !added.isEmpty else { return }
        let jobs = added.map { target in
            let ticket = CaptureTicket()
            tickets[target.window.id] = (ticket, target.layer)
            return (target, ticket)
        }
        if AppSettings.shared.usePrivatePlaceholder {
            let items = jobs.map { (($0.0.window.id, WeakLayerBox(layer: $0.0.layer)), $0.1) }
            DispatchQueue.global(qos: .userInitiated).async {
                CaptureTicket.forEachActive(items) { item, ticket in
                    let (id, box) = item
                    guard let image = PrivateAPIs.capturePlaceholderImage(windowID: id) else { return }
                    DispatchQueue.main.async {
                        guard ticket.isActive, let layer = box.layer, layer.contents == nil else { return }
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        layer.contents = image
                        CATransaction.commit()
                    }
                }
            }
        }
        let live = jobs.filter { !$0.0.window.isMinimized }
        guard !live.isEmpty else { return }
        Task { [weak self] in
            guard let self, live.contains(where: { $0.1.isActive }),
                  let content = await fetchShareableContent(requiring: Set(live.map { $0.0.window.id })) else { return }
            let scMap = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
            for (target, ticket) in live where ticket.isActive {
                let wid = target.window.id
                guard let scWindow = scMap[wid], scWindow.frame.width > 1, scWindow.frame.height > 1 else { continue }
                // Fit strictly within targetPointSize preserving the window's REAL aspect ratio.
                // Align dimensions to even numbers so IOSurface row stride doesn't add right-edge padding.
                let winW = max(1, scWindow.frame.width)
                let winH = max(1, scWindow.frame.height)
                let maxW = max(2, target.targetPointSize.width * backingScaleFactor)
                let maxH = max(2, target.targetPointSize.height * backingScaleFactor)
                let fitScale = min(maxW / winW, maxH / winH)
                let rawW = max(2, Int((winW * fitScale).rounded()))
                let rawH = max(2, Int((winH * fitScale).rounded()))
                let pixelWidth = rawW + (rawW % 2)
                let pixelHeight = rawH + (rawH % 2)

                let session = WindowStreamSession(
                    window: scWindow,
                    targetLayer: target.layer,
                    pixelSize: CGSize(width: pixelWidth, height: pixelHeight),
                    fps: AppSettings.shared.fps
                )
                self.streams[wid] = session
                starts.enqueue(ticket.id) {
                    guard ticket.isActive else { return }
                    await session.start()
                }
            }
            rebalance()
        }
    }

    private func fetchShareableContent(requiring windowIDs: Set<CGWindowID>) async -> SCShareableContent? {
        if let cached = cachedContent,
           Date().timeIntervalSince(cachedContentTime) <= contentCacheTTL {
            let cachedIDs = Set(cached.windows.map(\.windowID))
            if windowIDs.isSubset(of: cachedIDs) {
                return cached
            }
        }
        guard let fresh = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else {
            return nil
        }
        cachedContent = fresh
        cachedContentTime = Date()
        return fresh
    }

    private func stop(windowID: CGWindowID) {
        guard let entry = tickets.removeValue(forKey: windowID) else { return }
        entry.ticket.cancel()
        starts.cancel(entry.ticket.id)
        streams.removeValue(forKey: windowID)?.stop()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        entry.layer.contents = nil
        CATransaction.commit()
    }

    func stopAll() {
        for id in Array(tickets.keys) { stop(windowID: id) }
    }
}

private final class WindowStreamSession: NSObject, SCStreamOutput, @unchecked Sendable {
    private struct State { // Never accessed outside the lock.
        var stream: SCStream?
        var isStopped = false
        var pendingSurface: IOSurface?
        var isFlushScheduled = false
    }

    private let window: SCWindow
    private let layerBox: WeakLayerBox
    private let pixelSize: CGSize
    // Only the serial sample handler queue mutates cadence after initialization.
    private var cadence: CaptureCadence
    private var previousFrame: CVPixelBuffer?
    private let rateLimit: OSAllocatedUnfairLock<Int32>
    func setLimit(_ rate: Int32) { rateLimit.withLock { $0 = rate } }
    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(window: SCWindow, targetLayer: CALayer, pixelSize: CGSize, fps: Int32) {
        self.window = window
        self.layerBox = WeakLayerBox(layer: targetLayer)
        self.pixelSize = pixelSize
        self.cadence = CaptureCadence(maximum: fps)
        self.rateLimit = OSAllocatedUnfairLock(initialState: fps)
        self.queue = DispatchQueue(label: "TaskbarPreview.SCStream.\(window.windowID)", qos: .userInteractive)
        super.init()
    }

    private func configuration(fps: Int32) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()

        config.width = Int(pixelSize.width)
        config.height = Int(pixelSize.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.queueDepth = 3
        config.scalesToFit = true
        config.captureResolution = .nominal

        return config
    }

    func start() async {
        let alreadyStopped = state.withLockUnchecked { $0.isStopped }
        guard !alreadyStopped else { return }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = configuration(fps: cadence.rate)
        let newStream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await newStream.startCapture()
            let shouldStopImmediately = state.withLockUnchecked { s -> Bool in
                if s.isStopped {
                    return true
                }
                s.stream = newStream
                return false
            }
            if shouldStopImmediately {
                try? await newStream.stopCapture()
            }
        } catch {
            NSLog("TaskbarPreview: failed to start SCStream for window %u: %@", window.windowID, error.localizedDescription)
        }
    }

    func stop() {
        let currentStream = state.withLockUnchecked { s -> SCStream? in
            s.isStopped = true
            s.pendingSurface = nil
            s.isFlushScheduled = false
            let existing = s.stream
            s.stream = nil
            return existing
        }
        if let currentStream {
            currentStream.stopCapture { error in
                if let error { NSLog("TaskbarPreview: stop failed: %@", error.localizedDescription) }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !state.withLockUnchecked({ $0.isStopped }) else { return }
        let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        // Even static desktop-independent windows can deliver full buffers every interval.
        // Compare only scaled BGRA pixels on this session's serial queue, never the main thread.
        let changed = pixelBuffer.map { !sameThumbnail(previousFrame, $0) } ?? false
        if let rate = cadence.observe(changed: changed, at: CACurrentMediaTime(), limit: rateLimit.withLock { $0 }) {
            stream.updateConfiguration(configuration(fps: rate)) { error in
                if let error { NSLog("TaskbarPreview: frame rate change failed: %@", error.localizedDescription) }
            }
        }
        guard changed, let pixelBuffer,
              let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        previousFrame = pixelBuffer

        // Coalesce frames so the main thread only ever displays the latest IOSurface (prevents backlog).
        let shouldSchedule = state.withLockUnchecked { s -> Bool in
            guard !s.isStopped else { return false }
            s.pendingSurface = ioSurface
            if s.isFlushScheduled {
                return false
            }
            s.isFlushScheduled = true
            return true
        }
        guard shouldSchedule else { return }

        let box = layerBox
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let surface = self.state.withLockUnchecked { s -> IOSurface? in
                s.isFlushScheduled = false
                guard !s.isStopped else {
                    s.pendingSurface = nil
                    return nil
                }
                let latest = s.pendingSurface
                s.pendingSurface = nil
                return latest
            }
            guard let surface, let layer = box.layer else { return }
            // The thumbnail layer disables implicit contents animations. AppKit batches
            // all windows in the current run loop's transaction.
            layer.contents = surface
        }
    }
}

private final class WeakLayerBox: @unchecked Sendable {
    weak var layer: CALayer?
    init(layer: CALayer?) {
        self.layer = layer
    }
}


// Hold one capture buffer per session. No image conversion or allocation on the frame path.
func sameThumbnail(_ previous: CVPixelBuffer?, _ current: CVPixelBuffer) -> Bool {
    guard let previous, previous !== current,
          CVPixelBufferGetPixelFormatType(current) == kCVPixelFormatType_32BGRA,
          CVPixelBufferGetPixelFormatType(previous) == kCVPixelFormatType_32BGRA,
          CVPixelBufferGetWidth(previous) == CVPixelBufferGetWidth(current),
          CVPixelBufferGetHeight(previous) == CVPixelBufferGetHeight(current),
          CVPixelBufferLockBaseAddress(previous, .readOnly) == kCVReturnSuccess else { return false }
    defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
    guard CVPixelBufferLockBaseAddress(current, .readOnly) == kCVReturnSuccess else { return false }
    defer { CVPixelBufferUnlockBaseAddress(current, .readOnly) }
    guard let a = CVPixelBufferGetBaseAddress(previous), let b = CVPixelBufferGetBaseAddress(current) else { return false }
    let bytes = CVPixelBufferGetWidth(current) * 4
    let rows = CVPixelBufferGetHeight(current)
    let strideA = CVPixelBufferGetBytesPerRow(previous)
    let strideB = CVPixelBufferGetBytesPerRow(current)
    if strideA == bytes && strideB == bytes { return memcmp(a, b, bytes * rows) == 0 }
    for row in 0..<rows {
        if memcmp(a.advanced(by: row * strideA), b.advanced(by: row * strideB), bytes) != 0 { return false }
    }
    return true
}
