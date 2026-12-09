import Foundation
import Testing
@testable import StreamLoomCore

struct SyntheticSequence {
    let geometry = ThumbnailGeometry()
    let sourceFPS: Double
    let captureHz: Double
    let duration: Double
    let cutAtSourceFrame: Int?
    var panSpeed: Double = 1.5
    var timestampJitter: Double = 0

    func sourceFrame(_ index: Int) -> [Float] {
        let afterCut = cutAtSourceFrame.map { index >= $0 } ?? false
        var thumbnail = [Float](repeating: 0, count: geometry.count)
        for y in 0..<geometry.height {
            for x in 0..<geometry.width {
                let value: Double
                if x < 12 && y < 6 {
                    value = 0.85
                } else if afterCut {
                    value = 0.15 + 0.1 * sin(Double(y) * 0.4 + Double(index) * 0.05) + 0.05 * cos(Double(x) * 0.2)
                } else {
                    let phase = Double(x) * 0.35 + Double(index) * panSpeed * 0.35
                    value = 0.55 + 0.3 * sin(phase) * cos(Double(y) * 0.15)
                }
                thumbnail[y * geometry.width + x] = Float(value)
            }
        }
        return thumbnail
    }

    func captured() -> [(thumbnail: [Float], time: Double, sourceIndex: Int)] {
        var frames: [(thumbnail: [Float], time: Double, sourceIndex: Int)] = []
        var generator = SeededGenerator(seed: 7)
        let ticks = Int(duration * captureHz)
        for tick in 0..<ticks {
            let time = Double(tick) / captureHz
            let sourceIndex = Int((time * sourceFPS) + 1e-9)
            let jitter = timestampJitter > 0 ? Double.random(in: -timestampJitter...timestampJitter, using: &generator) : 0
            frames.append((sourceFrame(sourceIndex), time + jitter, sourceIndex))
        }
        return frames
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct CadenceAnalyzerTests {
    struct Scenario: Sendable, CustomStringConvertible {
        let sourceFPS: Double
        let captureHz: Double
        var description: String { "\(sourceFPS)fps@\(captureHz)Hz" }
    }

    static let scenarios = [
        Scenario(sourceFPS: 24, captureHz: 60), Scenario(sourceFPS: 24, captureHz: 120),
        Scenario(sourceFPS: 30, captureHz: 60), Scenario(sourceFPS: 30, captureHz: 120),
        Scenario(sourceFPS: 60, captureHz: 60), Scenario(sourceFPS: 60, captureHz: 120),
        Scenario(sourceFPS: 25, captureHz: 100)
    ]

    @Test(arguments: scenarios)
    func recoversTrueCadenceStripsDuplicatesAndFindsTheCut(scenario: Scenario) {
        let cutFrame = Int(scenario.sourceFPS * 2)
        let sequence = SyntheticSequence(sourceFPS: scenario.sourceFPS, captureHz: scenario.captureHz, duration: 4, cutAtSourceFrame: cutFrame)
        let analyzer = CadenceAnalyzer()
        var duplicates = 0
        var expectedDuplicates = 0
        var cuts: [Int] = []
        var previousSource = -1
        var lastFPS: Double?
        for frame in sequence.captured() {
            let analysis = analyzer.analyze(thumbnail: frame.thumbnail, timestamp: frame.time)
            if frame.sourceIndex == previousSource { expectedDuplicates += 1 }
            previousSource = frame.sourceIndex
            if analysis.kind == .duplicate { duplicates += 1 }
            if analysis.kind == .sceneCut { cuts.append(frame.sourceIndex) }
            lastFPS = analysis.estimatedSourceFPS ?? lastFPS
        }
        #expect(duplicates == expectedDuplicates)
        #expect(cuts == [cutFrame])
        #expect(abs((lastFPS ?? 0) - scenario.sourceFPS) < 0.01, "estimated \(String(describing: lastFPS))")
    }

    @Test func toleratesCaptureTimestampJitter() {
        var sequence = SyntheticSequence(sourceFPS: 30, captureHz: 60, duration: 3, cutAtSourceFrame: nil)
        sequence.timestampJitter = 0.002
        let analyzer = CadenceAnalyzer()
        var fps: Double?
        for frame in sequence.captured() {
            fps = analyzer.analyze(thumbnail: frame.thumbnail, timestamp: frame.time).estimatedSourceFPS ?? fps
        }
        #expect(fps == 30)
    }

    @Test func fastPansAreNotSceneCuts() {
        var sequence = SyntheticSequence(sourceFPS: 60, captureHz: 60, duration: 3, cutAtSourceFrame: nil)
        sequence.panSpeed = 9
        let analyzer = CadenceAnalyzer()
        let cuts = sequence.captured().filter { analyzer.analyze(thumbnail: $0.thumbnail, timestamp: $0.time).kind == .sceneCut }
        #expect(cuts.isEmpty)
    }

    @Test func tinyMotionIsNotMistakenForADuplicate() {
        let analyzer = CadenceAnalyzer()
        let geometry = ThumbnailGeometry()
        var base = [Float](repeating: 0.4, count: geometry.count)
        _ = analyzer.analyze(thumbnail: base, timestamp: 0)
        base[geometry.width * 10 + 20] += 0.02
        #expect(analyzer.analyze(thumbnail: base, timestamp: 1.0 / 30).kind == .unique)
        #expect(analyzer.analyze(thumbnail: base, timestamp: 2.0 / 30).kind == .duplicate)
    }

    @Test func staticHudRegionIsProtectedWhileMotionIsNot() {
        let sequence = SyntheticSequence(sourceFPS: 30, captureHz: 30, duration: 2, cutAtSourceFrame: nil)
        let analyzer = CadenceAnalyzer()
        var mask: [Float] = []
        for frame in sequence.captured() {
            mask = analyzer.analyze(thumbnail: frame.thumbnail, timestamp: frame.time).staticMask
        }
        let width = analyzer.geometry.width
        let hudCells = (0..<6).flatMap { y in (0..<12).map { x in mask[y * width + x] } }
        let motionCells = (20..<30).flatMap { y in (20..<60).map { x in mask[y * width + x] } }
        #expect(hudCells.min()! > 0.8)
        #expect(motionCells.reduce(0, +) / Float(motionCells.count) < 0.2)
    }

    @Test func staticMaskResetsAfterACut() {
        let sequence = SyntheticSequence(sourceFPS: 30, captureHz: 30, duration: 2, cutAtSourceFrame: 40)
        let analyzer = CadenceAnalyzer()
        for frame in sequence.captured() {
            let analysis = analyzer.analyze(thumbnail: frame.thumbnail, timestamp: frame.time)
            if analysis.kind == .sceneCut {
                #expect(analysis.staticMask.allSatisfy { $0 == 0 })
            }
        }
    }
}

struct SchedulingTests {
    @Test func movieModeLocksTo5to5CadenceWithoutInterpolation() {
        let plan = InterpolationPlanner.plan(profile: .movie, sourceFPS: 24, displayHz: 120, sceneCut: false)
        #expect(plan.phases.isEmpty)
        #expect(plan.outputFPS == 24)
        #expect(plan.vsyncsPerOutputFrame == 5)
        var lock = CadenceLock(displayHz: 120)
        let counts = (0..<240).map { _ in lock.vsyncCount(forSourceFPS: 24) }
        #expect(Set(counts) == [5])
    }

    @Test func ntscFilmCadenceStaysPhaseLocked() {
        var lock = CadenceLock(displayHz: 120)
        let counts = (0..<2400).map { _ in lock.vsyncCount(forSourceFPS: 23.976) }
        #expect(Set(counts).isSubset(of: [5, 6]))
        let expectedLongFrames = Int((2400 * (120 / 23.976 - 5)).rounded())
        #expect(abs(counts.filter { $0 == 6 }.count - expectedLongFrames) <= 1)
        #expect(abs(Double(counts.reduce(0, +)) - 2400 * 120 / 23.976) <= 1)
    }

    @Test func cinemaDeJudderIsSubtle() {
        var profile = ModeProfile.movie
        profile.cinemaDeJudder = true
        let plan = InterpolationPlanner.plan(profile: profile, sourceFPS: 24, displayHz: 120, sceneCut: false)
        #expect(plan.phases.count == 4)
        #expect(plan.phases.max()! <= 0.4 + 1e-6)
    }

    @Test func regularModeInterpolates30To60() {
        let plan = InterpolationPlanner.plan(profile: .regular, sourceFPS: 30, displayHz: 120, sceneCut: false)
        #expect(plan.phases == [0.5])
        #expect(plan.outputFPS == 60)
        var optional120 = ModeProfile.regular
        optional120.allow120InRegular = true
        #expect(InterpolationPlanner.plan(profile: optional120, sourceFPS: 30, displayHz: 120, sceneCut: false).phases == [0.25, 0.5, 0.75])
        #expect(InterpolationPlanner.plan(profile: .regular, sourceFPS: 60, displayHz: 120, sceneCut: false).phases.isEmpty)
    }

    @Test func sportsModeTargets120() {
        #expect(InterpolationPlanner.plan(profile: .sports, sourceFPS: 60, displayHz: 120, sceneCut: false).phases == [0.5])
        #expect(InterpolationPlanner.plan(profile: .sports, sourceFPS: 30, displayHz: 120, sceneCut: false).phases == [0.25, 0.5, 0.75])
        let film = InterpolationPlanner.plan(profile: .sports, sourceFPS: 24, displayHz: 120, sceneCut: false)
        #expect(film.phases.count == 4)
        #expect(film.outputFPS == 120)
    }

    @Test func sceneCutsBypassInterpolation() {
        for profile in [ModeProfile.regular, .sports] {
            #expect(InterpolationPlanner.plan(profile: profile, sourceFPS: 30, displayHz: 120, sceneCut: true).phases.isEmpty)
        }
    }

    @Test func governorStepsDownAndRecovers() {
        var governor = PerformanceGovernor(budgetMilliseconds: 7.5, windowSize: 10, recoveryFrames: 5)
        for _ in 0..<10 { governor.record(frameMilliseconds: 12) }
        #expect(governor.tier == .reducedRate)
        #expect(governor.rateCap == 60)
        for _ in 0..<10 { governor.record(frameMilliseconds: 12) }
        #expect(governor.tier == .sourceRate)
        for _ in 0..<10 { governor.record(frameMilliseconds: 12) }
        #expect(governor.forceSpatialFallback)
        for _ in 0..<30 { governor.record(frameMilliseconds: 2) }
        #expect(governor.tier < .spatialFallback)
        let capped = InterpolationPlanner.plan(profile: .sports, sourceFPS: 30, displayHz: 120, sceneCut: false, rateCap: 60)
        #expect(capped.phases == [0.5])
    }
}
