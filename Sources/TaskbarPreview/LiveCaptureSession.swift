import Cocoa
import CoreMedia
import CoreVideo
import IOSurface
import os
import QuartzCore
import ScreenCaptureKit

/// Zero-copy live preview manager.
/// Streams directly into CALayer.contents via IOSurface (no CGImage conversion, no CPU scaling).
@MainActor
final class LiveCaptureManager {
    private struct CancelState {
        var generation: UInt64 = 0
        var cancelledIDs = Set<CGWindowID>()
    }

    private let maxConcurrentStarts = 4
    private var streams: [CGWindowID: WindowStreamSession] = [:]
    private let cancelState = OSAllocatedUnfairLock(initialState: CancelState())
    private var startTask: Task<Void, Never>?

    // Short TTL cache avoids expensive cross-process full-window-list enumeration during quick Dock sweeps.
    private var cachedContent: SCShareableContent?
    private var cachedContentTime: Date = .distantPast
    private let contentCacheTTL: TimeInterval = 2.0

    func start(
        targets: [(window: PreviewWindowInfo, layer: CALayer, targetPointSize: CGSize)],
        backingScaleFactor: CGFloat
    ) {
        stopAll()
        let currentGen = cancelState.withLock { $0.generation }
        let targetFPS = AppSettings.shared.fps
        let usePlaceholder = AppSettings.shared.usePrivatePlaceholder

        guard !targets.isEmpty else { return }

        // Step 1: Fetch placeholder frames off the main thread via SkyLight, checking cancellation BEFORE each capture.
        if usePlaceholder {
            let placeholderItems = targets.map { (id: $0.window.id, layer: WeakLayerBox(layer: $0.layer)) }
            let stateRef = cancelState
            DispatchQueue.global(qos: .userInteractive).async {
                for item in placeholderItems {
                    let shouldSkip = stateRef.withLock { $0.generation != currentGen || $0.cancelledIDs.contains(item.id) }
                    if shouldSkip { break }

                    guard let image = PrivateAPIs.capturePlaceholderImage(windowID: item.id) else { continue }
                    DispatchQueue.main.async {
                        let cancelled = stateRef.withLock { $0.generation != currentGen || $0.cancelledIDs.contains(item.id) }
                        guard !cancelled, let layer = item.layer.layer else { return }
                        if layer.contents == nil {
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            layer.contents = image
                            CATransaction.commit()
                        }
                    }
                }
            }
        }

        // Step 2: Spin up IOSurface-backed SCStreams with bounded concurrency.
        startTask = Task { [weak self] in
            guard let self else { return }
            let neededIDs = Set(targets.filter { !$0.window.isMinimized }.map { $0.window.id })
            guard !neededIDs.isEmpty else { return }

            guard let content = await self.fetchShareableContent(requiring: neededIDs) else {
                return
            }

            guard !Task.isCancelled else { return }
            let activeGen = self.cancelState.withLock { $0.generation }
            guard activeGen == currentGen else { return }

            let scMap = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })

            var sessionsToStart: [WindowStreamSession] = []
            for target in targets {
                guard !Task.isCancelled else { return }
                let wid = target.window.id
                let skip = self.cancelState.withLock { $0.generation != currentGen || $0.cancelledIDs.contains(wid) }
                guard !skip,
                      !target.window.isMinimized,
                      let scWindow = scMap[wid],
                      scWindow.frame.width > 1,
                      scWindow.frame.height > 1
                else { continue }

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
                    fps: targetFPS
                )
                self.streams[wid] = session
                sessionsToStart.append(session)
            }

            guard !sessionsToStart.isEmpty else { return }
            let limit = self.maxConcurrentStarts
            await withTaskGroup(of: Void.self) { group in
                var iterator = sessionsToStart.makeIterator()
                for _ in 0..<min(limit, sessionsToStart.count) {
                    if let session = iterator.next() {
                        group.addTask { await session.start() }
                    }
                }
                while await group.next() != nil {
                    if let session = iterator.next() {
                        group.addTask { await session.start() }
                    }
                }
            }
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

    func stop(windowID: CGWindowID) {
        _ = cancelState.withLock { $0.cancelledIDs.insert(windowID) }
        if let session = streams.removeValue(forKey: windowID) {
            Task { await session.stop() }
        }
    }

    func stopAll() {
        cancelState.withLock {
            $0.generation &+= 1
            $0.cancelledIDs.removeAll()
        }
        startTask?.cancel()
        startTask = nil
        let active = Array(streams.values)
        streams.removeAll()
        if !active.isEmpty {
            Task {
                await withTaskGroup(of: Void.self) { group in
                    for session in active {
                        group.addTask { await session.stop() }
                    }
                }
            }
        }
    }
}

private final class WindowStreamSession: NSObject, SCStreamOutput, @unchecked Sendable {
    private struct State {
        var stream: SCStream?
        var isStopped = false
        var pendingSurface: IOSurface?
        var isFlushScheduled = false
    }

    private let window: SCWindow
    private let layerBox: WeakLayerBox
    private let pixelSize: CGSize
    private let fps: Int32
    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(window: SCWindow, targetLayer: CALayer, pixelSize: CGSize, fps: Int32) {
        self.window = window
        self.layerBox = WeakLayerBox(layer: targetLayer)
        self.pixelSize = pixelSize
        self.fps = fps
        self.queue = DispatchQueue(label: "TaskbarPreview.SCStream.\(window.windowID)", qos: .userInteractive)
        super.init()
    }

    func start() async {
        let alreadyStopped = state.withLock { $0.isStopped }
        guard !alreadyStopped else { return }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()

        config.width = Int(pixelSize.width)
        config.height = Int(pixelSize.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.queueDepth = 3
        config.scalesToFit = true
        config.captureResolution = .nominal

        let newStream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await newStream.startCapture()
            let shouldStopImmediately = state.withLock { s -> Bool in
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

    func stop() async {
        let currentStream = state.withLock { s -> SCStream? in
            s.isStopped = true
            s.pendingSurface = nil
            s.isFlushScheduled = false
            let existing = s.stream
            s.stream = nil
            return existing
        }
        if let currentStream {
            try? await currentStream.stopCapture()
        }
        let box = layerBox
        await MainActor.run {
            guard let layer = box.layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = nil
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        // Coalesce frames so the main thread only ever displays the latest IOSurface (prevents backlog).
        let shouldSchedule = state.withLock { s -> Bool in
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
            let surface = self.state.withLock { s -> IOSurface? in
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
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = surface
            CATransaction.commit()
        }
    }
}

private final class WeakLayerBox: @unchecked Sendable {
    weak var layer: CALayer?
    init(layer: CALayer?) {
        self.layer = layer
    }
}
