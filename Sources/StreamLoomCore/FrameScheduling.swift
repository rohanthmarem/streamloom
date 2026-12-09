import Foundation

public struct InterpolationPlan: Equatable, Sendable {
    public var phases: [Float]
    public var outputFPS: Double
    public var vsyncsPerOutputFrame: Double
    public var reason: String

    public var interpolatedFrameCount: Int { phases.count }
}

public enum InterpolationPlanner {
    public static let cinemaDeJudderStrength: Float = 0.5
    public static let maximumInterpolatedFrames = 4

    public static func processorFrameCount(for profile: ModeProfile) -> Int {
        profile.motion == .interpolateTo60 && !profile.allow120InRegular && !profile.cinemaDeJudder ? 1 : 3
    }

    public static func plan(profile: ModeProfile, sourceFPS: Double, displayHz: Double, sceneCut: Bool, rateCap: Double? = nil) -> InterpolationPlan {
        let hz = min(displayHz, 120)
        let vsyncsPerSource = hz / max(sourceFPS, 1)
        if profile.motion == .cinemaCadence {
            if profile.cinemaDeJudder && !sceneCut {
                let slots = max(Int(vsyncsPerSource.rounded()), 1)
                let phases = (1..<slots).map { Float($0) / Float(slots) * cinemaDeJudderStrength }
                return InterpolationPlan(phases: phases, outputFPS: sourceFPS * Double(slots), vsyncsPerOutputFrame: vsyncsPerSource / Double(slots), reason: "cinema de-judder")
            }
            return InterpolationPlan(phases: [], outputFPS: sourceFPS, vsyncsPerOutputFrame: vsyncsPerSource, reason: "cinema cadence \(Int(vsyncsPerSource.rounded())):\(Int(vsyncsPerSource.rounded()))")
        }
        var target = profile.targetOutputFPS(sourceFPS: sourceFPS, displayHz: hz)
        if let rateCap { target = min(target, max(rateCap, sourceFPS)) }
        let multiplier = Int((target / max(sourceFPS, 1)).rounded(.down))
        guard multiplier >= 2 else {
            return InterpolationPlan(phases: [], outputFPS: sourceFPS, vsyncsPerOutputFrame: vsyncsPerSource, reason: "source already at target")
        }
        let interpolated = min(multiplier - 1, maximumInterpolatedFrames)
        if sceneCut && profile.strictSceneCutBypass {
            return InterpolationPlan(phases: [], outputFPS: sourceFPS, vsyncsPerOutputFrame: vsyncsPerSource, reason: "scene cut bypass")
        }
        let phases = (1...interpolated).map { Float($0) / Float(interpolated + 1) }
        let outputFPS = sourceFPS * Double(interpolated + 1)
        return InterpolationPlan(phases: phases, outputFPS: outputFPS, vsyncsPerOutputFrame: hz / outputFPS, reason: "interpolate x\(interpolated + 1)")
    }
}

public struct CadenceLock: Sendable {
    public let displayHz: Double
    private var accumulator: Double = 0
    private var emitted: Int = 0

    public init(displayHz: Double) {
        self.displayHz = displayHz
    }

    public mutating func reset() {
        accumulator = 0
        emitted = 0
    }

    public mutating func vsyncCount(forSourceFPS fps: Double) -> Int {
        accumulator += displayHz / fps
        let target = Int((accumulator + 1e-9).rounded())
        let count = max(target - emitted, 1)
        emitted += count
        return count
    }
}

public struct PerformanceGovernor: Sendable {
    public enum Tier: Int, Comparable, Sendable, CaseIterable {
        case native
        case reducedRate
        case sourceRate
        case spatialFallback

        public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public let budgetMilliseconds: Double
    public private(set) var tier: Tier = .native
    private var window: [Double] = []
    private var calmFrames = 0
    private let windowSize: Int
    private let recoveryFrames: Int

    public init(budgetMilliseconds: Double = 7.5, windowSize: Int = 30, recoveryFrames: Int = 240) {
        self.budgetMilliseconds = budgetMilliseconds
        self.windowSize = windowSize
        self.recoveryFrames = recoveryFrames
    }

    public var rateCap: Double? {
        switch tier {
        case .native: nil
        case .reducedRate: 60
        case .sourceRate, .spatialFallback: 0
        }
    }

    public var forceSpatialFallback: Bool { tier == .spatialFallback }

    @discardableResult
    public mutating func record(frameMilliseconds: Double) -> Tier {
        window.append(frameMilliseconds)
        if window.count > windowSize { window.removeFirst() }
        guard window.count == windowSize else { return tier }
        let average = window.reduce(0, +) / Double(window.count)
        if average > budgetMilliseconds, let next = Tier(rawValue: tier.rawValue + 1) {
            tier = next
            window.removeAll()
            calmFrames = 0
        } else if average < budgetMilliseconds * 0.6 {
            calmFrames += 1
            if calmFrames >= recoveryFrames, let previous = Tier(rawValue: tier.rawValue - 1) {
                tier = previous
                calmFrames = 0
                window.removeAll()
            }
        } else {
            calmFrames = 0
        }
        return tier
    }
}
