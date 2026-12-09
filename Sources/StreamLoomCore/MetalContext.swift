import CoreVideo
import Foundation
import Metal
import simd

public enum StreamLoomError: Error, CustomStringConvertible, Sendable {
    case metalUnavailable
    case shaderCompilation(String)
    case missingFunction(String)
    case textureCreation(String)
    case pixelBuffer(String)
    case videoToolbox(String)
    case unsupported(String)

    public var description: String {
        switch self {
        case .metalUnavailable: "Metal device unavailable"
        case .shaderCompilation(let message): "Shader compilation failed: \(message)"
        case .missingFunction(let name): "Missing Metal function \(name)"
        case .textureCreation(let message): "Texture creation failed: \(message)"
        case .pixelBuffer(let message): "Pixel buffer error: \(message)"
        case .videoToolbox(let message): "VideoToolbox error: \(message)"
        case .unsupported(let message): "Unsupported: \(message)"
        }
    }
}

public struct RepairUniforms {
    public var params0: SIMD4<Float>
    public var params1: SIMD4<Float>

    public init(params0: SIMD4<Float>, params1: SIMD4<Float>) {
        self.params0 = params0
        self.params1 = params1
    }
}

public struct GradeUniforms {
    public var rec709ToP3: simd_float3x3
    public var p3ToLMS: simd_float3x3
    public var lmsToP3: simd_float3x3
    public var lmsToLab: simd_float3x3
    public var labToLMS: simd_float3x3
    public var luminance: SIMD4<Float>
    public var params0: SIMD4<Float>
    public var params1: SIMD4<Float>

    public init(parameters: GradeParameters, microContrastRadius: Float) {
        rec709ToP3 = ColorMatrices.rec709ToP3
        p3ToLMS = ColorMatrices.p3ToLMS
        lmsToP3 = ColorMatrices.lmsToP3
        lmsToLab = ColorMatrices.lmsCubeRootToLab
        labToLMS = ColorMatrices.labToLMSCubeRoot
        luminance = SIMD4(ColorMatrices.p3Luminance, microContrastRadius)
        params0 = SIMD4(parameters.vibrance, parameters.skinProtection, parameters.turfRolloff, parameters.shadowRecovery)
        params1 = SIMD4(parameters.microContrast, parameters.curve.threshold, parameters.curve.peak, parameters.curve.exponent)
    }
}

public struct FinishUniforms {
    public var rec709ToP3: simd_float3x3
    public var params0: SIMD4<Float>
    public var params1: SIMD4<Float>

    public init(rec709ToP3: simd_float3x3, params0: SIMD4<Float>, params1: SIMD4<Float>) {
        self.rec709ToP3 = rec709ToP3
        self.params0 = params0
        self.params1 = params1
    }
}

public struct BlendUniforms {
    public var params0: SIMD4<Float>
}

public final class MetalContext: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let library: MTLLibrary
    public let compileDiagnostics: String?
    let textureCache: CVMetalTextureCache
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private let lock = NSLock()

    public static let kernelNames = [
        "analyze_luma_thumbnail", "deblock", "deband_linearize", "linear_to_yuv420", "yuv420_to_linear", "yuv420_guided_to_linear",
        "hud_protect", "grade", "finish", "encode_display", "probe_oklab_roundtrip", "probe_grade"
    ]

    public init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw StreamLoomError.metalUnavailable }
        self.device = device
        self.queue = queue
        queue.label = "StreamLoom.pipeline"
        let compiled = try MetalContext.compile(device: device)
        library = compiled.library
        compileDiagnostics = compiled.diagnostics
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw StreamLoomError.textureCreation("CVMetalTextureCache")
        }
        textureCache = cache
        for name in MetalContext.kernelNames {
            _ = try pipeline(name)
        }
    }

    static func compile(device: MTLDevice) throws -> (library: MTLLibrary, diagnostics: String?) {
        let options = MTLCompileOptions()
        options.mathMode = .relaxed
        options.languageVersion = .version3_2
        let semaphore = DispatchSemaphore(value: 0)
        let box = CompileResultBox()
        device.makeLibrary(source: ShaderSource.pipeline, options: options) { library, error in
            box.library = library
            box.error = error
            semaphore.signal()
        }
        semaphore.wait()
        guard let library = box.library else {
            throw StreamLoomError.shaderCompilation(box.error.map { String(describing: $0) } ?? "unknown")
        }
        return (library, box.error.map { String(describing: $0) })
    }

    public func pipeline(_ name: String) throws -> MTLComputePipelineState {
        lock.lock()
        defer { lock.unlock() }
        if let cached = pipelines[name] { return cached }
        guard let function = library.makeFunction(name: name) else { throw StreamLoomError.missingFunction(name) }
        let state = try device.makeComputePipelineState(function: function)
        pipelines[name] = state
        return state
    }

    public func makeTexture(width: Int, height: Int, format: MTLPixelFormat = .rgba16Float, usage: MTLTextureUsage = [.shaderRead, .shaderWrite], label: String? = nil) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(width, 1), height: max(height, 1), mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw StreamLoomError.textureCreation("\(width)x\(height) \(format)")
        }
        texture.label = label
        return texture
    }

    public func makeSharedTexture(width: Int, height: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw StreamLoomError.textureCreation("shared \(width)x\(height)")
        }
        return texture
    }

    public func texture(from pixelBuffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) throws -> PixelBufferTexture {
        let planar = CVPixelBufferIsPlanar(pixelBuffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) : CVPixelBufferGetWidth(pixelBuffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) : CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil, format, width, height, plane, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else {
            throw StreamLoomError.textureCreation("CVPixelBuffer plane \(plane) status \(status)")
        }
        return PixelBufferTexture(texture: texture, backing: cvTexture, pixelBuffer: pixelBuffer)
    }

    public func flushTextureCache() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    public func dispatch(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        encoder.setComputePipelineState(pipeline)
        let w = pipeline.threadExecutionWidth
        let h = max(pipeline.maxTotalThreadsPerThreadgroup / w, 1)
        encoder.dispatchThreads(MTLSize(width: max(width, 1), height: max(height, 1), depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: min(h, 16), depth: 1))
    }
}

final class CompileResultBox: @unchecked Sendable {
    var library: MTLLibrary?
    var error: Error?
}

public struct PixelBufferTexture: @unchecked Sendable {
    public let texture: MTLTexture
    let backing: CVMetalTexture
    public let pixelBuffer: CVPixelBuffer
}
