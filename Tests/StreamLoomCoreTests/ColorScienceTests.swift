import Foundation
import Metal
import simd
import Testing
@testable import StreamLoomCore

func srgbBytes(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> {
    TransferFunction.srgbToLinear(SIMD3(Float(r), Float(g), Float(b)) / 255)
}

func lch(ofLinearRec709 rgb: SIMD3<Float>) -> OKLCh {
    OKLab.lch(fromLab: OKLab.fromLinearP3(ColorMatrices.rec709ToP3 * rgb))
}

let skinSamples: [SIMD3<Float>] = [
    srgbBytes(255, 219, 172), srgbBytes(241, 194, 125), srgbBytes(224, 172, 105),
    srgbBytes(198, 134, 66), srgbBytes(141, 85, 36), srgbBytes(232, 190, 172),
    srgbBytes(255, 224, 196), srgbBytes(92, 51, 23), srgbBytes(197, 140, 133)
]

let nonSkinSamples: [SIMD3<Float>] = [
    srgbBytes(30, 90, 200), srgbBytes(40, 160, 60), srgbBytes(128, 128, 128),
    srgbBytes(120, 40, 160), srgbBytes(20, 180, 190), srgbBytes(0, 0, 0)
]

struct ColorScienceTests {
    @Test func oklabRoundTripIsAccurateAcrossTheP3Cube() {
        var worst: Float = 0
        for r in stride(from: Float(0), through: 1, by: 0.0625) {
            for g in stride(from: Float(0), through: 1, by: 0.0625) {
                for b in stride(from: Float(0), through: 1, by: 0.0625) {
                    let rgb = SIMD3(r, g, b)
                    let lab = OKLab.fromLinearP3(rgb)
                    let back = OKLab.toLinearP3(OKLab.lab(fromLCh: OKLab.lch(fromLab: lab)))
                    worst = max(worst, simd_reduce_max(simd_abs(back - rgb)))
                }
            }
        }
        #expect(worst < 2e-5)
    }

    @Test func oklabMatchesPublishedReferenceValues() {
        let white = OKLab.fromLinearP3(SIMD3(1, 1, 1))
        #expect(abs(white.x - 1) < 1e-3)
        #expect(abs(white.y) < 1e-3 && abs(white.z) < 1e-3)
        let srgbRed = OKLab.fromLinearP3(ColorMatrices.rec709ToP3 * SIMD3(1, 0, 0))
        #expect(abs(srgbRed.x - 0.627955) < 2e-3)
        #expect(abs(srgbRed.y - 0.224863) < 2e-3)
        #expect(abs(srgbRed.z - 0.125846) < 2e-3)
    }

    @Test func transferFunctionRoundTrips() {
        for value in stride(from: Float(-0.5), through: 1.5, by: 0.01) {
            #expect(abs(TransferFunction.linearToSrgb(TransferFunction.srgbToLinear(value)) - value) < 1e-5)
        }
    }

    @Test func skinMaskSelectsSkinAndRejectsOtherHues() {
        for sample in skinSamples {
            #expect(PerceptualMath.skinMask(lch(ofLinearRec709: sample)) > 0.7, "skin sample \(sample) hue \(lch(ofLinearRec709: sample).hueDegrees)")
        }
        for sample in nonSkinSamples {
            #expect(PerceptualMath.skinMask(lch(ofLinearRec709: sample)) < 0.05, "non-skin sample \(sample)")
        }
    }

    @Test(arguments: EnhancementMode.processingModes)
    func skinProtectionAttenuatesVibranceOnFaces(mode: EnhancementMode) {
        let profile = ModeProfile.defaults(for: mode)!
        let parameters = GradeParameters(profile: profile, displayHeadroom: 1)
        for sample in skinSamples {
            let before = lch(ofLinearRec709: sample)
            let result = ReferenceGrader.grade(linearRec709: sample, parameters: parameters)
            let after = OKLab.lch(fromLab: OKLab.fromLinearP3(result.linearP3))
            let unprotectedGain = PerceptualMath.vibranceGain(chroma: before.chroma, vibrance: profile.vibrance, skin: 0, skinProtection: 0)
            let allowedBoost = (unprotectedGain - 1) * (1 - profile.skinProtection * 0.7)
            #expect(result.vibranceGain - 1 <= allowedBoost + 1e-4)
            #expect(after.chroma / max(before.chroma, 1e-4) - 1 <= allowedBoost + 0.005, "skin chroma drift in \(mode)")
            #expect(abs(after.hueDegrees - before.hueDegrees) < 1.0)
        }
    }

    @Test func vibranceBoostsMutedColorsMoreThanSaturatedOnes() {
        let muted = PerceptualMath.vibranceGain(chroma: 0.04, vibrance: 0.2, skin: 0, skinProtection: 0.8)
        let saturated = PerceptualMath.vibranceGain(chroma: 0.24, vibrance: 0.2, skin: 0, skinProtection: 0.8)
        #expect(muted > saturated)
        #expect(muted > 1.12)
        #expect(saturated < 1.01)
        let mutedBlue = srgbBytes(110, 125, 150)
        let parameters = GradeParameters(profile: .sports, displayHeadroom: 1)
        let before = lch(ofLinearRec709: mutedBlue)
        let after = OKLab.lch(fromLab: OKLab.fromLinearP3(ReferenceGrader.grade(linearRec709: mutedBlue, parameters: parameters).linearP3))
        #expect(after.chroma > before.chroma * 1.1)
    }

    @Test func turfRolloffKeepsSaturatedGreensBelowTheClipKnee() {
        let neonGrass = srgbBytes(20, 210, 40)
        let withRolloff = ReferenceGrader.grade(linearRec709: neonGrass, parameters: GradeParameters(profile: .sports, displayHeadroom: 1))
        var noRolloff = ModeProfile.sports
        noRolloff.turfRolloff = 0
        let without = ReferenceGrader.grade(linearRec709: neonGrass, parameters: GradeParameters(profile: noRolloff, displayHeadroom: 1))
        let chromaWith = OKLab.lch(fromLab: OKLab.fromLinearP3(withRolloff.linearP3)).chroma
        let chromaWithout = OKLab.lch(fromLab: OKLab.fromLinearP3(without.linearP3)).chroma
        #expect(chromaWith <= chromaWithout + 1e-4)
        #expect(PerceptualMath.isInsideUnitGamut(withRolloff.linearP3))
    }

    @Test func turfRolloffNeverDesaturatesBelowTheSource() {
        for chroma in stride(from: Float(0.02), through: 0.33, by: 0.01) {
            let boosted = chroma * PerceptualMath.vibranceGain(chroma: chroma, vibrance: 0.2, skin: 0, skinProtection: 0.8)
            let rolled = PerceptualMath.turfRolloff(original: chroma, boosted: boosted, weight: 1)
            #expect(rolled >= chroma - 1e-6)
            #expect(rolled <= boosted + 1e-6)
        }
        for green in [srgbBytes(0, 255, 0), srgbBytes(40, 200, 40), srgbBytes(58, 125, 44)] {
            let before = lch(ofLinearRec709: green)
            let after = OKLab.lch(fromLab: OKLab.fromLinearP3(ReferenceGrader.grade(linearRec709: green, parameters: GradeParameters(profile: .sports, displayHeadroom: 1)).linearP3))
            #expect(after.chroma >= before.chroma * 0.97, "green \(green) lost chroma \(before.chroma) -> \(after.chroma)")
        }
    }

    @Test func shadowRecoveryNeverCrushesBlacks() {
        #expect(PerceptualMath.shadowRecovery(lightness: 0, amount: 0.18) == 0)
        var previous: Float = -1
        for step in 0...100 {
            let l = Float(step) / 100
            let mapped = PerceptualMath.shadowRecovery(lightness: l, amount: 0.18)
            #expect(mapped >= l - 1e-6)
            #expect(mapped > previous)
            previous = mapped
        }
        #expect(PerceptualMath.shadowRecovery(lightness: 1, amount: 0.18) == 1)
    }

    @Test(arguments: EnhancementMode.processingModes)
    func inverseToneMappingKeepsDiffuseWhiteAndSkinInSDR(mode: EnhancementMode) {
        let profile = ModeProfile.defaults(for: mode)!
        let curve = InverseToneMapCurve(threshold: profile.edrThreshold, modePeak: profile.edrPeak, displayHeadroom: 16)
        #expect(curve.mapLuminance(InverseToneMapCurve.diffuseWhite) <= 1.0)
        #expect(abs(curve.mapLuminance(1) - profile.edrPeak) < 1e-4)
        #expect(curve.mapLuminance(profile.edrThreshold) == profile.edrThreshold)
        #expect(curve.mapLuminance(0.5) == 0.5)
        var previous: Float = 0
        for step in 1...200 {
            let y = Float(step) / 200
            let mapped = curve.mapLuminance(y)
            #expect(mapped >= previous)
            previous = mapped
        }
        for sample in skinSamples {
            let result = ReferenceGrader.grade(linearRec709: sample * 1.05, parameters: GradeParameters(profile: profile, displayHeadroom: 16))
            #expect(result.linearP3.max() <= 1.0 + 1e-3, "skin pushed into EDR in \(mode)")
        }
        let specular = ReferenceGrader.grade(linearRec709: SIMD3(1, 1, 1), parameters: GradeParameters(profile: profile, displayHeadroom: 16))
        #expect(specular.linearP3.max() > 1.2)
    }

    @Test func inverseToneMappingRespectsLiveHeadroom() {
        let sdrDisplay = InverseToneMapCurve(threshold: 0.78, modePeak: 1.35, displayHeadroom: 1)
        #expect(sdrDisplay.mapLuminance(1) == 1)
        let limited = InverseToneMapCurve(threshold: 0.72, modePeak: 1.75, displayHeadroom: 1.4)
        #expect(abs(limited.mapLuminance(1) - 1.4) < 1e-4)
    }

    @Test func gradedOutputStaysInsideGamutBeforeHighlightExpansion() {
        let parameters = GradeParameters(profile: .sports, displayHeadroom: 1)
        for r in stride(from: Float(0), through: 1, by: 0.125) {
            for g in stride(from: Float(0), through: 1, by: 0.125) {
                for b in stride(from: Float(0), through: 1, by: 0.125) {
                    let graded = ReferenceGrader.grade(linearRec709: SIMD3(r, g, b), parameters: parameters).linearP3
                    #expect(PerceptualMath.isInsideUnitGamut(graded, tolerance: 2e-3), "\(r),\(g),\(b) -> \(graded)")
                }
            }
        }
    }
}
