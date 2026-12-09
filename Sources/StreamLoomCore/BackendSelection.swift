import Foundation
import Metal
import MetalFX
import VideoToolbox

public struct ScalerCapabilities: Sendable {
    public var superResolutionSupported: Bool
    public var superResolutionMinimumDimension: Int
    public var superResolutionMaximumDimension: Int
    public var superResolutionFactors: @Sendable (Int, Int) -> [Float]
    public var superResolutionMaximumPixels: @Sendable (Float) -> Int?
    public var interpolationSupported: Bool
    public var interpolationMaximumDimension: Int?
    public var interpolationMaximumPixels: Int?
    public var temporalNoiseSupported: Bool
    public var metalFXSpatialSupported: Bool

    public init(
        superResolutionSupported: Bool,
        superResolutionMinimumDimension: Int,
        superResolutionMaximumDimension: Int,
        superResolutionFactors: @escaping @Sendable (Int, Int) -> [Float],
        superResolutionMaximumPixels: @escaping @Sendable (Float) -> Int?,
        interpolationSupported: Bool,
        interpolationMaximumDimension: Int?,
        interpolationMaximumPixels: Int?,
        temporalNoiseSupported: Bool,
        metalFXSpatialSupported: Bool
    ) {
        self.superResolutionSupported = superResolutionSupported
        self.superResolutionMinimumDimension = superResolutionMinimumDimension
        self.superResolutionMaximumDimension = superResolutionMaximumDimension
        self.superResolutionFactors = superResolutionFactors
        self.superResolutionMaximumPixels = superResolutionMaximumPixels
        self.interpolationSupported = interpolationSupported
        self.interpolationMaximumDimension = interpolationMaximumDimension
        self.interpolationMaximumPixels = interpolationMaximumPixels
        self.temporalNoiseSupported = temporalNoiseSupported
        self.metalFXSpatialSupported = metalFXSpatialSupported
    }

    public static func live(device: MTLDevice? = MTLCreateSystemDefaultDevice()) -> ScalerCapabilities {
        let sr = VTLowLatencySuperResolutionScalerConfiguration.self
        let fi = VTLowLatencyFrameInterpolationConfiguration.self
        return ScalerCapabilities(
            superResolutionSupported: sr.isSupported,
            superResolutionMinimumDimension: Int(sr.minimumDimensions?.width ?? 96),
            superResolutionMaximumDimension: Int(sr.maximumDimensions?.width ?? 0),
            superResolutionFactors: { width, height in
                VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: width, frameHeight: height)
            },
            superResolutionMaximumPixels: { factor in
                VTLowLatencySuperResolutionScalerConfiguration.maximumPixelCount(forSpatialScaleFactor: factor)
            },
            interpolationSupported: fi.isSupported,
            interpolationMaximumDimension: fi.maximumDimension(forSpatialScaleFactor: 1),
            interpolationMaximumPixels: fi.maximumPixelCount(forSpatialScaleFactor: 1),
            temporalNoiseSupported: VTTemporalNoiseFilterConfiguration.isSupported,
            metalFXSpatialSupported: device.map { MTLFXSpatialScalerDescriptor.supportsDevice($0) } ?? false
        )
    }

    public func interpolationFits(width: Int, height: Int) -> Bool {
        guard interpolationSupported else { return false }
        if let maximum = interpolationMaximumDimension, max(width, height) > maximum { return false }
        if let pixels = interpolationMaximumPixels, width * height > pixels { return false }
        return true
    }
}

public enum ScalerBackend: Equatable, Sendable {
    case videoToolboxSuperResolution(scale: Float)
    case metalFXSpatial
    case bilinear

    public var displayName: String {
        switch self {
        case .videoToolboxSuperResolution(let scale): "VTFrameProcessor SR \(String(format: "%.1f", scale))x"
        case .metalFXSpatial: "MetalFX Spatial"
        case .bilinear: "Bilinear"
        }
    }
}

public enum InterpolationDomain: String, Equatable, Sendable, CaseIterable {
    case upscaled
    case source
}

public enum InterpolationDomainPreference: String, Equatable, Sendable, CaseIterable {
    case automatic
    case upscaled
    case source

    public static let automaticUpscaledPixelLimit = 1280 * 720
}

public enum InterpolationBackend: Equatable, Sendable {
    case videoToolbox(domain: InterpolationDomain)
    case unavailable(String)

    public var displayName: String {
        switch self {
        case .videoToolbox(let domain): "VTFrameProcessor FI (\(domain == .upscaled ? "post-SR" : "pre-scale"))"
        case .unavailable(let reason): "Off (\(reason))"
        }
    }
}

public struct BackendPlan: Equatable, Sendable {
    public var scaler: ScalerBackend
    public var interpolation: InterpolationBackend
    public var temporalDenoise: Float
    public var scaledWidth: Int
    public var scaledHeight: Int
    public var fallbackReason: String?
}

public enum BackendSelector {
    public static func select(sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int, profile: ModeProfile, capabilities: ScalerCapabilities, forceSpatialFallback: Bool = false, domainPreference: InterpolationDomainPreference = .automatic) -> BackendPlan {
        let desired = max(Float(targetWidth) / Float(sourceWidth), Float(targetHeight) / Float(sourceHeight))
        var scaler: ScalerBackend = .bilinear
        var fallbackReason: String?
        var scaledWidth = sourceWidth
        var scaledHeight = sourceHeight
        let needsScaling = desired > 1.05
        if needsScaling && profile.superResolution {
            let factors = capabilities.superResolutionSupported
                ? capabilities.superResolutionFactors(sourceWidth, sourceHeight).filter { factor in
                    guard let pixels = capabilities.superResolutionMaximumPixels(factor) else { return true }
                    return sourceWidth * sourceHeight <= pixels
                }.sorted()
                : []
            if forceSpatialFallback {
                fallbackReason = "GPU budget exceeded"
            } else if !capabilities.superResolutionSupported {
                fallbackReason = "VT super-resolution unsupported on this device"
            } else if factors.isEmpty {
                fallbackReason = "source \(sourceWidth)x\(sourceHeight) outside VT super-resolution range"
            }
            if fallbackReason == nil {
                let chosen = factors.first { $0 >= desired - 0.01 } ?? factors.last!
                scaler = .videoToolboxSuperResolution(scale: chosen)
                scaledWidth = Int((Float(sourceWidth) * chosen).rounded())
                scaledHeight = Int((Float(sourceHeight) * chosen).rounded())
            } else if capabilities.metalFXSpatialSupported {
                scaler = .metalFXSpatial
                scaledWidth = targetWidth
                scaledHeight = targetHeight
            }
        } else if needsScaling && capabilities.metalFXSpatialSupported {
            scaler = .metalFXSpatial
            scaledWidth = targetWidth
            scaledHeight = targetHeight
        }
        let wantsInterpolation = profile.motion == .interpolateTo60 || profile.motion == .interpolateTo120 || profile.cinemaDeJudder
        let interpolation: InterpolationBackend
        if !wantsInterpolation {
            interpolation = .unavailable("mode keeps native cadence")
        } else if !capabilities.interpolationSupported {
            interpolation = .unavailable("VT frame interpolation unsupported")
        } else if case .videoToolboxSuperResolution = scaler, capabilities.interpolationFits(width: scaledWidth, height: scaledHeight), prefersUpscaledDomain(domainPreference, scaledPixels: scaledWidth * scaledHeight, sourceFits: capabilities.interpolationFits(width: sourceWidth, height: sourceHeight)) {
            interpolation = .videoToolbox(domain: .upscaled)
        } else if capabilities.interpolationFits(width: sourceWidth, height: sourceHeight) {
            interpolation = .videoToolbox(domain: .source)
        } else {
            interpolation = .unavailable("source exceeds VT interpolation limits")
        }
        let denoise = capabilities.temporalNoiseSupported ? profile.temporalDenoise : 0
        return BackendPlan(scaler: scaler, interpolation: interpolation, temporalDenoise: denoise, scaledWidth: scaledWidth, scaledHeight: scaledHeight, fallbackReason: fallbackReason)
    }

    static func prefersUpscaledDomain(_ preference: InterpolationDomainPreference, scaledPixels: Int, sourceFits: Bool) -> Bool {
        switch preference {
        case .upscaled: return true
        case .source: return !sourceFits
        case .automatic: return scaledPixels <= InterpolationDomainPreference.automaticUpscaledPixelLimit || !sourceFits
        }
    }
}
