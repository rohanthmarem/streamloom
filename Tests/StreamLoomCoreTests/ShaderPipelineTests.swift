import CoreVideo
import Foundation
import Metal
import simd
import Testing
@testable import StreamLoomCore

enum SharedMetal {
    static let context: MetalContext? = try? MetalContext()
}

func runProbe(_ name: String, inputs: [SIMD4<Float>], outputs: Int, uniforms: GradeUniforms, context: MetalContext) throws -> [[SIMD4<Float>]] {
    let device = context.device
    let length = inputs.count * MemoryLayout<SIMD4<Float>>.stride
    let input = try #require(device.makeBuffer(bytes: inputs, length: length, options: .storageModeShared))
    let results = try (0..<outputs).map { _ in try #require(device.makeBuffer(length: length, options: .storageModeShared)) }
    let commandBuffer = try #require(context.queue.makeCommandBuffer())
    let encoder = try #require(commandBuffer.makeComputeCommandEncoder())
    var u = uniforms
    encoder.setComputePipelineState(try context.pipeline(name))
    encoder.setBuffer(input, offset: 0, index: 0)
    for (index, buffer) in results.enumerated() { encoder.setBuffer(buffer, offset: 0, index: index + 1) }
    encoder.setBytes(&u, length: MemoryLayout<GradeUniforms>.stride, index: outputs + 1)
    encoder.dispatchThreads(MTLSize(width: inputs.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    encoder.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    return results.map { buffer in
        Array(UnsafeBufferPointer(start: buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: inputs.count), count: inputs.count))
    }
}

func makeBGRAFrame(width: Int, height: Int, fill: (Int, Int) -> SIMD3<UInt8>) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer) == kCVReturnSuccess)
    let pixelBuffer = try #require(buffer)
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    let base = CVPixelBufferGetBaseAddress(pixelBuffer)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in 0..<height {
        for x in 0..<width {
            let rgb = fill(x, y)
            let offset = y * stride + x * 4
            base[offset] = rgb.z
            base[offset + 1] = rgb.y
            base[offset + 2] = rgb.x
            base[offset + 3] = 255
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    return pixelBuffer
}

@Suite(.serialized)
struct ShaderPipelineTests {
    @Test func shadersCompileWithoutDiagnostics() throws {
        let context = try #require(SharedMetal.context)
        #expect(context.compileDiagnostics == nil, "\(context.compileDiagnostics ?? "")")
        for name in MetalContext.kernelNames {
            _ = try context.pipeline(name)
        }
    }

    @Test func gpuOklabMatchesReferenceAndRoundTrips() throws {
        let context = try #require(SharedMetal.context)
        var colors: [SIMD4<Float>] = []
        for r in stride(from: Float(0), through: 1, by: 0.125) {
            for g in stride(from: Float(0), through: 1, by: 0.125) {
                for b in stride(from: Float(0), through: 1, by: 0.125) {
                    colors.append(SIMD4(r, g, b, 0))
                }
            }
        }
        colors += skinSamples.map { SIMD4(ColorMatrices.rec709ToP3 * $0, 0) }
        let uniforms = GradeUniforms(parameters: GradeParameters(profile: .regular, displayHeadroom: 1), microContrastRadius: 0)
        let outputs = try runProbe("probe_oklab_roundtrip", inputs: colors, outputs: 2, uniforms: uniforms, context: context)
        var labError: Float = 0
        var roundTripError: Float = 0
        var maskError: Float = 0
        for (index, color) in colors.enumerated() {
            let rgb = SIMD3(color.x, color.y, color.z)
            let reference = OKLab.fromLinearP3(rgb)
            let gpu = outputs[0][index]
            labError = max(labError, simd_reduce_max(simd_abs(SIMD3(gpu.x, gpu.y, gpu.z) - reference)))
            let roundTrip = outputs[1][index]
            roundTripError = max(roundTripError, simd_reduce_max(simd_abs(SIMD3(roundTrip.x, roundTrip.y, roundTrip.z) - rgb)))
            maskError = max(maskError, abs(gpu.w - PerceptualMath.skinMask(OKLab.lch(fromLab: reference))))
        }
        #expect(labError < 5e-4)
        #expect(roundTripError < 1e-3)
        #expect(maskError < 2e-2)
    }

    @Test(arguments: EnhancementMode.processingModes)
    func gpuGradeMatchesSwiftReference(mode: EnhancementMode) throws {
        let context = try #require(SharedMetal.context)
        let parameters = GradeParameters(profile: ModeProfile.defaults(for: mode)!, displayHeadroom: 4)
        var inputs = skinSamples.map { SIMD4($0, 0) } + nonSkinSamples.map { SIMD4($0, 0) }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<256 {
            inputs.append(SIMD4(Float.random(in: 0...1, using: &generator), Float.random(in: 0...1, using: &generator), Float.random(in: 0...1, using: &generator), 0))
        }
        inputs += [SIMD4(1, 1, 1, 0), SIMD4(0, 0, 0, 0), SIMD4(0.9, 0.9, 0.9, 0)]
        let output = try runProbe("probe_grade", inputs: inputs, outputs: 1, uniforms: GradeUniforms(parameters: parameters, microContrastRadius: 0), context: context)[0]
        var worst: Float = 0
        for (index, input) in inputs.enumerated() {
            let reference = ReferenceGrader.grade(linearRec709: SIMD3(input.x, input.y, input.z), parameters: parameters)
            let gpu = SIMD3(output[index].x, output[index].y, output[index].z)
            worst = max(worst, simd_reduce_max(simd_abs(gpu - reference.linearP3)) / max(reference.linearP3.max(), 1))
        }
        #expect(worst < 1e-2, "worst relative error \(worst)")
    }

    @Test func fullPipelineProducesEDROutputWithVideoToolbox() async throws {
        let context = try #require(SharedMetal.context)
        let configuration = PipelineConfiguration(sourceWidth: 640, sourceHeight: 360, outputWidth: 1280, outputHeight: 720, mode: .regular, profile: .regular, displayHeadroom: 4, adaptivePerformance: false)
        let pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
        #expect(pipeline.backend.scaler == .videoToolboxSuperResolution(scale: 2))
        var results: [PipelineResult] = []
        for index in 0..<8 {
            let frame = try makeBGRAFrame(width: 640, height: 360) { x, y in
                let shift = (x + index * 6) % 640
                if y < 40 && x < 120 { return SIMD3(250, 250, 250) }
                return SIMD3(UInt8(shift * 255 / 640), UInt8(y * 255 / 360), 120)
            }
            results.append(try await pipeline.process(frame, timestamp: Double(index) / 30))
        }
        let last = try #require(results.last)
        #expect(last.frames.count == 2)
        #expect(last.frames.first?.isInterpolated == true)
        let stats = try TextureExport.highlightStatistics(try #require(last.frames.last).texture, context: context)
        #expect(stats.maxComponent > 1.05)
        #expect(stats.maxComponent <= ModeProfile.regular.edrPeak + 0.02)
        #expect(stats.fractionNegative == 0)
    }

    @Test func superResolutionPathPreservesSaturatedColors() async throws {
        let context = try #require(SharedMetal.context)
        var neutral = ModeProfile.movie
        neutral.vibrance = 0
        neutral.shadowRecovery = 0
        neutral.microContrast = 0
        neutral.sharpening = 0
        neutral.grain = 0
        neutral.edrPeak = 1
        neutral.temporalDenoise = 0
        neutral.deblockStrength = 0
        neutral.debandStrength = 0
        let configuration = PipelineConfiguration(sourceWidth: 640, sourceHeight: 360, outputWidth: 1280, outputHeight: 720, mode: .movie, profile: neutral, displayHeadroom: 1, adaptivePerformance: false)
        let pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
        #expect(pipeline.backend.scaler == .videoToolboxSuperResolution(scale: 2))
        let bars: [SIMD3<UInt8>] = [SIMD3(255, 0, 0), SIMD3(0, 255, 0), SIMD3(0, 0, 255), SIMD3(255, 255, 0), SIMD3(224, 172, 105), SIMD3(110, 160, 220)]
        let frame = try makeBGRAFrame(width: 640, height: 360) { x, _ in bars[min(x * bars.count / 640, bars.count - 1)] }
        let result = try await pipeline.process(frame, timestamp: 0)
        let pixels = try TextureExport.readHalfFloatPixels(result.frames[0].texture, context: context)
        for (index, bar) in bars.enumerated() {
            let x = Int((Double(index) + 0.5) / Double(bars.count) * 1280)
            let offset = (360 * 1280 + x) * 4
            let produced = SIMD3(Float(pixels[offset]), Float(pixels[offset + 1]), Float(pixels[offset + 2]))
            let expected = ColorMatrices.rec709ToP3 * srgbBytes(Int(bar.x), Int(bar.y), Int(bar.z))
            let encodedError = simd_reduce_max(simd_abs(TransferFunction.linearToSrgb(produced) - TransferFunction.linearToSrgb(expected)))
            #expect(encodedError < 0.04, "bar \(bar) produced \(produced) expected \(expected)")
        }
    }

    @Test(arguments: [EnhancementMode.regular, .sports, .movie])
    func overlappedFramesMatchSerialProcessing(mode: EnhancementMode) async throws {
        let context = try #require(SharedMetal.context)
        var profile = ModeProfile.defaults(for: mode)!
        profile.hudProtection = false
        let configuration = PipelineConfiguration(sourceWidth: 640, sourceHeight: 360, outputWidth: 1280, outputHeight: 720, mode: mode, profile: profile, displayHeadroom: 4, adaptivePerformance: false)
        let frames = try (0..<10).map { index in
            try makeBGRAFrame(width: 640, height: 360) { x, y in
                let moving = (x + index * 9) % 640
                if y < 36 && x < 128 { return SIMD3(240, 240, 240) }
                return SIMD3(UInt8(moving * 255 / 640), UInt8(80 + y * 120 / 360), UInt8((x * 3 + y) % 200))
            }
        }
        func outputs(depth: Int) async throws -> [[Float16]] {
            let pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
            var collected: [[Float16]] = []
            for (index, frame) in frames.enumerated() {
                for result in try await pipeline.enqueue(frame, timestamp: Double(index) / 30, maximumInFlight: depth) {
                    for output in result.frames { collected.append(try TextureExport.readHalfFloatPixels(output.texture, context: context)) }
                }
            }
            for result in try await pipeline.drain() {
                for output in result.frames { collected.append(try TextureExport.readHalfFloatPixels(output.texture, context: context)) }
            }
            return collected
        }
        let serial = try await outputs(depth: 1)
        let overlapped = try await outputs(depth: 2)
        #expect(serial.count == overlapped.count)
        var worst: Float = 0
        for (a, b) in zip(serial, overlapped) {
            for index in stride(from: 0, to: a.count, by: 7) {
                worst = max(worst, abs(Float(a[index]) - Float(b[index])))
            }
        }
        #expect(worst == 0, "max channel difference between serial and overlapped output: \(worst)")
    }

    @Test func pipelineFallsBackToMetalFXForLargeSources() async throws {
        let context = try #require(SharedMetal.context)
        let configuration = PipelineConfiguration(sourceWidth: 1920, sourceHeight: 1080, outputWidth: 2880, outputHeight: 1620, mode: .movie, profile: .movie, displayHeadroom: 2, adaptivePerformance: false)
        let pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
        #expect(pipeline.backend.scaler == .metalFXSpatial)
        #expect(pipeline.backend.fallbackReason?.contains("outside VT super-resolution range") == true)
        let frame = try makeBGRAFrame(width: 1920, height: 1080) { x, y in SIMD3(UInt8(x % 256), UInt8(y % 256), 64) }
        let result = try await pipeline.process(frame, timestamp: 0)
        #expect(result.frames.count == 1)
        #expect(result.frames[0].texture.width == 2880)
    }

    @Test func wipeShowsUntouchedSourceOnTheLeft() async throws {
        let context = try #require(SharedMetal.context)
        var profile = ModeProfile.movie
        profile.grain = 0
        let configuration = PipelineConfiguration(sourceWidth: 640, sourceHeight: 360, outputWidth: 640, outputHeight: 360, mode: .movie, profile: profile, displayHeadroom: 4, wipePosition: 0.5, adaptivePerformance: false)
        let pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
        let frame = try makeBGRAFrame(width: 640, height: 360) { _, _ in SIMD3(70, 110, 170) }
        let result = try await pipeline.process(frame, timestamp: 0)
        let pixels = try TextureExport.readHalfFloatPixels(result.frames[0].texture, context: context)
        func pixel(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let offset = (y * 640 + x) * 4
            return SIMD3(Float(pixels[offset]), Float(pixels[offset + 1]), Float(pixels[offset + 2]))
        }
        let expectedBefore = ColorMatrices.rec709ToP3 * srgbBytes(70, 110, 170)
        #expect(simd_reduce_max(simd_abs(pixel(100, 180) - expectedBefore)) < 4e-3)
        #expect(simd_reduce_max(simd_abs(pixel(540, 180) - expectedBefore)) > 4e-3)
        #expect(pixel(320, 180).x > 0.8 && pixel(320, 180).y > 0.8)
    }
}
