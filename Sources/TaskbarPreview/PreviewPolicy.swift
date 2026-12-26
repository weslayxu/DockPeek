import Foundation

// Cards have uniform widths, even in dynamic-height mode. Preload one neighbor per side.
func previewRange(count: Int, offset: CGFloat, width: CGFloat, stride: CGFloat, padding: CGFloat) -> Range<Int> {
    guard count > 0, width > 0, stride > 0 else { return 0..<0 }
    let left = max(0, offset - padding)
    let first = min(count - 1, Int(left / stride))
    let end = Int(ceil((max(0, offset) + width - padding) / stride))
    return max(0, first - 1)..<min(count, max(first + 1, end) + 1)
}

// Only the main actor mutates the queue. Running jobs keep their slots until start returns,
// including across fast Dock switches. Cancelled queued jobs never reach SCStream.
@MainActor
final class StartQueue {
    private let limit: Int
    private var running = 0
    private var pending: [(UUID, @MainActor () async -> Void)] = []

    init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    func enqueue(_ id: UUID, operation: @escaping @MainActor () async -> Void) {
        pending.append((id, operation))
        drain()
    }

    func cancel(_ id: UUID) {
        pending.removeAll { $0.0 == id }
    }

    private func drain() {
        while running < limit, !pending.isEmpty {
            let (_, operation) = pending.removeFirst()
            running += 1
            Task { @MainActor in
                await operation()
                running -= 1
                drain()
            }
        }
    }
}

// Sample static thumbnails at a lower rate. A short burst of changed frames
// promotes only the moving window, leaving the user's maximum FPS untouched.
struct CaptureCadence {
    private(set) var maximum: Int32
    private(set) var rate: Int32
    private var lastChange: Double?
    private var changeCount = 0

    init(maximum: Int32) {
        self.maximum = maximum
        rate = min(6, maximum)
    }

    mutating func observe(changed: Bool, at now: Double, limit: Int32? = nil) -> Int32? {
        if let limit { maximum = limit }
        let elapsed = now - (lastChange ?? -.infinity)
        if changed {
            changeCount = elapsed < 0.45 ? changeCount + 1 : 1
            lastChange = now
        }
        let previous = rate
        if changed && changeCount >= 3 { rate = maximum }
        rate = min(rate, maximum)
        if !changed && elapsed > 0.8 { rate = min(6, maximum) }
        return previous == rate ? nil : rate
    }
}

// Reserve full rate for the card under the pointer. Other moving cards share
// a 60 fps budget with a 6 fps floor, also used when a thumbnail is static.
func previewRate(maximum: Int32, count: Int, hovered: Bool) -> Int32 {
    hovered ? maximum : min(maximum, max(6, 60 / Int32(max(1, count))))
}
