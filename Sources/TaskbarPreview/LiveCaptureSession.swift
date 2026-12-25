import Cocoa
import CoreMedia
import CoreVideo
import IOSurface
import QuartzCore
import ScreenCaptureKit

/// Zero-copy live preview manager.
/// Streams at 15fps directly into CALayer.contents via IOSurface (no CGImage conversion, no CPU scaling).
@MainActor
final class LiveCaptureManager {
    private var streams: [CGWindowID: WindowStreamSession] = [:]
    private var generation: UInt64 = 0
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
        let currentGen = generation
        let targetFPS = AppSettings.shared.fps
        let usePlaceholder = AppSettings.shared.usePrivatePlaceholder

        guard !targets.isEmpty else { return }

        // Step 1: Instant placeholder frame via SkyLight private API while SCStream spins up (~50-100ms).
        if usePlaceholder {
            for target in targets {
                if let placeholder = PrivateAPIs.capturePlaceholderImage(windowID: target.window.id) {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    target.layer.contents = placeholder
                    CATransaction.commit()
                }
            }
        }

        // Step 2: Spin up IOSurface-backed SCStreams for non-minimized windows.
        startTask = Task { [weak self] in
            guard let self else { return }
            let neededIDs = Set(targets.filter { !$0.window.isMinimized }.map { $0.window.id })
            guard !neededIDs.isEmpty else { return }

            guard let content = await self.fetchShareableContent(requiring: neededIDs) else {
                return
            }

            guard !Task.isCancelled, self.generation == currentGen else { return }

            let scMap = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })

            for target in targets {
                guard !Task.isCancelled, self.generation == currentGen else { return }
                guard !target.window.isMinimized,
                      let scWindow = scMap[target.window.id],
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
                self.streams[target.window.id] = session
                await session.start()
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
            return cachedContent
        }
        cachedContent = fresh
        cachedContentTime = Date()
        return fresh
    }

    func stop(windowID: CGWindowID) {
        if let session = streams.removeValue(forKey: windowID) {
            Task { await session.stop() }
        }
    }

    func stopAll() {
        generation &+= 1
        startTask?.cancel()
        startTask = nil
        let active = Array(streams.values)
        streams.removeAll()
        if !active.isEmpty {
            Task {
                for session in active {
                    await session.stop()
                }
            }
        }
    }
}

private final class WindowStreamSession: NSObject, SCStreamOutput, @unchecked Sendable {
    private let window: SCWindow
    private weak var targetLayer: CALayer?
    private let pixelSize: CGSize
    private let fps: Int32
    private let queue: DispatchQueue

    private var stream: SCStream?
    private var isStopped = false

    init(window: SCWindow, targetLayer: CALayer, pixelSize: CGSize, fps: Int32) {
        self.window = window
        self.targetLayer = targetLayer
        self.pixelSize = pixelSize
        self.fps = fps
        self.queue = DispatchQueue(label: "TaskbarPreview.SCStream.\(window.windowID)", qos: .userInteractive)
        super.init()
    }

    func start() async {
        guard !isStopped else { return }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()

        // Match thumbnail pixel dimensions directly so WindowServer scales once on GPU.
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
            if isStopped {
                try? await newStream.stopCapture()
            } else {
                self.stream = newStream
            }
        } catch {
            self.stream = nil
        }
    }

    func stop() async {
        isStopped = true
        let current = stream
        stream = nil
        if let current {
            try? await current.stopCapture()
        }
        let layerBox = WeakLayerBox(layer: targetLayer)
        await MainActor.run {
            guard let layer = layerBox.layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = nil
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopped, type == .screen else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let ioSurface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        // Direct IOSurface -> CALayer.contents handoff on main thread without creating CGImage.
        DispatchQueue.main.async { [weak self, ioSurface] in
            guard let self, !self.isStopped, let layer = self.targetLayer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = ioSurface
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
