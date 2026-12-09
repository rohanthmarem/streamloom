import Metal
import Testing
@testable import StreamLoomCore

@Suite(.serialized)
struct FramePresenterTests {
    func textures(_ count: Int) throws -> [MTLTexture] {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
        return try (0..<count).map { _ in try #require(device.makeTexture(descriptor: descriptor)) }
    }

    func run(_ presenter: FramePresenter, vsyncs: Int, frames: [MTLTexture]) -> [Int] {
        (0..<vsyncs).map { _ in
            guard let texture = presenter.textureForNextVsync() else { return -1 }
            return frames.firstIndex { $0 === texture } ?? -2
        }
    }

    @Test(arguments: [(24.0, 5), (30.0, 4), (60.0, 2), (120.0, 1)])
    func holdsEachFrameForAnExactVsyncCount(fps: Double, expected: Int) throws {
        let presenter = FramePresenter()
        let frames = try textures(3)
        presenter.enqueue(frames, outputFPS: fps, displayHz: 120)
        let shown = run(presenter, vsyncs: expected * 3, frames: frames)
        #expect(shown == (0..<3).flatMap { Array(repeating: $0, count: expected) })
    }

    @Test func repeatsTheLastFrameWhenStarved() throws {
        let presenter = FramePresenter()
        let frames = try textures(1)
        #expect(presenter.textureForNextVsync() == nil)
        presenter.enqueue(frames, outputFPS: 120, displayHz: 120)
        #expect(run(presenter, vsyncs: 4, frames: frames) == [0, 0, 0, 0])
        #expect(presenter.presentedFrames == 1)
    }

    @Test func steadyStreamPresentsEveryInterpolatedFrame() throws {
        let presenter = FramePresenter()
        let frames = try textures(40)
        var shown: [Int] = []
        for batch in 0..<10 {
            presenter.enqueue(Array(frames[(batch * 4)..<(batch * 4 + 4)]), outputFPS: 120, displayHz: 120)
            shown += run(presenter, vsyncs: 4, frames: frames)
        }
        #expect(shown == Array(0..<40))
    }

    @Test func dropsStaleBacklogToCatchUp() throws {
        let presenter = FramePresenter()
        let frames = try textures(16)
        for batch in 0..<4 {
            presenter.enqueue(Array(frames[(batch * 4)..<(batch * 4 + 4)]), outputFPS: 120, displayHz: 120)
        }
        let shown = run(presenter, vsyncs: 8, frames: frames)
        #expect(shown == Array(8..<16))
    }

    @Test func movieCadenceSurvivesBatchBoundaries() throws {
        let presenter = FramePresenter()
        let frames = try textures(12)
        var shown: [Int] = []
        for index in 0..<12 {
            presenter.enqueue([frames[index]], outputFPS: 24, displayHz: 120)
            shown += run(presenter, vsyncs: 5, frames: frames)
        }
        #expect(shown == (0..<12).flatMap { Array(repeating: $0, count: 5) })
    }
}
