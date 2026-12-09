import Foundation

public enum FrameKind: String, Codable, Sendable {
    case first
    case unique
    case duplicate
    case sceneCut
}

public struct FrameAnalysis: Sendable {
    public var kind: FrameKind
    public var meanAbsoluteDifference: Float
    public var histogramDistance: Float
    public var changedBlockFraction: Float
    public var estimatedSourceFPS: Double?
    public var staticMask: [Float]
    public var uniqueFrameIndex: Int

    public var isNewContent: Bool { kind != .duplicate }
    public var bypassInterpolation: Bool { kind == .sceneCut || kind == .first }
}

public struct ThumbnailGeometry: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var count: Int { width * height }

    public init(width: Int = 64, height: Int = 36) {
        self.width = width
        self.height = height
    }
}

public struct CadenceAnalyzerTuning: Sendable {
    public var duplicateMAD: Float = 0.0005
    public var duplicateCellDifference: Float = 0.0025
    public var cutHistogramDistance: Float = 0.42
    public var cutMAD: Float = 0.09
    public var cutChangedBlockFraction: Float = 0.7
    public var cutRelativeToMotion: Float = 3.0
    public var blockChangeThreshold: Float = 0.02
    public var staticVarianceLow: Float = 0.004
    public var staticVarianceHigh: Float = 0.02
    public var staticWarmupFrames: Int = 6
    public var varianceDecay: Float = 0.82

    public init() {}
}

public final class CadenceAnalyzer {
    public static let standardRates: [Double] = [24, 25, 30, 48, 50, 60, 90, 100, 120]

    public let geometry: ThumbnailGeometry
    public let tuning: CadenceAnalyzerTuning
    private var previous: [Float]?
    private var uniqueTimestamps: [Double] = []
    private var temporalVariance: [Float]
    private var recentMotion: [Float] = []
    private var uniqueCount = 0
    private var framesSinceCut = 0

    public init(geometry: ThumbnailGeometry = ThumbnailGeometry(), tuning: CadenceAnalyzerTuning = CadenceAnalyzerTuning()) {
        self.geometry = geometry
        self.tuning = tuning
        temporalVariance = Array(repeating: 1, count: geometry.count)
    }

    public func reset() {
        previous = nil
        uniqueTimestamps.removeAll()
        recentMotion.removeAll()
        temporalVariance = Array(repeating: 1, count: geometry.count)
        uniqueCount = 0
        framesSinceCut = 0
    }

    public func analyze(thumbnail: [Float], timestamp: Double) -> FrameAnalysis {
        precondition(thumbnail.count == geometry.count, "thumbnail size mismatch")
        guard let previous else {
            self.previous = thumbnail
            uniqueTimestamps = [timestamp]
            uniqueCount = 1
            return FrameAnalysis(kind: .first, meanAbsoluteDifference: 0, histogramDistance: 0, changedBlockFraction: 0, estimatedSourceFPS: nil, staticMask: staticMask(), uniqueFrameIndex: 0)
        }
        let metrics = CadenceAnalyzer.compare(previous, thumbnail, geometry: geometry, blockThreshold: tuning.blockChangeThreshold)
        if metrics.mad < tuning.duplicateMAD && metrics.maxCellDifference < tuning.duplicateCellDifference {
            return FrameAnalysis(kind: .duplicate, meanAbsoluteDifference: metrics.mad, histogramDistance: metrics.histogramDistance, changedBlockFraction: metrics.changedFraction, estimatedSourceFPS: estimatedFPS(), staticMask: staticMask(), uniqueFrameIndex: uniqueCount - 1)
        }
        let typicalMotion = recentMotion.isEmpty ? 0 : recentMotion.sorted()[recentMotion.count / 2]
        let histogramCut = metrics.histogramDistance > tuning.cutHistogramDistance && metrics.changedFraction > 0.5
        let energyCut = recentMotion.count >= 3
            && metrics.mad > tuning.cutMAD
            && metrics.changedFraction > tuning.cutChangedBlockFraction
            && metrics.mad > typicalMotion * tuning.cutRelativeToMotion
        let isCut = histogramCut || energyCut
        updateVariance(previous: previous, current: thumbnail, isCut: isCut)
        self.previous = thumbnail
        uniqueTimestamps.append(timestamp)
        if uniqueTimestamps.count > 48 { uniqueTimestamps.removeFirst(uniqueTimestamps.count - 48) }
        if !isCut {
            recentMotion.append(metrics.mad)
            if recentMotion.count > 16 { recentMotion.removeFirst() }
        } else {
            recentMotion.removeAll()
        }
        uniqueCount += 1
        return FrameAnalysis(
            kind: isCut ? .sceneCut : .unique,
            meanAbsoluteDifference: metrics.mad,
            histogramDistance: metrics.histogramDistance,
            changedBlockFraction: metrics.changedFraction,
            estimatedSourceFPS: estimatedFPS(),
            staticMask: staticMask(),
            uniqueFrameIndex: uniqueCount - 1
        )
    }

    private func updateVariance(previous: [Float], current: [Float], isCut: Bool) {
        if isCut {
            framesSinceCut = 0
            for i in temporalVariance.indices { temporalVariance[i] = 1 }
            return
        }
        framesSinceCut += 1
        let decay = tuning.varianceDecay
        for i in temporalVariance.indices {
            let delta = current[i] - previous[i]
            let seeded = framesSinceCut == 1 ? delta * delta : temporalVariance[i]
            temporalVariance[i] = decay * seeded + (1 - decay) * delta * delta
        }
    }

    private func staticMask() -> [Float] {
        guard framesSinceCut >= tuning.staticWarmupFrames else {
            return Array(repeating: 0, count: geometry.count)
        }
        return temporalVariance.map { variance in
            let deviation = variance.squareRoot()
            return 1 - PerceptualMath.smoothstep(tuning.staticVarianceLow, tuning.staticVarianceHigh, deviation)
        }
    }

    public func estimatedFPS() -> Double? {
        guard uniqueTimestamps.count >= 4 else { return nil }
        var intervals: [Double] = []
        for i in 1..<uniqueTimestamps.count {
            let interval = uniqueTimestamps[i] - uniqueTimestamps[i - 1]
            if interval > 0.002 && interval < 0.5 { intervals.append(interval) }
        }
        guard intervals.count >= 3 else { return nil }
        let span = uniqueTimestamps.last! - uniqueTimestamps.first!
        let mean = span / Double(uniqueTimestamps.count - 1)
        let sorted = intervals.sorted()
        let median = sorted[sorted.count / 2]
        let robust = abs(mean - median) / median < 0.35 ? mean : median
        return CadenceAnalyzer.snapToStandardRate(1 / robust)
    }

    public static func snapToStandardRate(_ fps: Double) -> Double {
        let best = standardRates.min { abs($0 - fps) < abs($1 - fps) }!
        return abs(best - fps) / best < 0.04 ? best : fps
    }

    struct Metrics {
        var mad: Float
        var maxCellDifference: Float
        var maxBlockMAD: Float
        var changedFraction: Float
        var histogramDistance: Float
    }

    static func compare(_ a: [Float], _ b: [Float], geometry: ThumbnailGeometry, blockThreshold: Float) -> Metrics {
        var total: Float = 0
        var maxCell: Float = 0
        let blockW = 8
        let blockH = 6
        let blocksX = geometry.width / blockW
        let blocksY = geometry.height / blockH
        var blockSums = Array(repeating: Float(0), count: blocksX * blocksY)
        var histA = Array(repeating: Float(0), count: 16)
        var histB = Array(repeating: Float(0), count: 16)
        for y in 0..<geometry.height {
            for x in 0..<geometry.width {
                let index = y * geometry.width + x
                let difference = abs(a[index] - b[index])
                total += difference
                maxCell = max(maxCell, difference)
                let block = min(y / blockH, blocksY - 1) * blocksX + min(x / blockW, blocksX - 1)
                blockSums[block] += difference
                histA[min(max(Int(a[index] * 16), 0), 15)] += 1
                histB[min(max(Int(b[index] * 16), 0), 15)] += 1
            }
        }
        let pixelsPerBlock = Float(blockW * blockH)
        let blockMADs = blockSums.map { $0 / pixelsPerBlock }
        let changed = blockMADs.filter { $0 > blockThreshold }.count
        var histogramDistance: Float = 0
        for i in 0..<16 { histogramDistance += abs(histA[i] - histB[i]) }
        histogramDistance /= Float(2 * geometry.count)
        return Metrics(
            mad: total / Float(geometry.count),
            maxCellDifference: maxCell,
            maxBlockMAD: blockMADs.max() ?? 0,
            changedFraction: Float(changed) / Float(blockMADs.count),
            histogramDistance: histogramDistance
        )
    }
}
