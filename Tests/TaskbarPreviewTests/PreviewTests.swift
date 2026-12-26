import Cocoa
import Testing
@testable import TaskbarPreview

@Test func viewport() {
    func range(_ n: Int, _ x: CGFloat) -> Range<Int> {
        previewRange(count: n, offset: x, width: 600, stride: 100, padding: 8)
    }
    #expect(range(0, 0).isEmpty)
    #expect(range(30, 0) == 0..<7)
    #expect(range(30, 1008) == 9..<17)
    #expect(range(30, 2416) == 23..<30)
    #expect(range(2, -100) == 0..<2)
}

@Test func independentCancellation() {
    let tickets = (1...4).map { ($0, CaptureTicket()) }
    var captured: [Int] = []
    CaptureTicket.forEachActive(tickets) { id, _ in
        if id == 1 { tickets[1].1.cancel() }
        captured.append(id)
    }
    #expect(captured == [1, 3, 4])
}

@Test @MainActor func cancelledStartsAreNotDispatched() async {
    let queue = StartQueue(limit: 4)
    let ids = (0..<12).map { _ in UUID() }
    var started = [Int]()
    for (i, id) in ids.enumerated() {
        queue.enqueue(id) { started.append(i) }
    }
    for id in ids.dropFirst(4) { queue.cancel(id) }
    await withCheckedContinuation { done in
        queue.enqueue(UUID()) { done.resume() }
    }
    #expect(started.sorted() == [0, 1, 2, 3])
}

@Test @MainActor func unchangedWindowAndMinimization() {
    func info(_ minimized: Bool) -> PreviewWindowInfo {
        PreviewWindowInfo(id: 7, pid: 42, app: .current, title: "Document",
                          bounds: .zero, axElement: nil, isMinimized: minimized,
                          isOnActiveSpace: true, isFocused: false)
    }
    #expect(info(false).hasSameCardLayout(info(false)))
    #expect(!info(false).hasSameCardLayout(info(true)))
}

@Test @MainActor func marqueeResizesWithoutMouseExit() {
    let title = "Long window title"
    let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    let width = ceil(NSAttributedString(string: title, attributes: [.font: font]).size().width)
    let view = MarqueeTitleView(title: title)
    view.frame = CGRect(x: 0, y: 0, width: width - 1, height: 18)
    view.startScrollingIfNeeded()
    #expect(view.isScrolling)
    view.setFrameSize(CGSize(width: width + 1, height: 18))
    view.layoutSubtreeIfNeeded()
    #expect(!view.isScrolling)
    view.updateTitle(title + title)
    view.layoutSubtreeIfNeeded()
    #expect(view.isScrolling)
    view.stopAndReset()
    #expect(!view.isScrolling)
}

@Test @MainActor func boundedStarts() async {
    let queue = StartQueue(limit: 4)
    var peak = 0
    var active = 0
    var finished = 0
    await withCheckedContinuation { done in
        for _ in 0..<12 {
            queue.enqueue(UUID()) {
                active += 1
                peak = max(peak, active)
                await Task.yield()
                active -= 1
                finished += 1
                if finished == 12 { done.resume() }
            }
        }
    }
    #expect(peak <= 4)
    #expect(finished == 12)
}

@Test @MainActor func hideAfterSelectionChanges() async throws {
    // No observer is attached, so both notifications report an empty selection.
    let watcher = DockWatcher()
    var dismissals = 0
    watcher.onLeaveDockAndPanel = { dismissals += 1 }
    watcher.handleSelectionChanged()
    watcher.handleSelectionChanged()
    try await Task.sleep(for: .milliseconds(AppSettings.shared.hideDelayMs + 150))
    #expect(dismissals == 1)
    watcher.stop()
}

@Test func movingFramesRestoreUserRate() {
    for fps: Int32 in [10,15,20,30] {
        var cadence = CaptureCadence(maximum: fps)
        #expect(cadence.rate == 6)
        #expect(cadence.observe(changed: true, at: 0) == nil)
        #expect(cadence.observe(changed: true, at: 0.17) == nil)
        #expect(cadence.observe(changed: true, at: 0.34) == fps)
        #expect(cadence.observe(changed: false, at: 0.5) == nil)
        #expect(cadence.observe(changed: false, at: 1.3) == 6)
        #expect(cadence.observe(changed: true, at: 1.5) == nil)
    }
}

@Test @MainActor func dismissalWithoutMouseMovedEvent() async throws {
    let watcher = DockWatcher()
    var count = 0
    watcher.onLeaveDockAndPanel = { count += 1 }
    watcher.beginDismissMonitoring()
    defer { watcher.stop() }
    try await Task.sleep(for: .milliseconds(AppSettings.shared.hideDelayMs + 320))
    #expect(count == 1)
}

@Test func unchangedPixelsAndOnePixelUpdate() throws {
    func frame(_ byte: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 13, 9, kCVPixelFormatType_32BGRA, nil, &buffer)
        let image = try #require(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(image))
        let stride = CVPixelBufferGetBytesPerRow(image)
        memset(base, 0, stride * 9)
        base.storeBytes(of: byte, toByteOffset: 8 * stride + 51, as: UInt8.self)
        return image
    }
    let a = try frame(0), b = try frame(0), c = try frame(1)
    #expect(!sameThumbnail(nil, a))
    #expect(sameThumbnail(a, b))
    #expect(!sameThumbnail(a, c))
}

@Test func rateBudgetFollowsPointer() {
    #expect(previewRate(maximum: 30, count: 5, hovered: false) == 12)
    #expect(previewRate(maximum: 30, count: 5, hovered: true) == 30)
    #expect(previewRate(maximum: 10, count: 4, hovered: false) == 10)
    var cadence = CaptureCadence(maximum: 30)
    _ = cadence.observe(changed: true, at: 0)
    _ = cadence.observe(changed: true, at: 0.2)
    #expect(cadence.observe(changed: true, at: 0.4, limit: 12) == 12)
    #expect(cadence.observe(changed: true, at: 0.5, limit: 30) == 30)
    #expect(cadence.observe(changed: true, at: 0.6, limit: 12) == 12)
}
