import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

final class PixelBufferPool: @unchecked Sendable {
    let pool: CVPixelBufferPool
    let width: Int
    let height: Int

    init(attributes: [String: Any], fallbackWidth: Int, fallbackHeight: Int, fallbackFormat: OSType) throws {
        var merged = attributes
        if merged[kCVPixelBufferPixelFormatTypeKey as String] == nil { merged[kCVPixelBufferPixelFormatTypeKey as String] = fallbackFormat }
        if merged[kCVPixelBufferWidthKey as String] == nil { merged[kCVPixelBufferWidthKey as String] = fallbackWidth }
        if merged[kCVPixelBufferHeightKey as String] == nil { merged[kCVPixelBufferHeightKey as String] = fallbackHeight }
        merged[kCVPixelBufferMetalCompatibilityKey as String] = true
        if merged[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { merged[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }
        width = (merged[kCVPixelBufferWidthKey as String] as? Int) ?? fallbackWidth
        height = (merged[kCVPixelBufferHeightKey as String] as? Int) ?? fallbackHeight
        var created: CVPixelBufferPool?
        let poolAttributes: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 6]
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, merged as CFDictionary, &created)
        guard status == kCVReturnSuccess, let created else { throw StreamLoomError.pixelBuffer("pool create status \(status)") }
        pool = created
    }

    static func make(width: Int, height: Int, format: OSType) throws -> PixelBufferPool {
        try PixelBufferPool(attributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ], fallbackWidth: width, fallbackHeight: height, fallbackFormat: format)
    }

    static func rec709Attachments() -> CFDictionary {
        [
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2
        ] as CFDictionary
    }

    func next() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw StreamLoomError.pixelBuffer("pool allocate status \(status)") }
        CVBufferSetAttachments(buffer, PixelBufferPool.rec709Attachments(), .shouldPropagate)
        return buffer
    }
}

final class FrameProcessorBox: @unchecked Sendable {
    let processor = VTFrameProcessor()
    let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    func start(_ configuration: some VTFrameProcessorConfiguration & Sendable) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.processor.startSession(configuration: configuration)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func encode(_ parameters: any VTFrameProcessorParameters, into commandBuffer: MTLCommandBuffer) {
        processor.process(with: commandBuffer, parameters: parameters)
    }

    func end() {
        processor.endSession()
    }
}

public final class SuperResolutionEngine: @unchecked Sendable {
    public let sourceWidth: Int
    public let sourceHeight: Int
    public let scale: Float
    let sourcePool: PixelBufferPool
    let destinationPool: PixelBufferPool
    let sourceAttributes: [String: Any]
    private let box = FrameProcessorBox(label: "StreamLoom.vt.superres")

    public var destinationWidth: Int { destinationPool.width }
    public var destinationHeight: Int { destinationPool.height }

    public init(width: Int, height: Int, scale: Float) async throws {
        sourceWidth = width
        sourceHeight = height
        self.scale = scale
        let configuration = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: scale)
        let outWidth = Int((Float(width) * scale).rounded())
        let outHeight = Int((Float(height) * scale).rounded())
        sourceAttributes = configuration.sourcePixelBufferAttributes
        sourcePool = try PixelBufferPool(attributes: configuration.sourcePixelBufferAttributes, fallbackWidth: width, fallbackHeight: height, fallbackFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        destinationPool = try PixelBufferPool(attributes: configuration.destinationPixelBufferAttributes, fallbackWidth: outWidth, fallbackHeight: outHeight, fallbackFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        try await box.start(configuration)
    }

    func makeSourceBuffer() throws -> CVPixelBuffer { try sourcePool.next() }

    public func makeProbeSource() throws -> CVPixelBuffer { try sourcePool.next() }

    public func encodeUpscale(_ source: CVPixelBuffer, time: CMTime, into commandBuffer: MTLCommandBuffer) throws -> CVPixelBuffer {
        let destination = try destinationPool.next()
        guard let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: time) else {
            throw StreamLoomError.videoToolbox("super-resolution frame wrap failed")
        }
        let parameters = VTLowLatencySuperResolutionScalerParameters(sourceFrame: sourceFrame, destinationFrame: destinationFrame)
        box.encode(parameters, into: commandBuffer)
        return destination
    }

    deinit { box.end() }
}

public final class FrameInterpolationEngine: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let processorFrameCount: Int
    let sourcePool: PixelBufferPool
    let destinationPool: PixelBufferPool
    let sourceAttributes: [String: Any]
    private let box = FrameProcessorBox(label: "StreamLoom.vt.interpolation")

    public init(width: Int, height: Int, processorFrameCount: Int) async throws {
        self.width = width
        self.height = height
        self.processorFrameCount = processorFrameCount
        guard let configuration = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: processorFrameCount) else {
            throw StreamLoomError.videoToolbox("frame interpolation configuration rejected \(width)x\(height) n=\(processorFrameCount)")
        }
        sourceAttributes = configuration.sourcePixelBufferAttributes
        sourcePool = try PixelBufferPool(attributes: configuration.sourcePixelBufferAttributes, fallbackWidth: width, fallbackHeight: height, fallbackFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        destinationPool = try PixelBufferPool(attributes: configuration.destinationPixelBufferAttributes, fallbackWidth: width, fallbackHeight: height, fallbackFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        try await box.start(configuration)
    }

    func makeSourceBuffer() throws -> CVPixelBuffer { try sourcePool.next() }

    public func makeProbeSource() throws -> CVPixelBuffer { try sourcePool.next() }

    public func encodeInterpolation(previous: CVPixelBuffer, previousTime: CMTime, current: CVPixelBuffer, currentTime: CMTime, phases: [Float], into commandBuffer: MTLCommandBuffer) throws -> [CVPixelBuffer] {
        guard !phases.isEmpty else { return [] }
        let destinations = try phases.map { _ in try destinationPool.next() }
        guard let previousFrame = VTFrameProcessorFrame(buffer: previous, presentationTimeStamp: previousTime),
              let currentFrame = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: currentTime) else {
            throw StreamLoomError.videoToolbox("interpolation frame wrap failed")
        }
        let span = CMTimeSubtract(currentTime, previousTime)
        let destinationFrames = try zip(destinations, phases).map { buffer, phase in
            let time = CMTimeAdd(previousTime, CMTimeMultiplyByFloat64(span, multiplier: Float64(phase)))
            guard let frame = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time) else {
                throw StreamLoomError.videoToolbox("interpolation destination wrap failed")
            }
            return frame
        }
        guard let parameters = VTLowLatencyFrameInterpolationParameters(sourceFrame: currentFrame, previousFrame: previousFrame, interpolationPhase: phases, destinationFrames: destinationFrames) else {
            throw StreamLoomError.videoToolbox("interpolation parameters rejected phases \(phases)")
        }
        box.encode(parameters, into: commandBuffer)
        return destinations
    }

    deinit { box.end() }
}

public final class TemporalDenoiseEngine: @unchecked Sendable {
    public static let workingFormat: OSType = 0x2638_7630
    public let width: Int
    public let height: Int
    let previousCapacity: Int
    let workingPool: PixelBufferPool
    let destinationPool: PixelBufferPool
    private var history: [VTFrameProcessorFrame] = []
    private let box = FrameProcessorBox(label: "StreamLoom.vt.denoise")

    public init(width: Int, height: Int) async throws {
        self.width = width
        self.height = height
        guard let configuration = VTTemporalNoiseFilterConfiguration(frameWidth: width, frameHeight: height, sourcePixelFormat: TemporalDenoiseEngine.workingFormat) else {
            throw StreamLoomError.videoToolbox("temporal noise filter configuration rejected")
        }
        previousCapacity = max(configuration.previousFrameCount ?? 1, 1)
        workingPool = try PixelBufferPool(attributes: configuration.sourcePixelBufferAttributes, fallbackWidth: width, fallbackHeight: height, fallbackFormat: TemporalDenoiseEngine.workingFormat)
        destinationPool = try PixelBufferPool(attributes: configuration.destinationPixelBufferAttributes, fallbackWidth: width, fallbackHeight: height, fallbackFormat: TemporalDenoiseEngine.workingFormat)
        try await box.start(configuration)
    }

    func makeWorkingBuffer() throws -> CVPixelBuffer { try workingPool.next() }

    public func makeProbeSource() throws -> CVPixelBuffer { try workingPool.next() }



    public func encodeDenoise(_ working: CVPixelBuffer, time: CMTime, strength: Float, discontinuity: Bool, recordHistory: Bool = true, into commandBuffer: MTLCommandBuffer) throws -> CVPixelBuffer {
        let destination = try destinationPool.next()
        guard let sourceFrame = VTFrameProcessorFrame(buffer: working, presentationTimeStamp: time),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: time) else {
            throw StreamLoomError.videoToolbox("denoise frame wrap failed")
        }
        let references = discontinuity ? [] : history
        guard let parameters = VTTemporalNoiseFilterParameters(sourceFrame: sourceFrame, nextFrames: [], previousFrames: references, destinationFrame: destinationFrame, filterStrength: min(max(strength, 0), 1), hasDiscontinuity: discontinuity) else {
            throw StreamLoomError.videoToolbox("denoise parameters rejected")
        }
        box.encode(parameters, into: commandBuffer)
        guard recordHistory else { return destination }
        history.append(sourceFrame)
        if history.count > previousCapacity { history.removeFirst(history.count - previousCapacity) }
        return destination
    }

    deinit { box.end() }
}
