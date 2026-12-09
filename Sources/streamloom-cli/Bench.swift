import AppKit
import IOKit
import QuartzCore
import AVFoundation
import CoreVideo
import Foundation
import Metal
import StreamLoomCore

struct DecodedFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let time: Double
}

struct TimingSummary: Codable {
    var mean: Double
    var p50: Double
    var p95: Double
    var max: Double

    init(_ values: [Double]) {
        let sorted = values.sorted()
        func percentile(_ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            return sorted[min(Int(Double(sorted.count - 1) * p + 0.5), sorted.count - 1)]
        }
        mean = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
        p50 = percentile(0.5)
        p95 = percentile(0.95)
        max = sorted.last ?? 0
    }
}

struct ModeReport: Codable {
    var mode: String
    var sourceSize: String
    var outputSize: String
    var scaler: String
    var interpolation: String
    var temporalDenoise: Float
    var fallbackReason: String?
    var capturedFrames: Int
    var duplicatesStripped: Int
    var duplicateIndices: [Int]
    var sceneCuts: [Int]
    var uniqueFrames: Int
    var outputFrames: Int
    var interpolatedFrames: Int
    var detectedSourceFPS: Double?
    var outputFPS: Double
    var cadence: String
    var throughputMsPerOutputFrame: Double
    var throughputMsPerSourceFrame: Double
    var throughputMedianMsPerOutputFrame: Double
    var throughputPasses: [Double]
    var budgetMs: Double
    var loadAverage: Double
    var externalGPUUtilizationBeforeRun: Int?
    var perSourceFrameMs: TimingSummary
    var perOutputFrameMs: TimingSummary
    var gpuMsPerSourceFrame: TimingSummary
    var stageMeansMs: [String: Double]
    var displayHeadroom: Float
    var afterHighlights: HighlightStatistics?
    var beforeHighlights: HighlightStatistics?
    var images: [String]
    var checks: [String: Bool]
}

extension PipelineResult {
    var asArray: [PipelineResult] { [self] }
}

enum WipeState {
    case idle
    case armed
    case pending(Int)
    case done
}

struct Bench {
    let options: Options

    static func gpuUtilization() -> Int? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var highest: Int?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let statistics = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
               let utilization = statistics["Device Utilization %"] as? Int {
                highest = max(highest ?? 0, utilization)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return highest
    }

    static func sampleExternalGPUUtilization() async -> Int? {
        var samples: [Int] = []
        for _ in 0..<5 {
            if let value = gpuUtilization() { samples.append(value) }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return samples.isEmpty ? nil : samples.reduce(0, +) / samples.count
    }

    static func loadAverage() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? loads[0] : 0
    }

    func run() async throws {
        guard let input = options.string("input") else { throw StreamLoomError.unsupported("--input is required") }
        let inputURL = URL(fileURLWithPath: input)
        let outDirectory = URL(fileURLWithPath: options.string("out") ?? "bench-output")
        try FileManager.default.createDirectory(at: outDirectory, withIntermediateDirectories: true)
        let modes: [EnhancementMode] = {
            guard let name = options.string("mode"), name != "all" else { return EnhancementMode.processingModes }
            return [EnhancementMode(rawValue: name) ?? .regular]
        }()
        let maxFrames = options.int("frames") ?? 240
        let scale = options.double("scale") ?? 2
        let browserHz = options.double("browser-hz") ?? 0
        let liveHeadroom = await MainActor.run { Double(NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 2) }
        let headroom = Float(options.double("headroom") ?? liveHeadroom)
        let budget = options.double("budget-ms") ?? 8
        let expectedFPS = options.double("expect-fps")

        let decoded = try await decode(inputURL, maxFrames: maxFrames)
        guard let first = decoded.first else { throw StreamLoomError.unsupported("no frames decoded") }
        let captured = browserHz > 0 ? resample(decoded, atHz: browserHz) : decoded
        let width = CVPixelBufferGetWidth(first.buffer)
        let height = CVPixelBufferGetHeight(first.buffer)
        let context = try MetalContext()
        print("StreamLoom bench: \(inputURL.lastPathComponent) \(width)x\(height), \(decoded.count) decoded frames, \(captured.count) captured frames\(browserHz > 0 ? " @\(Int(browserHz))Hz browser cadence" : ""), headroom \(headroom)")
        var reports: [ModeReport] = []
        for mode in modes {
            let report = try await benchmark(mode: mode, frames: captured, context: context, width: width, height: height, scale: scale, headroom: headroom, budget: budget, expectedFPS: expectedFPS, outDirectory: outDirectory, stem: inputURL.deletingPathExtension().lastPathComponent)
            reports.append(report)
            printReport(report)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportURL = outDirectory.appendingPathComponent("\(inputURL.deletingPathExtension().lastPathComponent)-report.json")
        try encoder.encode(reports).write(to: reportURL)
        print("report: \(reportURL.path)")
        let failed = reports.flatMap { report in report.checks.filter { !$0.value }.map { "\(report.mode).\($0.key)" } }
        if failed.isEmpty {
            print("RESULT PASS")
        } else {
            print("RESULT FAIL \(failed.sorted().joined(separator: ", "))")
            exit(1)
        }
    }

    func benchmark(mode: EnhancementMode, frames: [DecodedFrame], context: MetalContext, width: Int, height: Int, scale: Double, headroom: Float, budget: Double, expectedFPS: Double?, outDirectory: URL, stem: String) async throws -> ModeReport {
        let externalGPU = await Bench.sampleExternalGPUUtilization()
        let profile = try ModeProfile.defaults(for: mode)!.applying(overrides: options.string("override") ?? "")
        let configuration = PipelineConfiguration(sourceWidth: width, sourceHeight: height, outputWidth: Int(Double(width) * scale), outputHeight: Int(Double(height) * scale), mode: mode, profile: profile, displayHeadroom: headroom, displayHz: 120, adaptivePerformance: false, interpolationDomain: InterpolationDomainPreference(rawValue: options.string("fi-domain") ?? "automatic") ?? .automatic)
        var pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
        var exporting = false
        var measuring = true
        var perSource: [Double] = []
        var perOutput: [Double] = []
        var gpu: [Double] = []
        var stageTotals: [String: Double] = [:]
        var duplicates = 0
        var duplicateIndices: [Int] = []
        var cuts: [Int] = []
        var unique = 0
        var outputs = 0
        var interpolated = 0
        var lastFPS: Double?
        var lastPlan: InterpolationPlan?
        var images: [String] = []
        var afterStats: HighlightStatistics?
        var beforeStats: HighlightStatistics?
        var cadenceLock = CadenceLock(displayHz: 120)
        var vsyncCounts: [Int] = []
        var exportedInterpolated = false
        let exportIndex = min(max(frames.count / 3, 8), max(frames.count - 1, 0))
        let warmup = 4
        var queuedIndices: [Int] = []
        var wipeState = WipeState.idle
        var measuredOutputs = 0
        var measuredUniques = 0
        var throughputStart: CFTimeInterval?
        var throughputEnd: CFTimeInterval = 0

        func handle(_ result: PipelineResult, index: Int) throws {
            if exporting {
                try export(result, index: index)
                return
            }
            guard result.analysis.isNewContent || measuring else { return }
            if measuring {
                switch result.analysis.kind {
                case .duplicate:
                    duplicates += 1
                    duplicateIndices.append(index)
                    return
                case .sceneCut:
                    cuts.append(index)
                default:
                    break
                }
                outputs += result.frames.count
                interpolated += result.frames.filter(\.isInterpolated).count
                lastFPS = result.analysis.estimatedSourceFPS ?? lastFPS
                lastPlan = result.plan
            }
            unique += 1
            if unique > warmup {
                measuredOutputs += result.frames.count
                measuredUniques += 1
                throughputEnd = CACurrentMediaTime()
                guard measuring else { return }
                perSource.append(result.timings.totalMs)
                perOutput.append(result.timings.totalMs / Double(max(result.frames.count, 1)))
                gpu.append(result.timings.gpuMs)
                for (key, value) in [("latency", result.timings.totalMs), ("sceneCutRedo", result.timings.sceneCutRedoMs), ("gpu", result.timings.gpuMs)] {
                    stageTotals[key, default: 0] += value
                }
                if let fps = result.analysis.estimatedSourceFPS {
                    vsyncCounts.append(cadenceLock.vsyncCount(forSourceFPS: fps))
                }
            } else if unique == warmup {
                throughputStart = CACurrentMediaTime()
            }
        }

        func export(_ result: PipelineResult, index: Int) throws {
            if case .pending(let wipeIndex) = wipeState, index == wipeIndex {
                if let wipeFrame = result.frames.last {
                    let wipeURL = outDirectory.appendingPathComponent("\(stem)-\(mode.rawValue)-wipe.png")
                    try TextureExport.writePNG(try TextureExport.makeDisplayImage(wipeFrame.texture, context: context), to: wipeURL)
                    images.append(wipeURL.path)
                }
                wipeState = .done
            }
            guard result.analysis.isNewContent else { return }
            if !exportedInterpolated, let middle = result.frames.first(where: \.isInterpolated), index >= exportIndex / 2 {
                let url = outDirectory.appendingPathComponent("\(stem)-\(mode.rawValue)-interpolated.png")
                try TextureExport.writePNG(try TextureExport.makeDisplayImage(middle.texture, context: context), to: url)
                images.append(url.path)
                exportedInterpolated = true
            }
            if index >= exportIndex && afterStats == nil, let real = result.frames.last {
                let afterURL = outDirectory.appendingPathComponent("\(stem)-\(mode.rawValue)-after.png")
                try TextureExport.writePNG(try TextureExport.makeDisplayImage(real.texture, context: context), to: afterURL)
                afterStats = try TextureExport.highlightStatistics(real.texture, context: context)
                let reference = try pipeline.renderReference(frames[index].buffer)
                let beforeURL = outDirectory.appendingPathComponent("\(stem)-\(mode.rawValue)-before.png")
                try TextureExport.writePNG(try TextureExport.makeDisplayImage(reference, context: context), to: beforeURL)
                beforeStats = try TextureExport.highlightStatistics(reference, context: context)
                images.append(contentsOf: [beforeURL.path, afterURL.path])
                wipeState = .armed
            }
        }

        let repeats = max(options.int("repeat") ?? 3, 1)
        var passThroughputs: [Double] = []
        var passSourceThroughputs: [Double] = []
        for pass in 0..<repeats {
            if pass > 0 {
                pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
                measuring = false
            }
            unique = 0
            measuredOutputs = 0
            measuredUniques = 0
            throughputStart = nil
            throughputEnd = 0
            queuedIndices.removeAll()
            for (index, frame) in frames.enumerated() {
                queuedIndices.append(index)
                for result in try await pipeline.enqueue(frame.buffer, timestamp: frame.time) {
                    try handle(result, index: queuedIndices.removeFirst())
                }
            }
            for result in try await pipeline.drain() {
                try handle(result, index: queuedIndices.removeFirst())
            }
            let seconds = max(throughputEnd - (throughputStart ?? throughputEnd), 1e-6)
            passThroughputs.append(seconds * 1000 / Double(max(measuredOutputs, 1)))
            passSourceThroughputs.append(seconds * 1000 / Double(max(measuredUniques, 1)))
        }

        exporting = true
        queuedIndices.removeAll()
        pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
        for (index, frame) in frames.enumerated() {
            if case .armed = wipeState {
                _ = pipeline.updateLiveParameters(profile: profile, displayHeadroom: headroom, wipePosition: 0.5)
                wipeState = .pending(index)
            } else if case .pending(let wipeIndex) = wipeState, index > wipeIndex {
                _ = pipeline.updateLiveParameters(profile: profile, displayHeadroom: headroom, wipePosition: nil)
            }
            queuedIndices.append(index)
            for result in try await pipeline.process(frame.buffer, timestamp: frame.time).asArray {
                try handle(result, index: queuedIndices.removeFirst())
            }
            if case .done = wipeState, afterStats != nil, exportedInterpolated || !(profile.motion == .interpolateTo60 || profile.motion == .interpolateTo120) { break }
        }
        let throughputPerOutput = passThroughputs.min() ?? 0
        let throughputPerSource = passSourceThroughputs.min() ?? 0
        let throughputMedian = passThroughputs.sorted()[passThroughputs.count / 2]
        let backend = pipeline.backend
        let measuredCount = Double(max(perSource.count, 1))
        let stageMeans = stageTotals.mapValues { $0 / measuredCount }
        let distinctCadence = Set(vsyncCounts)
        let cadence = distinctCadence.isEmpty ? "n/a" : distinctCadence.sorted().map(String.init).joined(separator: "/") + " vsyncs per source frame"
        let perOutputSummary = TimingSummary(perOutput)
        var checks: [String: Bool] = [
            "processedFrames": unique > warmup,
            "afterImageWritten": afterStats != nil,
            "throughputUnderBudget": throughputPerOutput < budget,
            "noNegativeOutput": (afterStats?.fractionNegative ?? 1) < 0.0005
        ]
        if let expectedFPS {
            checks["detectedSourceFPS"] = lastFPS.map { abs($0 - expectedFPS) / expectedFPS < 0.03 } ?? false
        }
        if mode == .movie {
            let expected = Int((120 / (lastFPS ?? 24)).rounded())
            checks["movieExactCadence"] = distinctCadence == [expected] && interpolated == 0
        }
        if profile.motion == .interpolateTo120 || profile.motion == .interpolateTo60, case .videoToolbox = backend.interpolation {
            checks["interpolationProducedFrames"] = interpolated > 0
        }
        return ModeReport(
            mode: mode.rawValue,
            sourceSize: "\(width)x\(height)",
            outputSize: "\(pipeline.configuration.outputWidth)x\(pipeline.configuration.outputHeight)",
            scaler: backend.scaler.displayName,
            interpolation: backend.interpolation.displayName,
            temporalDenoise: backend.temporalDenoise,
            fallbackReason: backend.fallbackReason,
            capturedFrames: frames.count,
            duplicatesStripped: duplicates,
            duplicateIndices: duplicateIndices,
            sceneCuts: cuts,
            uniqueFrames: unique,
            outputFrames: outputs,
            interpolatedFrames: interpolated,
            detectedSourceFPS: lastFPS,
            outputFPS: lastPlan?.outputFPS ?? 0,
            cadence: cadence,
            throughputMsPerOutputFrame: throughputPerOutput,
            throughputMsPerSourceFrame: throughputPerSource,
            throughputMedianMsPerOutputFrame: throughputMedian,
            throughputPasses: passThroughputs,
            budgetMs: budget,
            loadAverage: Bench.loadAverage(),
            externalGPUUtilizationBeforeRun: externalGPU,
            perSourceFrameMs: TimingSummary(perSource),
            perOutputFrameMs: perOutputSummary,
            gpuMsPerSourceFrame: TimingSummary(gpu),
            stageMeansMs: stageMeans,
            displayHeadroom: headroom,
            afterHighlights: afterStats,
            beforeHighlights: beforeStats,
            images: images,
            checks: checks
        )
    }

    func printReport(_ report: ModeReport) {
        func ms(_ value: Double) -> String { String(format: "%.2f", value) }
        print("""
        [\(report.mode)] \(report.sourceSize) -> \(report.outputSize)
          scaler: \(report.scaler) | interpolation: \(report.interpolation) | temporal denoise: \(report.temporalDenoise)\(report.fallbackReason.map { " | fallback: \($0)" } ?? "")
          frames: captured \(report.capturedFrames), duplicates stripped \(report.duplicatesStripped), unique \(report.uniqueFrames), scene cuts at \(report.sceneCuts), output \(report.outputFrames) (\(report.interpolatedFrames) interpolated)
          cadence: source \(report.detectedSourceFPS.map { String(format: "%.3f", $0) } ?? "?") fps -> output \(String(format: "%.1f", report.outputFPS)) fps, \(report.cadence)
          throughput (best of \(report.throughputPasses.count) passes): \(ms(report.throughputMsPerOutputFrame)) ms/output frame, \(ms(report.throughputMsPerSourceFrame)) ms/source frame; median \(ms(report.throughputMedianMsPerOutputFrame)) ms/output frame (budget \(ms(report.budgetMs)) ms; GPU already \(report.externalGPUUtilizationBeforeRun.map { "\($0)%" } ?? "?") busy from other processes before the run, load avg \(String(format: "%.1f", report.loadAverage)))
          latency per source frame ms: mean \(ms(report.perSourceFrameMs.mean)) p50 \(ms(report.perSourceFrameMs.p50)) p95 \(ms(report.perSourceFrameMs.p95)) | GPU busy ms/source frame: \(ms(report.gpuMsPerSourceFrame.mean))
          stages (mean ms): \(report.stageMeansMs.sorted { $0.key < $1.key }.map { "\($0.key)=\(ms($0.value))" }.joined(separator: " "))
          EDR: headroom \(report.displayHeadroom), after max \(report.afterHighlights.map { String(format: "%.3f", $0.maxComponent) } ?? "?"), above-SDR \(report.afterHighlights.map { String(format: "%.2f%%", $0.fractionAboveSDR * 100) } ?? "?")
          checks: \(report.checks.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value ? "pass" : "FAIL")" }.joined(separator: " "))
        """)
    }

    func resample(_ frames: [DecodedFrame], atHz hz: Double) -> [DecodedFrame] {
        guard let first = frames.first, let last = frames.last else { return frames }
        var result: [DecodedFrame] = []
        var tick = 0
        var cursor = 0
        while true {
            let time = first.time + Double(tick) / hz
            if time > last.time + 1e-6 { break }
            while cursor + 1 < frames.count && frames[cursor + 1].time <= time + 1e-6 { cursor += 1 }
            result.append(DecodedFrame(buffer: frames[cursor].buffer, time: time))
            tick += 1
        }
        return result
    }

    func decode(_ url: URL, maxFrames: Int) async throws -> [DecodedFrame] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StreamLoomError.unsupported("no video track in \(url.path)")
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var frames: [DecodedFrame] = []
        while frames.count < maxFrames, let sample = try await provider.next() {
            let time = sample.presentationTimeStamp.seconds
            let frame: DecodedFrame? = sample.withUnsafeSampleBuffer { sampleBuffer in
                CMSampleBufferGetImageBuffer(sampleBuffer).map { DecodedFrame(buffer: $0, time: time) }
            }
            if let frame { frames.append(frame) }
        }
        reader.cancelReading()
        return frames
    }
}
