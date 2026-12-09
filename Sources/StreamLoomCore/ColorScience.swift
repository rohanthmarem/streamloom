import Foundation
import simd

public enum ColorMatrices {
    public static let rec709ToXYZ = simd_float3x3(rows: [
        SIMD3(0.4123907993, 0.3575843394, 0.1804807884),
        SIMD3(0.2126390059, 0.7151686788, 0.0721923054),
        SIMD3(0.0193308187, 0.1191947798, 0.9505321522)
    ])

    public static let displayP3ToXYZ = simd_float3x3(rows: [
        SIMD3(0.4865709486, 0.2656676932, 0.1982172852),
        SIMD3(0.2289745641, 0.6917385218, 0.0792869141),
        SIMD3(0.0000000000, 0.0451133819, 1.0439443689)
    ])

    public static let xyzToLMS = simd_float3x3(rows: [
        SIMD3(0.8189330101, 0.3618667424, -0.1288597137),
        SIMD3(0.0329845436, 0.9293118715, 0.0361456387),
        SIMD3(0.0482003018, 0.2643662691, 0.6338517070)
    ])

    public static let lmsCubeRootToLab = simd_float3x3(rows: [
        SIMD3(0.2104542553, 0.7936177850, -0.0040720468),
        SIMD3(1.9779984951, -2.4285922050, 0.4505937099),
        SIMD3(0.0259040371, 0.7827717662, -0.8086757660)
    ])

    public static let rec709ToP3 = displayP3ToXYZ.inverse * rec709ToXYZ
    public static let p3ToRec709 = rec709ToP3.inverse
    public static let p3ToLMS = xyzToLMS * displayP3ToXYZ
    public static let lmsToP3 = p3ToLMS.inverse
    public static let labToLMSCubeRoot = lmsCubeRootToLab.inverse
    public static let p3Luminance = SIMD3<Float>(displayP3ToXYZ[0][1], displayP3ToXYZ[1][1], displayP3ToXYZ[2][1])
}

public enum TransferFunction {
    public static func srgbToLinear(_ v: Float) -> Float {
        let a = abs(v)
        let linear = a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4)
        return v < 0 ? -linear : linear
    }

    public static func linearToSrgb(_ v: Float) -> Float {
        let a = abs(v)
        let encoded = a <= 0.0031308 ? a * 12.92 : 1.055 * pow(a, 1 / 2.4) - 0.055
        return v < 0 ? -encoded : encoded
    }

    public static func srgbToLinear(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(srgbToLinear(v.x), srgbToLinear(v.y), srgbToLinear(v.z))
    }

    public static func linearToSrgb(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(linearToSrgb(v.x), linearToSrgb(v.y), linearToSrgb(v.z))
    }
}

public struct OKLCh: Equatable, Sendable {
    public var lightness: Float
    public var chroma: Float
    public var hueDegrees: Float

    public init(lightness: Float, chroma: Float, hueDegrees: Float) {
        self.lightness = lightness
        self.chroma = chroma
        self.hueDegrees = hueDegrees
    }
}

public enum OKLab {
    public static func fromLinearP3(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let lms = ColorMatrices.p3ToLMS * rgb
        let root = SIMD3(cbrtf(lms.x), cbrtf(lms.y), cbrtf(lms.z))
        return ColorMatrices.lmsCubeRootToLab * root
    }

    public static func toLinearP3(_ lab: SIMD3<Float>) -> SIMD3<Float> {
        let root = ColorMatrices.labToLMSCubeRoot * lab
        return ColorMatrices.lmsToP3 * (root * root * root)
    }

    public static func lch(fromLab lab: SIMD3<Float>) -> OKLCh {
        let chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
        var hue = atan2(lab.z, lab.y) * 180 / .pi
        if hue < 0 { hue += 360 }
        return OKLCh(lightness: lab.x, chroma: chroma, hueDegrees: hue)
    }

    public static func lab(fromLCh lch: OKLCh) -> SIMD3<Float> {
        let radians = lch.hueDegrees * .pi / 180
        return SIMD3(lch.lightness, lch.chroma * cos(radians), lch.chroma * sin(radians))
    }
}

public enum PerceptualMath {
    public static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    public static func hueWindow(_ hue: Float, center: Float, halfWidth: Float, feather: Float) -> Float {
        var delta = abs(hue - center).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta = 360 - delta }
        return 1 - smoothstep(halfWidth, halfWidth + feather, delta)
    }

    public static func skinMask(_ lch: OKLCh) -> Float {
        let hue = hueWindow(lch.hueDegrees, center: 52, halfWidth: 20, feather: 16)
        let chromaGate = smoothstep(0.015, 0.04, lch.chroma) * (1 - smoothstep(0.17, 0.24, lch.chroma))
        let lightnessGate = smoothstep(0.18, 0.32, lch.lightness) * (1 - smoothstep(0.93, 0.99, lch.lightness))
        return hue * chromaGate * lightnessGate
    }

    public static func turfMask(_ lch: OKLCh) -> Float {
        hueWindow(lch.hueDegrees, center: 138, halfWidth: 22, feather: 18) * smoothstep(0.03, 0.08, lch.chroma)
    }

    public static func vibranceGain(chroma: Float, vibrance: Float, skin: Float, skinProtection: Float) -> Float {
        let saturationLevel = min(chroma / 0.26, 1)
        let mutedWeight = (1 - saturationLevel) * (1 - saturationLevel)
        let protection = 1 - skin * skinProtection
        return 1 + vibrance * mutedWeight * protection
    }

    public static func softKnee(_ value: Float, knee: Float, limit: Float) -> Float {
        guard value > knee else { return value }
        let span = limit - knee
        let excess = value - knee
        return knee + span * excess / (span + excess)
    }

    public static func turfRolloff(original: Float, boosted: Float, weight: Float) -> Float {
        let boost = max(boosted - original, 0)
        let saturationGuard = smoothstep(0.06, 0.18, original)
        let limited = boost * (1 - weight * saturationGuard)
        let ceiling = max(original, softKnee(original + limited, knee: 0.2, limit: 0.32))
        return min(original + limited, ceiling)
    }

    public static func shadowRecovery(lightness: Float, amount: Float) -> Float {
        let shoulder = (1 - lightness)
        return lightness + amount * lightness * shoulder * shoulder * shoulder * shoulder * 1.6
    }

    public static func microContrast(lightness: Float, localMean: Float, amount: Float) -> Float {
        let detail = lightness - localMean
        let midtoneWeight = 4 * lightness * (1 - lightness)
        let bounded = detail / (1 + abs(detail) * 8)
        return max(lightness + amount * bounded * midtoneWeight, 0)
    }

    public static func isInsideUnitGamut(_ rgb: SIMD3<Float>, tolerance: Float = 1e-4) -> Bool {
        rgb.min() >= -tolerance && rgb.max() <= 1 + tolerance
    }

    public static func gamutFitScale(lightness: Float, ab: SIMD2<Float>, iterations: Int = 8) -> Float {
        if isInsideUnitGamut(OKLab.toLinearP3(SIMD3(lightness, ab.x, ab.y))) { return 1 }
        var low: Float = 0
        var high: Float = 1
        for _ in 0..<iterations {
            let mid = (low + high) * 0.5
            let scaled = ab * mid
            if isInsideUnitGamut(OKLab.toLinearP3(SIMD3(lightness, scaled.x, scaled.y))) { low = mid } else { high = mid }
        }
        return low
    }
}

public struct InverseToneMapCurve: Equatable, Sendable {
    public static let diffuseWhite: Float = 0.90
    public static let diffuseWhiteCeiling: Float = 1.0

    public let threshold: Float
    public let peak: Float
    public let exponent: Float

    public init(threshold: Float, modePeak: Float, displayHeadroom: Float) {
        let effectivePeak = max(1, min(modePeak, displayHeadroom))
        self.threshold = min(max(threshold, 0.05), 0.95)
        self.peak = effectivePeak
        self.exponent = InverseToneMapCurve.exponentAnchoringDiffuseWhite(threshold: self.threshold, peak: effectivePeak)
    }

    static func exponentAnchoringDiffuseWhite(threshold: Float, peak: Float) -> Float {
        let lift = peak - 1
        guard lift > 1e-4, diffuseWhite > threshold else { return 2 }
        let position = (diffuseWhite - threshold) / (1 - threshold)
        let allowed = (diffuseWhiteCeiling - diffuseWhite) / lift
        guard allowed < 1 else { return 2 }
        let required = log(allowed) / log(position)
        return max(2, required + 0.05)
    }

    public func mapLuminance(_ y: Float, protection: Float = 0) -> Float {
        guard y > threshold else { return y }
        let x = min((y - threshold) / (1 - threshold), 1)
        let lift = (peak - 1) * (1 - min(max(protection, 0), 1))
        return y + lift * pow(x, exponent)
    }

    public func expansionGain(_ y: Float, protection: Float = 0) -> Float {
        guard y > 1e-5 else { return 1 }
        return mapLuminance(y, protection: protection) / y
    }
}

public struct GradeParameters: Equatable, Sendable {
    public var vibrance: Float
    public var skinProtection: Float
    public var turfRolloff: Float
    public var shadowRecovery: Float
    public var microContrast: Float
    public var curve: InverseToneMapCurve

    public init(profile: ModeProfile, displayHeadroom: Float) {
        vibrance = profile.vibrance
        skinProtection = profile.skinProtection
        turfRolloff = profile.turfRolloff
        shadowRecovery = profile.shadowRecovery
        microContrast = profile.microContrast
        curve = InverseToneMapCurve(threshold: profile.edrThreshold, modePeak: profile.edrPeak, displayHeadroom: displayHeadroom)
    }
}

public struct GradeResult: Sendable {
    public var linearP3: SIMD3<Float>
    public var skinMask: Float
    public var vibranceGain: Float
}

public enum ReferenceGrader {
    public static func grade(linearRec709 input: SIMD3<Float>, localMeanLightness: Float? = nil, parameters: GradeParameters) -> GradeResult {
        let p3 = ColorMatrices.rec709ToP3 * simd_clamp(input, SIMD3(repeating: 0), SIMD3(repeating: 1))
        let lab = OKLab.fromLinearP3(p3)
        let lch = OKLab.lch(fromLab: lab)
        let skin = PerceptualMath.skinMask(lch)
        let gain = PerceptualMath.vibranceGain(chroma: lch.chroma, vibrance: parameters.vibrance, skin: skin, skinProtection: parameters.skinProtection)
        var chroma = lch.chroma * gain
        let turf = PerceptualMath.turfMask(lch) * parameters.turfRolloff
        if turf > 0 {
            chroma = PerceptualMath.turfRolloff(original: lch.chroma, boosted: chroma, weight: turf)
        }
        var lightness = PerceptualMath.shadowRecovery(lightness: lch.lightness, amount: parameters.shadowRecovery * (1 - skin * 0.5))
        if let mean = localMeanLightness {
            lightness = PerceptualMath.microContrast(lightness: lightness, localMean: mean, amount: parameters.microContrast * (1 - skin * parameters.skinProtection))
        }
        lightness = min(lightness, 1)
        let ab = lch.chroma > 1e-6 ? SIMD2(lab.y, lab.z) * (chroma / lch.chroma) : .zero
        let fitted = ab * PerceptualMath.gamutFitScale(lightness: lightness, ab: ab)
        var graded = OKLab.toLinearP3(SIMD3(lightness, fitted.x, fitted.y))
        graded = simd_clamp(graded, SIMD3(repeating: 0), SIMD3(repeating: 1))
        let luminance = simd_dot(graded, ColorMatrices.p3Luminance)
        let expansion = parameters.curve.expansionGain(luminance, protection: skin * parameters.skinProtection)
        return GradeResult(linearP3: graded * expansion, skinMask: skin, vibranceGain: gain)
    }
}
