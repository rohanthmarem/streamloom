import Foundation
import Metal

public final class FramePresenter: @unchecked Sendable {
    private struct Item {
        let texture: MTLTexture
        let vsyncs: Int
    }

    private let lock = NSLock()
    private var queue: [Item] = []
    private var current: Item?
    private var remainingVsyncs = 0
    private var cadence = CadenceLock(displayHz: 120)
    private var cadenceRate: Double = 0
    public private(set) var presentedFrames = 0
    public private(set) var enqueuedFrames = 0
    public private(set) var vsyncCallbacks = 0

    public init() {}

    public func reset() {
        lock.withLock {
            queue.removeAll()
            current = nil
            remainingVsyncs = 0
            cadence.reset()
        }
    }

    public func enqueue(_ textures: [MTLTexture], outputFPS: Double, displayHz: Double) {
        lock.withLock {
            if cadence.displayHz != displayHz || cadenceRate != outputFPS {
                cadence = CadenceLock(displayHz: displayHz)
                cadenceRate = outputFPS
            }
            enqueuedFrames += textures.count
            for texture in textures {
                queue.append(Item(texture: texture, vsyncs: cadence.vsyncCount(forSourceFPS: max(outputFPS, 1))))
            }
            let backlogLimit = max(textures.count * 2, 4)
            if queue.count > backlogLimit {
                queue.removeFirst(queue.count - backlogLimit)
            }
        }
    }

    public func textureForNextVsync() -> MTLTexture? {
        lock.withLock {
            vsyncCallbacks += 1
            if remainingVsyncs > 1 {
                remainingVsyncs -= 1
                return current?.texture
            }
            guard !queue.isEmpty else {
                remainingVsyncs = 0
                return current?.texture
            }
            let next = queue.removeFirst()
            current = next
            remainingVsyncs = next.vsyncs
            presentedFrames += 1
            return next.texture
        }
    }
}
