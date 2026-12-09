import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalFX
import QuartzCore

public struct PipelineConfiguration: Sendable, Equatable {
    public var sourceWidth: Int
    public var sourceHeight: Int
    public var outputWidth: Int
    public var outputHeight: Int
    public var mode: EnhancementMode
    public var profile: ModeProfile
    public var displayHeadroom: Float
    public var displayHz: Double
    public var wipePosition: Float?
    public var assumedSourceFPS: Double
    public var adaptivePerformance: Bool
    public var interpolationDomain: InterpolationDomainPreference

    public init(sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int, mode: EnhancementMode, profile: ModeProfile, displayHeadroom: Float, displayHz: Double = 120, wipePosition: Float? = nil, assumedSourceFPS: Double = 30, adaptivePerformance: Bool = true, interpolationDomain: InterpolationDomainPreference = .automatic) {
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.mode = mode
        self.profile = profile
        self.displayHeadroom = displayHeadroom
        self.displayHz = displayHz
        self.wipePosition = wipePosition
        self.assumedSourceFPS = assumedSourceFPS
        self.adaptivePerformance = adaptivePerformance
        self.interpolationDomain = interpolationDomain
    }

    func requiresRebuild(comparedTo other: PipelineConfiguration) -> Bool {
        sourceWidth != other.sourceWidth || sourceHeight != other.sourceHeight
            || outputWidth != other.outputWidth || outputHeight != other.outputHeight
            || profile.superResolution != other.profile.superResolution
            || profile.motion != other.profile.motion
            || profile.cinemaDeJudder != other.profile.cinemaDeJudder
            || (profile.temporalDenoise > 0) != (other.profile.temporalDenoise > 0)
            || interpolationDomain != other.interpolationDomain
    }
}

public struct StageTimings: Sendable, Codable {
    public var enhanceMs: Double = 0
    public var sceneCutRedoMs: Double = 0
    public var totalMs: Double = 0
    public var gpuMs: Double = 0
}

public struct OutputFrame: @unchecked Sendable {
    public let texture: MTLTexture
    public let phase: Float
    public let isInterpolated: Bool
}

public struct PipelineResult: @unchecked Sendable {
    public var analysis: FrameAnalysis
    public var plan: InterpolationPlan
    public var frames: [OutputFrame]
    public var timings: StageTimings
    public var backend: BackendPlan
    public var sourceFPS: Double
}

public final class EnhancementPipeline: @unchecked Sendable {
    public let context: MetalContext
    public let capabilities: ScalerCapabilities
    public private(set) var configuration: PipelineConfiguration
    public private(set) var backend: BackendPlan
    public private(set) var governor = PerformanceGovernor()
    private let analyzer = CadenceAnalyzer()
    private var superResolution: SuperResolutionEngine?
    private var interpolation: FrameInterpolationEngine?
    private var denoise: TemporalDenoiseEngine?
    private let thumbnailBuffers: [MTLBuffer]
    private var thumbnailIndex = 0
    private var inFlight: [PendingFrame] = []
    private var slots: [FrameSlot] = []
    private var slotIndex = 0
    private let inputsReady: MTLSharedEvent
    private var inputsSignalValue: UInt64 = 0
    private var latestMask: [Float]
    private var outputRing: [MTLTexture]
    private var ringIndex = 0
    private var previousKey: (buffer: CVPixelBuffer, time: CMTime)?
    private var frameSeed: UInt32 = 1
    private var sharesSourceFormat = false

    public static let outputRingSize = 16
    public static let maximumFramesInFlight = 2

    public static func make(context: MetalContext, configuration: PipelineConfiguration, capabilities: ScalerCapabilities? = nil) async throws -> EnhancementPipeline {
        let caps = capabilities ?? ScalerCapabilities.live(device: context.device)
        let pipeline = try EnhancementPipeline(context: context, configuration: configuration, capabilities: caps)
        try await pipeline.startEngines()
        return pipeline
    }

    private init(context: MetalContext, configuration: PipelineConfiguration, capabilities: ScalerCapabilities) throws {
        self.context = context
        self.configuration = configuration
        self.capabilities = capabilities
        backend = BackendSelector.select(sourceWidth: configuration.sourceWidth, sourceHeight: configuration.sourceHeight, targetWidth: configuration.outputWidth, targetHeight: configuration.outputHeight, profile: configuration.profile, capabilities: capabilities, domainPreference: configuration.interpolationDomain)
        let geometry = analyzer.geometry
        thumbnailBuffers = try (0..<(EnhancementPipeline.maximumFramesInFlight + 1)).map { _ in
            guard let buffer = context.device.makeBuffer(length: geometry.count * MemoryLayout<Float>.stride, options: .storageModeShared) else {
                throw StreamLoomError.textureCreation("thumbnail buffer")
            }
            return buffer
        }
        guard let event = context.device.makeSharedEvent() else { throw StreamLoomError.unsupported("shared event") }
        inputsReady = event
        latestMask = Array(repeating: 0, count: geometry.count)
        outputRing = try (0..<EnhancementPipeline.outputRingSize).map { index in
            try context.makeTexture(width: configuration.outputWidth, height: configuration.outputHeight, usage: [.shaderRead, .shaderWrite, .renderTarget], label: "output\(index)")
        }
    }

    private func startEngines() async throws {
        let profile = configuration.profile
        let sw = configuration.sourceWidth
        let sh = configuration.sourceHeight
        if case .videoToolboxSuperResolution(let scale) = backend.scaler {
            do {
                let engine = try await SuperResolutionEngine(width: sw, height: sh, scale: scale)
                superResolution = engine
                backend.scaledWidth = engine.destinationWidth
                backend.scaledHeight = engine.destinationHeight
            } catch {
                backend.fallbackReason = "VT super-resolution session failed: \(error)"
                backend.scaler = capabilities.metalFXSpatialSupported ? .metalFXSpatial : .bilinear
                backend.scaledWidth = backend.scaler == .metalFXSpatial ? configuration.outputWidth : sw
                backend.scaledHeight = backend.scaler == .metalFXSpatial ? configuration.outputHeight : sh
                if case .videoToolbox(.upscaled) = backend.interpolation {
                    backend.interpolation = capabilities.interpolationFits(width: sw, height: sh) ? .videoToolbox(domain: .source) : .unavailable("SR session failed")
                }
            }
        }
        if case .videoToolbox(let domain) = backend.interpolation {
            let width = domain == .upscaled ? backend.scaledWidth : sw
            let height = domain == .upscaled ? backend.scaledHeight : sh
            do {
                interpolation = try await FrameInterpolationEngine(width: width, height: height, processorFrameCount: InterpolationPlanner.processorFrameCount(for: profile))
            } catch {
                backend.interpolation = .unavailable("VT interpolation session failed: \(error)")
            }
        }
        if let superResolution, let interpolation {
            sharesSourceFormat = superResolution.sourcePool.width == interpolation.sourcePool.width
                && superResolution.sourcePool.height == interpolation.sourcePool.height
                && NSDictionary(dictionary: superResolution.sourceAttributes).isEqual(to: interpolation.sourceAttributes)
        }
        if backend.temporalDenoise > 0 {
            do {
                denoise = try await TemporalDenoiseEngine(width: sw, height: sh)
            } catch {
                backend.temporalDenoise = 0
                backend.fallbackReason = [backend.fallbackReason, "temporal denoise unavailable: \(error)"].compactMap { $0 }.joined(separator: "; ")
            }
        }
        var queues = [context.queue]
        for _ in 1..<EnhancementPipeline.maximumFramesInFlight {
            guard let queue = context.device.makeCommandQueue() else { throw StreamLoomError.unsupported("command queue") }
            queue.label = "StreamLoom.pipeline.\(queues.count)"
            queues.append(queue)
        }
        slots = try queues.map { try makeSlot(queue: $0) }
    }

    private struct FrameSlot {
        let queue: MTLCommandQueue
        let deblocked: MTLTexture
        let repaired: MTLTexture
        let realScaled: MTLTexture
        let graded: MTLTexture
        let mask: MTLTexture
        let spatialScaler: MTLFXSpatialScaler?
        let interpolationScaler: MTLFXSpatialScaler?
        let interpolatedLinear: [MTLTexture]
        let interpolatedScaled: [MTLTexture]
        let protectedTextures: [MTLTexture]
    }

    private func makeSlot(queue: MTLCommandQueue) throws -> FrameSlot {
        let sw = configuration.sourceWidth
        let sh = configuration.sourceHeight
        let scaledWidth = backend.scaledWidth
        let scaledHeight = backend.scaledHeight
        let geometry = analyzer.geometry
        let basic: MTLTextureUsage = [.shaderRead, .shaderWrite]
        let deblocked = try context.makeTexture(width: sw, height: sh, label: "deblocked")
        var spatialScaler: MTLFXSpatialScaler?
        let repaired: MTLTexture
        let realScaled: MTLTexture
        if backend.scaler == .metalFXSpatial {
            let scaler = try makeSpatialScaler(inputWidth: sw, inputHeight: sh, outputWidth: scaledWidth, outputHeight: scaledHeight)
            spatialScaler = scaler
            repaired = try context.makeTexture(width: sw, height: sh, usage: basic.union(scaler.colorTextureUsage), label: "repaired")
            realScaled = try context.makeTexture(width: scaledWidth, height: scaledHeight, usage: basic.union(scaler.outputTextureUsage), label: "realScaled")
        } else {
            repaired = try context.makeTexture(width: sw, height: sh, label: "repaired")
            realScaled = superResolution == nil ? repaired : try context.makeTexture(width: scaledWidth, height: scaledHeight, label: "realScaled")
        }
        let graded = try context.makeTexture(width: scaledWidth, height: scaledHeight, label: "graded")
        let mask = try context.makeSharedTexture(width: geometry.width, height: geometry.height, format: .r32Float)
        var interpolationScaler: MTLFXSpatialScaler?
        var interpolatedLinear: [MTLTexture] = []
        var interpolatedScaled: [MTLTexture] = []
        var protectedTextures: [MTLTexture] = []
        if let interpolation {
            let count = InterpolationPlanner.maximumInterpolatedFrames
            let width = interpolation.width
            let height = interpolation.height
            if width != scaledWidth || height != scaledHeight, capabilities.metalFXSpatialSupported {
                let scaler = try makeSpatialScaler(inputWidth: width, inputHeight: height, outputWidth: scaledWidth, outputHeight: scaledHeight)
                interpolationScaler = scaler
                interpolatedLinear = try (0..<count).map { _ in try context.makeTexture(width: width, height: height, usage: basic.union(scaler.colorTextureUsage), label: "interpolated") }
                interpolatedScaled = try (0..<count).map { _ in try context.makeTexture(width: scaledWidth, height: scaledHeight, usage: basic.union(scaler.outputTextureUsage), label: "interpolatedScaled") }
            } else {
                interpolatedLinear = try (0..<count).map { _ in try context.makeTexture(width: width, height: height, label: "interpolated") }
            }
            protectedTextures = try (0..<count).map { _ in try context.makeTexture(width: scaledWidth, height: scaledHeight, label: "protected") }
        }
        return FrameSlot(queue: queue, deblocked: deblocked, repaired: repaired, realScaled: realScaled, graded: graded, mask: mask, spatialScaler: spatialScaler, interpolationScaler: interpolationScaler, interpolatedLinear: interpolatedLinear, interpolatedScaled: interpolatedScaled, protectedTextures: protectedTextures)
    }

    private func makeSpatialScaler(inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int) throws -> MTLFXSpatialScaler {
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = inputWidth
        descriptor.inputHeight = inputHeight
        descriptor.outputWidth = outputWidth
        descriptor.outputHeight = outputHeight
        descriptor.colorTextureFormat = .rgba16Float
        descriptor.outputTextureFormat = .rgba16Float
        descriptor.colorProcessingMode = .linear
        guard let scaler = descriptor.makeSpatialScaler(device: context.device) else {
            throw StreamLoomError.unsupported("MetalFX spatial scaler creation failed")
        }
        return scaler
    }

    public func updateLiveParameters(profile: ModeProfile, displayHeadroom: Float, wipePosition: Float?) -> Bool {
        var next = configuration
        next.profile = profile
        next.displayHeadroom = displayHeadroom
        next.wipePosition = wipePosition
        if next.requiresRebuild(comparedTo: configuration) { return false }
        configuration = next
        if denoise != nil { backend.temporalDenoise = profile.temporalDenoise }
        return true
    }

    public func process(_ pixelBuffer: CVPixelBuffer, timestamp: Double) async throws -> PipelineResult {
        var results = try await enqueue(pixelBuffer, timestamp: timestamp, maximumInFlight: 1)
        results += try await drain()
        guard let result = results.last else { throw StreamLoomError.unsupported("no pipeline result") }
        return result
    }

    public func enqueue(_ pixelBuffer: CVPixelBuffer, timestamp: Double, maximumInFlight: Int = EnhancementPipeline.maximumFramesInFlight) async throws -> [PipelineResult] {
        var completed: [PipelineResult] = []
        while inFlight.count >= max(1, min(maximumInFlight, EnhancementPipeline.maximumFramesInFlight)) {
            completed.append(try await finishOldest())
        }
        let started = CACurrentMediaTime()
        let time = CMTime(seconds: timestamp, preferredTimescale: 600_000)
        let source = try context.texture(from: pixelBuffer, plane: 0, format: .bgra8Unorm)
        frameSeed &+= 1
        let predictedFPS = analyzer.estimatedFPS() ?? configuration.assumedSourceFPS
        let predictedPlan = currentPlan(sourceFPS: predictedFPS, bypass: previousKey == nil)
        let thumbnail = thumbnailBuffers[thumbnailIndex]
        thumbnailIndex = (thumbnailIndex + 1) % thumbnailBuffers.count
        let slot = slots[slotIndex]
        slotIndex = (slotIndex + 1) % slots.count
        uploadMask(latestMask, into: slot.mask)
        let encoded = try encodeEnhancement(slot: slot, source: source, thumbnail: thumbnail, time: time, discontinuity: false, phases: predictedPlan.phases, previous: previousKey, synchronizeWithPreviousFrame: true)
        let priorKey = previousKey
        previousKey = encoded.key.map { ($0, time) } ?? previousKey
        encoded.commandBuffer.commit()
        inFlight.append(PendingFrame(encoded: encoded, slot: slot, source: source, thumbnail: thumbnail, time: time, timestamp: timestamp, started: started, predictedPlan: predictedPlan, priorKey: priorKey, seed: frameSeed))
        return completed
    }

    public var inFlightCount: Int { inFlight.count }

    public func drain() async throws -> [PipelineResult] {
        var completed: [PipelineResult] = []
        while !inFlight.isEmpty { completed.append(try await finishOldest()) }
        return completed
    }

    private struct PendingFrame {
        var encoded: EncodedFrame
        let slot: FrameSlot
        let source: PixelBufferTexture
        let thumbnail: MTLBuffer
        let time: CMTime
        let timestamp: Double
        let started: CFTimeInterval
        let predictedPlan: InterpolationPlan
        let priorKey: (buffer: CVPixelBuffer, time: CMTime)?
        let seed: UInt32
    }

    private func finishOldest() async throws -> PipelineResult {
        var pending = inFlight.removeFirst()
        var timings = StageTimings()
        var gpuSeconds: Double = 0
        try await awaitCompletion(pending.encoded.commandBuffer, gpuSeconds: &gpuSeconds)
        timings.enhanceMs = (CACurrentMediaTime() - pending.started) * 1000
        let geometry = analyzer.geometry
        let pointer = pending.thumbnail.contents().bindMemory(to: Float.self, capacity: geometry.count)
        let analysis = analyzer.analyze(thumbnail: Array(UnsafeBufferPointer(start: pointer, count: geometry.count)), timestamp: pending.timestamp)
        let sourceFPS = analysis.estimatedSourceFPS ?? configuration.assumedSourceFPS
        guard analysis.isNewContent else {
            if inFlight.isEmpty, let priorKey = pending.priorKey { previousKey = priorKey }
            timings.totalMs = (CACurrentMediaTime() - pending.started) * 1000
            timings.gpuMs = gpuSeconds * 1000
            return PipelineResult(analysis: analysis, plan: currentPlan(sourceFPS: sourceFPS, bypass: false), frames: [], timings: timings, backend: backend, sourceFPS: sourceFPS)
        }
        latestMask = analysis.staticMask
        var plan = pending.predictedPlan
        if analysis.bypassInterpolation {
            plan = currentPlan(sourceFPS: sourceFPS, bypass: true)
            if analysis.kind == .sceneCut, denoise != nil, backend.temporalDenoise > 0 {
                let redoStart = CACurrentMediaTime()
                let thumbnail = thumbnailBuffers[thumbnailIndex]
                thumbnailIndex = (thumbnailIndex + 1) % thumbnailBuffers.count
                pending.encoded = try encodeEnhancement(slot: pending.slot, source: pending.source, thumbnail: thumbnail, time: pending.time, discontinuity: true, phases: [], previous: nil, synchronizeWithPreviousFrame: false, seed: pending.seed, recordDenoiseHistory: false)
                pending.encoded.commandBuffer.commit()
                try await awaitCompletion(pending.encoded.commandBuffer, gpuSeconds: &gpuSeconds)
                timings.sceneCutRedoMs = (CACurrentMediaTime() - redoStart) * 1000
            }
            pending.encoded.interpolated.removeAll()
        }
        let frames = pending.encoded.interpolated + [OutputFrame(texture: pending.encoded.realOutput, phase: 1, isInterpolated: false)]
        if plan.phases.count != pending.encoded.interpolated.count {
            plan.phases = pending.encoded.interpolated.map(\.phase)
        }
        timings.totalMs = (CACurrentMediaTime() - pending.started) * 1000
        timings.gpuMs = gpuSeconds * 1000
        if configuration.adaptivePerformance {
            let previousTier = governor.tier
            governor.record(frameMilliseconds: timings.gpuMs / Double(max(frames.count, 1)))
            if governor.tier != previousTier {
                backend.fallbackReason = "GPU budget exceeded; performance tier \(governor.tier)"
            }
        }
        return PipelineResult(analysis: analysis, plan: plan, frames: frames, timings: timings, backend: backend, sourceFPS: sourceFPS)
    }

    private struct EncodedFrame {
        let commandBuffer: MTLCommandBuffer
        let realOutput: MTLTexture
        var interpolated: [OutputFrame]
        let key: CVPixelBuffer?
    }

    private func awaitCompletion(_ commandBuffer: MTLCommandBuffer, gpuSeconds: inout Double) async throws {
        await commandBuffer.completed()
        if let error = commandBuffer.error { throw error }
        gpuSeconds += max(commandBuffer.gpuEndTime - commandBuffer.gpuStartTime, 0)
    }

    private func encodeEnhancement(slot: FrameSlot, source: PixelBufferTexture, thumbnail: MTLBuffer, time: CMTime, discontinuity: Bool, phases: [Float], previous: (buffer: CVPixelBuffer, time: CMTime)?, synchronizeWithPreviousFrame: Bool, seed: UInt32? = nil, recordDenoiseHistory: Bool = true) throws -> EncodedFrame {
        let seed = seed ?? frameSeed
        guard let commandBuffer = slot.queue.makeCommandBuffer() else { throw StreamLoomError.unsupported("command buffer") }
        let geometry = analyzer.geometry
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        var grid = SIMD2<UInt32>(UInt32(geometry.width), UInt32(geometry.height))
        encoder.setTexture(source.texture, index: 0)
        encoder.setBuffer(thumbnail, offset: 0, index: 0)
        encoder.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
        context.dispatch(encoder, pipeline: try context.pipeline("analyze_luma_thumbnail"), width: geometry.width, height: geometry.height)
        encoder.endEncoding()
        try encodeRepair(commandBuffer, slot: slot, input: source.texture, seed: seed)
        if synchronizeWithPreviousFrame, inputsSignalValue > 0 {
            commandBuffer.encodeWaitForEvent(inputsReady, value: inputsSignalValue)
        }
        if let denoise, backend.temporalDenoise > 0 {
            let working = try denoise.makeWorkingBuffer()
            try encodeLinearToYUV(commandBuffer, linear: slot.repaired, destination: working)
            let cleaned = try denoise.encodeDenoise(working, time: time, strength: backend.temporalDenoise, discontinuity: discontinuity, recordHistory: recordDenoiseHistory, into: commandBuffer)
            try encodeYUVToLinear(commandBuffer, source: cleaned, destination: slot.repaired)
        }
        let (srSource, interpolationSource) = try encodeScalerInputs(commandBuffer, slot: slot)
        if synchronizeWithPreviousFrame {
            inputsSignalValue += 1
            commandBuffer.encodeSignalEvent(inputsReady, value: inputsSignalValue)
        }
        var upscaled: CVPixelBuffer?
        if let superResolution, let srSource {
            let buffer = try superResolution.encodeUpscale(srSource, time: time, into: commandBuffer)
            try encodeGuidedYUVToLinear(commandBuffer, enhanced: buffer, reference: srSource, destination: slot.realScaled)
            upscaled = buffer
        } else if let spatialScaler = slot.spatialScaler {
            spatialScaler.colorTexture = slot.repaired
            spatialScaler.outputTexture = slot.realScaled
            spatialScaler.inputContentWidth = configuration.sourceWidth
            spatialScaler.inputContentHeight = configuration.sourceHeight
            spatialScaler.encode(commandBuffer: commandBuffer)
        }
        let realOutput = nextOutputTexture()
        try encodeGradeAndFinish(commandBuffer, slot: slot, input: slot.realScaled, before: source.texture, output: realOutput, seed: seed)

        let key: CVPixelBuffer?
        if case .videoToolbox(.upscaled) = backend.interpolation { key = upscaled } else { key = interpolationSource }
        var frames: [OutputFrame] = []
        if let interpolation, let key, let previous, !phases.isEmpty {
            let interpolated = try interpolation.encodeInterpolation(previous: previous.buffer, previousTime: previous.time, current: key, currentTime: time, phases: phases, into: commandBuffer)
            for (index, buffer) in interpolated.enumerated() {
                let linear = slot.interpolatedLinear[index]
                try encodeYUVToLinear(commandBuffer, source: buffer, destination: linear)
                var motion = linear
                if let interpolationScaler = slot.interpolationScaler {
                    interpolationScaler.colorTexture = linear
                    interpolationScaler.outputTexture = slot.interpolatedScaled[index]
                    interpolationScaler.inputContentWidth = linear.width
                    interpolationScaler.inputContentHeight = linear.height
                    interpolationScaler.encode(commandBuffer: commandBuffer)
                    motion = slot.interpolatedScaled[index]
                }
                let protected = slot.protectedTextures[index]
                try encodeHUDProtect(commandBuffer, slot: slot, interpolated: motion, anchor: slot.realScaled, destination: protected)
                let output = nextOutputTexture()
                try encodeGradeAndFinish(commandBuffer, slot: slot, input: protected, before: source.texture, output: output, seed: seed)
                frames.append(OutputFrame(texture: output, phase: phases[index], isInterpolated: true))
            }
        }
        return EncodedFrame(commandBuffer: commandBuffer, realOutput: realOutput, interpolated: frames, key: key)
    }

    private func encodeScalerInputs(_ commandBuffer: MTLCommandBuffer, slot: FrameSlot) throws -> (CVPixelBuffer?, CVPixelBuffer?) {
        var srSource: CVPixelBuffer?
        var interpolationSource: CVPixelBuffer?
        if let superResolution {
            let buffer = try superResolution.makeSourceBuffer()
            try encodeLinearToYUV(commandBuffer, linear: slot.repaired, destination: buffer)
            srSource = buffer
        }
        if let interpolation, case .videoToolbox(.source) = backend.interpolation {
            if let srSource, sharesSourceFormat {
                interpolationSource = srSource
            } else {
                let buffer = try interpolation.makeSourceBuffer()
                try encodeLinearToYUV(commandBuffer, linear: slot.repaired, destination: buffer)
                interpolationSource = buffer
            }
        }
        return (srSource, interpolationSource)
    }

    public func renderReference(_ pixelBuffer: CVPixelBuffer) throws -> MTLTexture {
        let source = try context.texture(from: pixelBuffer, plane: 0, format: .bgra8Unorm)
        let output = try context.makeTexture(width: configuration.outputWidth, height: configuration.outputHeight, label: "reference")
        var gpu: Double = 0
        try runCommands(gpuSeconds: &gpu) { commandBuffer in
            var uniforms = FinishUniforms(rec709ToP3: ColorMatrices.rec709ToP3, params0: SIMD4(0, 0, 0, 1), params1: .zero)
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
            encoder.setTexture(source.texture, index: 0)
            encoder.setTexture(source.texture, index: 1)
            encoder.setTexture(output, index: 2)
            encoder.setBytes(&uniforms, length: MemoryLayout<FinishUniforms>.stride, index: 0)
            context.dispatch(encoder, pipeline: try context.pipeline("finish"), width: output.width, height: output.height)
            encoder.endEncoding()
        }
        return output
    }

    private func currentPlan(sourceFPS: Double, bypass: Bool) -> InterpolationPlan {
        var plan = InterpolationPlanner.plan(profile: configuration.profile, sourceFPS: sourceFPS, displayHz: configuration.displayHz, sceneCut: bypass, rateCap: governor.rateCap)
        guard let interpolation else {
            if !plan.phases.isEmpty {
                plan = InterpolationPlan(phases: [], outputFPS: sourceFPS, vsyncsPerOutputFrame: min(configuration.displayHz, 120) / sourceFPS, reason: backend.interpolation.displayName)
            }
            return plan
        }
        let capacity = (1 << interpolation.processorFrameCount) - 1
        if plan.phases.count > capacity {
            plan.phases = Array(plan.phases.prefix(capacity))
        }
        return plan
    }

    private func uploadMask(_ mask: [Float], into texture: MTLTexture) {
        let geometry = analyzer.geometry
        mask.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, geometry.width, geometry.height), mipmapLevel: 0, withBytes: bytes.baseAddress!, bytesPerRow: geometry.width * MemoryLayout<Float>.stride)
        }
    }

    private func runCommands(gpuSeconds: inout Double, _ encode: (MTLCommandBuffer) throws -> Void) throws {
        guard let commandBuffer = context.queue.makeCommandBuffer() else { throw StreamLoomError.unsupported("command buffer") }
        try encode(commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        gpuSeconds += max(commandBuffer.gpuEndTime - commandBuffer.gpuStartTime, 0)
    }

    private func encodeRepair(_ commandBuffer: MTLCommandBuffer, slot: FrameSlot, input: MTLTexture, seed: UInt32) throws {
        let profile = configuration.profile
        var uniforms = RepairUniforms(
            params0: SIMD4(profile.deblockStrength, profile.debandStrength, 1.0 / 255.0, Float(seed % 65_521)),
            params1: SIMD4(Float(configuration.sourceWidth), Float(configuration.sourceHeight), 0.5 / 255.0, 0)
        )
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        encoder.setBytes(&uniforms, length: MemoryLayout<RepairUniforms>.stride, index: 0)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(slot.deblocked, index: 1)
        context.dispatch(encoder, pipeline: try context.pipeline("deblock"), width: slot.deblocked.width, height: slot.deblocked.height)
        encoder.setTexture(slot.deblocked, index: 0)
        encoder.setTexture(slot.repaired, index: 1)
        context.dispatch(encoder, pipeline: try context.pipeline("deband_linearize"), width: slot.repaired.width, height: slot.repaired.height)
        encoder.endEncoding()
    }

    private func encodeLinearToYUV(_ commandBuffer: MTLCommandBuffer, linear: MTLTexture, destination: CVPixelBuffer) throws {
        let luma = try context.texture(from: destination, plane: 0, format: .r8Unorm)
        let chroma = try context.texture(from: destination, plane: 1, format: .rg8Unorm)
        var size = SIMD2<UInt32>(UInt32(linear.width), UInt32(linear.height))
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        encoder.setTexture(linear, index: 0)
        encoder.setTexture(luma.texture, index: 1)
        encoder.setTexture(chroma.texture, index: 2)
        encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
        context.dispatch(encoder, pipeline: try context.pipeline("linear_to_yuv420"), width: (linear.width + 1) / 2, height: (linear.height + 1) / 2)
        encoder.endEncoding()
        commandBuffer.addCompletedHandler { _ in withExtendedLifetime((luma, chroma)) {} }
    }

    private func encodeYUVToLinear(_ commandBuffer: MTLCommandBuffer, source: CVPixelBuffer, destination: MTLTexture) throws {
        let luma = try context.texture(from: source, plane: 0, format: .r8Unorm)
        let chroma = try context.texture(from: source, plane: 1, format: .rg8Unorm)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        encoder.setTexture(luma.texture, index: 0)
        encoder.setTexture(chroma.texture, index: 1)
        encoder.setTexture(destination, index: 2)
        context.dispatch(encoder, pipeline: try context.pipeline("yuv420_to_linear"), width: destination.width, height: destination.height)
        encoder.endEncoding()
        commandBuffer.addCompletedHandler { _ in withExtendedLifetime((luma, chroma)) {} }
    }

    private func encodeGuidedYUVToLinear(_ commandBuffer: MTLCommandBuffer, enhanced: CVPixelBuffer, reference: CVPixelBuffer, destination: MTLTexture) throws {
        let luma = try context.texture(from: enhanced, plane: 0, format: .r8Unorm)
        let chroma = try context.texture(from: enhanced, plane: 1, format: .rg8Unorm)
        let referenceLuma = try context.texture(from: reference, plane: 0, format: .r8Unorm)
        let referenceChroma = try context.texture(from: reference, plane: 1, format: .rg8Unorm)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        encoder.setTexture(luma.texture, index: 0)
        encoder.setTexture(chroma.texture, index: 1)
        encoder.setTexture(referenceLuma.texture, index: 2)
        encoder.setTexture(referenceChroma.texture, index: 3)
        encoder.setTexture(destination, index: 4)
        context.dispatch(encoder, pipeline: try context.pipeline("yuv420_guided_to_linear"), width: destination.width, height: destination.height)
        encoder.endEncoding()
        commandBuffer.addCompletedHandler { _ in withExtendedLifetime((luma, chroma, referenceLuma, referenceChroma)) {} }
    }

    private func encodeHUDProtect(_ commandBuffer: MTLCommandBuffer, slot: FrameSlot, interpolated: MTLTexture, anchor: MTLTexture, destination: MTLTexture) throws {
        var uniforms = BlendUniforms(params0: SIMD4(configuration.profile.hudProtection ? 1 : 0, 0, 0, 0))
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        encoder.setTexture(interpolated, index: 0)
        encoder.setTexture(anchor, index: 1)
        encoder.setTexture(slot.mask, index: 2)
        encoder.setTexture(destination, index: 3)
        encoder.setBytes(&uniforms, length: MemoryLayout<BlendUniforms>.stride, index: 0)
        context.dispatch(encoder, pipeline: try context.pipeline("hud_protect"), width: destination.width, height: destination.height)
        encoder.endEncoding()
    }

    private func encodeGradeAndFinish(_ commandBuffer: MTLCommandBuffer, slot: FrameSlot, input: MTLTexture, before: MTLTexture, output: MTLTexture, seed: UInt32) throws {
        let graded = slot.graded
        let profile = configuration.profile
        let parameters = GradeParameters(profile: profile, displayHeadroom: configuration.displayHeadroom)
        let radius = Float(max(backend.scaledWidth, 1)) / Float(max(configuration.sourceWidth, 1)) * 2.5
        var gradeUniforms = GradeUniforms(parameters: parameters, microContrastRadius: radius)
        var finishUniforms = FinishUniforms(
            rec709ToP3: ColorMatrices.rec709ToP3,
            params0: SIMD4(profile.sharpening, profile.grain, Float(seed % 65_521), configuration.wipePosition ?? -1),
            params1: SIMD4(Float(output.width), Float(output.height), Float(configuration.sourceWidth), Float(configuration.sourceHeight))
        )
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw StreamLoomError.unsupported("encoder") }
        encoder.setTexture(input, index: 0)
        encoder.setTexture(graded, index: 1)
        encoder.setBytes(&gradeUniforms, length: MemoryLayout<GradeUniforms>.stride, index: 0)
        context.dispatch(encoder, pipeline: try context.pipeline("grade"), width: graded.width, height: graded.height)
        encoder.memoryBarrier(scope: .textures)
        encoder.setTexture(graded, index: 0)
        encoder.setTexture(before, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setBytes(&finishUniforms, length: MemoryLayout<FinishUniforms>.stride, index: 0)
        context.dispatch(encoder, pipeline: try context.pipeline("finish"), width: output.width, height: output.height)
        encoder.endEncoding()
    }

    private func nextOutputTexture() -> MTLTexture {
        let texture = outputRing[ringIndex]
        ringIndex = (ringIndex + 1) % outputRing.count
        return texture
    }
}
