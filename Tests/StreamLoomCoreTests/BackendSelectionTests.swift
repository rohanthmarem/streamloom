import Foundation
import Testing
import VideoToolbox
@testable import StreamLoomCore

func mockCapabilities(superResolution: Bool = true, interpolation: Bool = true, metalFX: Bool = true) -> ScalerCapabilities {
    ScalerCapabilities(
        superResolutionSupported: superResolution,
        superResolutionMinimumDimension: 96,
        superResolutionMaximumDimension: 1280,
        superResolutionFactors: { width, height in
            let longest = max(width, height)
            if longest <= 960 { return [1.5, 2] }
            if longest <= 1280 { return [1.5] }
            return []
        },
        superResolutionMaximumPixels: { factor in factor >= 2 ? 921_600 : 1_638_400 },
        interpolationSupported: interpolation,
        interpolationMaximumDimension: 1920,
        interpolationMaximumPixels: 2_073_600,
        temporalNoiseSupported: true,
        metalFXSpatialSupported: metalFX
    )
}

struct BackendSelectionTests {
    @Test func liveCapabilitiesReportVideoToolboxLimits() {
        let caps = ScalerCapabilities.live()
        #expect(caps.superResolutionSupported == VTLowLatencySuperResolutionScalerConfiguration.isSupported)
        #expect(caps.superResolutionSupported)
        #expect(caps.superResolutionFactors(960, 540).contains(2))
        #expect(caps.superResolutionFactors(1920, 1080).isEmpty)
        #expect((caps.superResolutionMaximumPixels(2) ?? 0) >= 960 * 540)
        #expect(caps.interpolationSupported)
        #expect(caps.interpolationFits(width: 1920, height: 1080))
        #expect(!caps.interpolationFits(width: 3840, height: 2160))
        #expect(caps.metalFXSpatialSupported)
    }

    @Test func picksSmallestSufficientVideoToolboxFactor() {
        let plan = BackendSelector.select(sourceWidth: 960, sourceHeight: 540, targetWidth: 1440, targetHeight: 810, profile: .regular, capabilities: mockCapabilities())
        #expect(plan.scaler == .videoToolboxSuperResolution(scale: 1.5))
        #expect(plan.scaledWidth == 1440)
        let twice = BackendSelector.select(sourceWidth: 960, sourceHeight: 540, targetWidth: 2880, targetHeight: 1620, profile: .regular, capabilities: mockCapabilities())
        #expect(twice.scaler == .videoToolboxSuperResolution(scale: 2))
    }

    @Test func fallsBackToMetalFXWhenSourceExceedsVideoToolbox() {
        let plan = BackendSelector.select(sourceWidth: 1920, sourceHeight: 1080, targetWidth: 3840, targetHeight: 2160, profile: .sports, capabilities: mockCapabilities())
        #expect(plan.scaler == .metalFXSpatial)
        #expect(plan.fallbackReason?.contains("outside VT super-resolution range") == true)
        #expect(plan.interpolation == .videoToolbox(domain: .source))
    }

    @Test func fallsBackToMetalFXWhenVideoToolboxIsUnsupported() {
        let plan = BackendSelector.select(sourceWidth: 640, sourceHeight: 360, targetWidth: 1280, targetHeight: 720, profile: .movie, capabilities: mockCapabilities(superResolution: false))
        #expect(plan.scaler == .metalFXSpatial)
        #expect(plan.fallbackReason?.contains("unsupported") == true)
    }

    @Test func governorCanForceSpatialFallback() {
        let plan = BackendSelector.select(sourceWidth: 640, sourceHeight: 360, targetWidth: 1280, targetHeight: 720, profile: .regular, capabilities: mockCapabilities(), forceSpatialFallback: true)
        #expect(plan.scaler == .metalFXSpatial)
    }

    @Test func degradesToBilinearWithoutAnyScaler() {
        let plan = BackendSelector.select(sourceWidth: 1920, sourceHeight: 1080, targetWidth: 3840, targetHeight: 2160, profile: .regular, capabilities: mockCapabilities(metalFX: false))
        #expect(plan.scaler == .bilinear)
    }

    @Test func interpolationDomainFollowsPreferenceAndLimits() {
        let small = BackendSelector.select(sourceWidth: 640, sourceHeight: 360, targetWidth: 1280, targetHeight: 720, profile: .sports, capabilities: mockCapabilities())
        #expect(small.interpolation == .videoToolbox(domain: .upscaled))
        let large = BackendSelector.select(sourceWidth: 960, sourceHeight: 540, targetWidth: 1920, targetHeight: 1080, profile: .sports, capabilities: mockCapabilities())
        #expect(large.interpolation == .videoToolbox(domain: .source))
        let forced = BackendSelector.select(sourceWidth: 960, sourceHeight: 540, targetWidth: 1920, targetHeight: 1080, profile: .sports, capabilities: mockCapabilities(), domainPreference: .upscaled)
        #expect(forced.interpolation == .videoToolbox(domain: .upscaled))
        let unsupported = BackendSelector.select(sourceWidth: 960, sourceHeight: 540, targetWidth: 1920, targetHeight: 1080, profile: .sports, capabilities: mockCapabilities(interpolation: false))
        #expect(unsupported.interpolation == .unavailable("VT frame interpolation unsupported"))
        let movie = BackendSelector.select(sourceWidth: 960, sourceHeight: 540, targetWidth: 1920, targetHeight: 1080, profile: .movie, capabilities: mockCapabilities())
        #expect(movie.interpolation == .unavailable("mode keeps native cadence"))
    }

    @Test func liveVideoToolboxSessionsStart() async throws {
        let sr = try await SuperResolutionEngine(width: 960, height: 540, scale: 2)
        #expect(sr.destinationWidth == 1920)
        #expect(sr.destinationHeight == 1080)
        let fi = try await FrameInterpolationEngine(width: 960, height: 540, processorFrameCount: 3)
        #expect(fi.processorFrameCount == 3)
        _ = try await TemporalDenoiseEngine(width: 960, height: 540)
    }

    @Test func profileOverridesApplyAndRejectUnknownKeys() throws {
        let tuned = try ModeProfile.regular.applying(overrides: "vibrance=0.3,superResolution=false")
        #expect(tuned.vibrance == 0.3)
        #expect(tuned.superResolution == false)
        #expect(throws: ProfileOverrideError.self) { try ModeProfile.regular.applying(overrides: "nonsense=1") }
    }

    @Test func modeDefaultsMatchSpecification() {
        #expect(ModeProfile.regular.temporalDenoise == 0.10)
        #expect(ModeProfile.regular.vibrance == 0.12 && ModeProfile.regular.skinProtection == 0.85)
        #expect(ModeProfile.regular.edrPeak == 1.35 && ModeProfile.regular.sharpening == 0.30 && ModeProfile.regular.grain == 0.04)
        #expect(ModeProfile.sports.temporalDenoise == 0 && ModeProfile.sports.motion == .interpolateTo120)
        #expect(ModeProfile.sports.vibrance == 0.20 && ModeProfile.sports.skinProtection == 0.80)
        #expect(ModeProfile.sports.edrPeak == 1.75 && ModeProfile.sports.sharpening == 0.45 && ModeProfile.sports.grain == 0.02)
        #expect((0.18...0.25).contains(ModeProfile.movie.temporalDenoise) && ModeProfile.movie.motion == .cinemaCadence)
        #expect(ModeProfile.movie.vibrance == 0.08 && ModeProfile.movie.skinProtection == 0.95)
        #expect(ModeProfile.movie.edrPeak == 1.85 && ModeProfile.movie.sharpening == 0.18 && ModeProfile.movie.grain == 0.11)
        #expect(ModeProfile.movie.cinemaDeJudder == false)
        #expect(ModeProfile.defaults(for: .off) == nil)
    }
}
