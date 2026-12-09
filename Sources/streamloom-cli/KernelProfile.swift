import CoreMedia
import CoreVideo
import Foundation
import Metal
import QuartzCore
import StreamLoomCore

struct KernelProfile {
    let options: Options

    func run() async throws {
        let context = try MetalContext()
        let iterations = options.int("iterations") ?? 40
        let sourceWidth = 960
        let sourceHeight = 540
        let outputWidth = 1920
        let outputHeight = 1080
        let source = try context.makeTexture(width: sourceWidth, height: sourceHeight, format: .bgra8Unorm, label: "source")
        let sourceLinear = try context.makeTexture(width: sourceWidth, height: sourceHeight, label: "sourceLinear")
        let scaled = try context.makeTexture(width: outputWidth, height: outputHeight, label: "scaled")
        let graded = try context.makeTexture(width: outputWidth, height: outputHeight, label: "graded")
        let output = try context.makeTexture(width: outputWidth, height: outputHeight, label: "output")
        var repair = RepairUniforms(params0: SIMD4(0.5, 0.5, 1.0 / 255.0, 3), params1: SIMD4(960, 540, 0.5 / 255.0, 0))
        var grade = GradeUniforms(parameters: GradeParameters(profile: .sports, displayHeadroom: 4), microContrastRadius: 5)
        var finish = FinishUniforms(rec709ToP3: ColorMatrices.rec709ToP3, params0: SIMD4(0.45, 0.02, 7, -1), params1: SIMD4(1920, 1080, 960, 540))

        func time(_ name: String, _ encode: (MTLComputeCommandEncoder) throws -> Void) throws {
            var samples: [Double] = []
            for _ in 0..<iterations {
                guard let commandBuffer = context.queue.makeCommandBuffer(), let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
                try encode(encoder)
                encoder.endEncoding()
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                samples.append((commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
            }
            let sorted = samples.sorted()
            print(String(format: "%-34@ min %6.3f ms  median %6.3f ms", name as NSString, sorted.first ?? 0, sorted[sorted.count / 2]))
        }

        try time("deblock 960x540") { encoder in
            encoder.setTexture(source, index: 0)
            encoder.setTexture(sourceLinear, index: 1)
            encoder.setBytes(&repair, length: MemoryLayout<RepairUniforms>.stride, index: 0)
            context.dispatch(encoder, pipeline: try context.pipeline("deblock"), width: sourceWidth, height: sourceHeight)
        }
        try time("deband+linearize 960x540") { encoder in
            encoder.setTexture(sourceLinear, index: 0)
            encoder.setTexture(scaled, index: 1)
            encoder.setBytes(&repair, length: MemoryLayout<RepairUniforms>.stride, index: 0)
            context.dispatch(encoder, pipeline: try context.pipeline("deband_linearize"), width: sourceWidth, height: sourceHeight)
        }
        try time("grade 1920x1080") { encoder in
            encoder.setTexture(scaled, index: 0)
            encoder.setTexture(graded, index: 1)
            encoder.setBytes(&grade, length: MemoryLayout<GradeUniforms>.stride, index: 0)
            context.dispatch(encoder, pipeline: try context.pipeline("grade"), width: outputWidth, height: outputHeight)
        }
        try time("finish (CAS+grain) 1920x1080") { encoder in
            encoder.setTexture(graded, index: 0)
            encoder.setTexture(source, index: 1)
            encoder.setTexture(output, index: 2)
            encoder.setBytes(&finish, length: MemoryLayout<FinishUniforms>.stride, index: 0)
            context.dispatch(encoder, pipeline: try context.pipeline("finish"), width: outputWidth, height: outputHeight)
        }

        let superResolution = try await SuperResolutionEngine(width: sourceWidth, height: sourceHeight, scale: 2)
        let interpolation = try await FrameInterpolationEngine(width: sourceWidth, height: sourceHeight, processorFrameCount: 1)
        let denoise = try await TemporalDenoiseEngine(width: sourceWidth, height: sourceHeight)
        let srSource = try superResolution.makeProbeSource()
        let fiPrevious = try interpolation.makeProbeSource()
        let fiCurrent = try interpolation.makeProbeSource()
        let denoiseSource = try denoise.makeProbeSource()
        print("VideoToolbox stages (wall clock, commit to completion):")
        func timeVT(_ name: String, _ encode: (MTLCommandBuffer, Int) throws -> Void) throws {
            var samples: [Double] = []
            for index in 0..<iterations {
                guard let commandBuffer = context.queue.makeCommandBuffer() else { return }
                try encode(commandBuffer, index)
                let start = CACurrentMediaTime()
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                samples.append((CACurrentMediaTime() - start) * 1000)
            }
            let sorted = samples.sorted()
            print(String(format: "%-34@ min %6.3f ms  median %6.3f ms", name as NSString, sorted.first ?? 0, sorted[sorted.count / 2]))
        }
        try timeVT("VT super-resolution 960x540 x2") { commandBuffer, index in
            _ = try superResolution.encodeUpscale(srSource, time: CMTime(value: CMTimeValue(index), timescale: 30), into: commandBuffer)
        }
        try timeVT("VT interpolation 960x540 (1 phase)") { commandBuffer, index in
            _ = try interpolation.encodeInterpolation(previous: fiPrevious, previousTime: CMTime(value: CMTimeValue(index * 2), timescale: 60), current: fiCurrent, currentTime: CMTime(value: CMTimeValue(index * 2 + 1), timescale: 60), phases: [0.5], into: commandBuffer)
        }
        try timeVT("VT temporal denoise 960x540") { commandBuffer, index in
            _ = try denoise.encodeDenoise(denoiseSource, time: CMTime(value: CMTimeValue(index), timescale: 24), strength: 0.22, discontinuity: false, into: commandBuffer)
        }
    }
}
