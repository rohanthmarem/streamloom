import Foundation

public enum EnhancementMode: String, CaseIterable, Codable, Sendable {
    case off
    case regular
    case sports
    case movie

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .regular: "Regular"
        case .sports: "Sports"
        case .movie: "Movie"
        }
    }

    public var hotKeyDigit: Int {
        switch self {
        case .off: 0
        case .regular: 1
        case .sports: 2
        case .movie: 3
        }
    }

    public static let processingModes: [EnhancementMode] = [.regular, .sports, .movie]
}

public enum MotionPolicy: String, Codable, Sendable {
    case none
    case interpolateTo60
    case interpolateTo120
    case cinemaCadence
}

public struct ModeProfile: Codable, Equatable, Sendable {
    public var deblockStrength: Float
    public var debandStrength: Float
    public var temporalDenoise: Float
    public var superResolution: Bool
    public var motion: MotionPolicy
    public var allow120InRegular: Bool
    public var cinemaDeJudder: Bool
    public var vibrance: Float
    public var skinProtection: Float
    public var turfRolloff: Float
    public var shadowRecovery: Float
    public var microContrast: Float
    public var edrPeak: Float
    public var edrThreshold: Float
    public var sharpening: Float
    public var grain: Float
    public var hudProtection: Bool
    public var strictSceneCutBypass: Bool

    public init(
        deblockStrength: Float,
        debandStrength: Float,
        temporalDenoise: Float,
        superResolution: Bool,
        motion: MotionPolicy,
        allow120InRegular: Bool = false,
        cinemaDeJudder: Bool = false,
        vibrance: Float,
        skinProtection: Float,
        turfRolloff: Float,
        shadowRecovery: Float,
        microContrast: Float,
        edrPeak: Float,
        edrThreshold: Float,
        sharpening: Float,
        grain: Float,
        hudProtection: Bool,
        strictSceneCutBypass: Bool
    ) {
        self.deblockStrength = deblockStrength
        self.debandStrength = debandStrength
        self.temporalDenoise = temporalDenoise
        self.superResolution = superResolution
        self.motion = motion
        self.allow120InRegular = allow120InRegular
        self.cinemaDeJudder = cinemaDeJudder
        self.vibrance = vibrance
        self.skinProtection = skinProtection
        self.turfRolloff = turfRolloff
        self.shadowRecovery = shadowRecovery
        self.microContrast = microContrast
        self.edrPeak = edrPeak
        self.edrThreshold = edrThreshold
        self.sharpening = sharpening
        self.grain = grain
        self.hudProtection = hudProtection
        self.strictSceneCutBypass = strictSceneCutBypass
    }

    public static let regular = ModeProfile(
        deblockStrength: 0.5,
        debandStrength: 0.5,
        temporalDenoise: 0.10,
        superResolution: true,
        motion: .interpolateTo60,
        vibrance: 0.12,
        skinProtection: 0.85,
        turfRolloff: 0.0,
        shadowRecovery: 0.10,
        microContrast: 0.08,
        edrPeak: 1.35,
        edrThreshold: 0.78,
        sharpening: 0.30,
        grain: 0.04,
        hudProtection: true,
        strictSceneCutBypass: true
    )

    public static let sports = ModeProfile(
        deblockStrength: 0.7,
        debandStrength: 0.35,
        temporalDenoise: 0.0,
        superResolution: true,
        motion: .interpolateTo120,
        vibrance: 0.20,
        skinProtection: 0.80,
        turfRolloff: 1.0,
        shadowRecovery: 0.06,
        microContrast: 0.12,
        edrPeak: 1.75,
        edrThreshold: 0.72,
        sharpening: 0.45,
        grain: 0.02,
        hudProtection: true,
        strictSceneCutBypass: true
    )

    public static let movie = ModeProfile(
        deblockStrength: 0.5,
        debandStrength: 0.9,
        temporalDenoise: 0.22,
        superResolution: true,
        motion: .cinemaCadence,
        vibrance: 0.08,
        skinProtection: 0.95,
        turfRolloff: 0.0,
        shadowRecovery: 0.18,
        microContrast: 0.05,
        edrPeak: 1.85,
        edrThreshold: 0.80,
        sharpening: 0.18,
        grain: 0.11,
        hudProtection: false,
        strictSceneCutBypass: true
    )

    public static func defaults(for mode: EnhancementMode) -> ModeProfile? {
        switch mode {
        case .off: nil
        case .regular: .regular
        case .sports: .sports
        case .movie: .movie
        }
    }

    public func targetOutputFPS(sourceFPS: Double, displayHz: Double) -> Double {
        let capped = min(displayHz, 120)
        switch motion {
        case .none:
            return sourceFPS
        case .interpolateTo60:
            return allow120InRegular ? capped : min(60, capped)
        case .interpolateTo120:
            return capped
        case .cinemaCadence:
            return sourceFPS
        }
    }

    public func applying(overrides: String) throws -> ModeProfile {
        guard !overrides.isEmpty else { return self }
        let encoder = JSONEncoder()
        var object = try JSONSerialization.jsonObject(with: encoder.encode(self)) as? [String: Any] ?? [:]
        for pair in overrides.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let existing = object[parts[0]] else {
                throw ProfileOverrideError.unknownKey(String(pair))
            }
            switch existing {
            case is Bool where parts[1] == "true" || parts[1] == "false":
                object[parts[0]] = parts[1] == "true"
            case is NSNumber:
                guard let number = Double(parts[1]) else { throw ProfileOverrideError.invalidValue(String(pair)) }
                object[parts[0]] = number
            default:
                object[parts[0]] = parts[1]
            }
        }
        return try JSONDecoder().decode(ModeProfile.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

public enum ProfileOverrideError: Error, Equatable {
    case unknownKey(String)
    case invalidValue(String)
}
