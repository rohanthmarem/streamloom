import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import StreamLoomCore

struct CapturedFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let timestamp: Double
}

struct CaptureRequest: Equatable, @unchecked Sendable {
    let filter: SCContentFilter
    let filterKey: String
    let sourceRect: CGRect
    let width: Int
    let height: Int

    static func == (lhs: CaptureRequest, rhs: CaptureRequest) -> Bool {
        lhs.filterKey == rhs.filterKey && lhs.sourceRect == rhs.sourceRect && lhs.width == rhs.width && lhs.height == rhs.height
    }
}

final class CaptureController: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "StreamLoom.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var active: CaptureRequest?
    private let onFrame: @Sendable (CapturedFrame) -> Void
    private let onStop: @Sendable (String) -> Void

    init(onFrame: @escaping @Sendable (CapturedFrame) -> Void, onStop: @escaping @Sendable (String) -> Void) {
        self.onFrame = onFrame
        self.onStop = onStop
    }

    static func configuration(for request: CaptureRequest) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = request.width
        configuration.height = request.height
        configuration.sourceRect = request.sourceRect
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        configuration.queueDepth = 6
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.scalesToFit = false
        configuration.capturesAudio = false
        return configuration
    }

    func apply(_ request: CaptureRequest) async throws {
        if let stream, let active, active.filterKey == request.filterKey {
            guard active != request else { return }
            try await stream.updateConfiguration(CaptureController.configuration(for: request))
            self.active = request
            return
        }
        await stop()
        let stream = SCStream(filter: request.filter, configuration: CaptureController.configuration(for: request), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        self.stream = stream
        active = request
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        active = nil
        try? await stream.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusValue = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusValue) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame(CapturedFrame(buffer: buffer, timestamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        active = nil
        onStop(String(describing: error))
    }
}

final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CapturedFrame?
    private var waiter: CheckedContinuation<CapturedFrame?, Never>?
    private var waiterToken = 0
    private(set) var dropped = 0

    func post(_ frame: CapturedFrame) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: frame)
            return
        }
        if latest != nil { dropped += 1 }
        latest = frame
        lock.unlock()
    }

    func next(timeout: Double?) async -> CapturedFrame? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let latest {
                self.latest = nil
                lock.unlock()
                continuation.resume(returning: latest)
                return
            }
            waiterToken += 1
            let token = waiterToken
            waiter = continuation
            lock.unlock()
            if let timeout {
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.expire(token)
                }
            }
        }
    }

    private func expire(_ token: Int) {
        lock.lock()
        guard token == waiterToken, let waiter else {
            lock.unlock()
            return
        }
        self.waiter = nil
        lock.unlock()
        waiter.resume(returning: nil)
    }
}

struct EngineSettings: Equatable, Sendable {
    var mode: EnhancementMode
    var profile: ModeProfile
    var sourceWidth: Int
    var sourceHeight: Int
    var outputWidth: Int
    var outputHeight: Int
    var headroom: Float
    var displayHz: Double
    var wipe: Float?
}

struct EngineReport: Sendable {
    var result: PipelineResultSummary
    var droppedFrames: Int
}

struct PipelineResultSummary: Sendable {
    var sourceFPS: Double
    var outputFPS: Double
    var gpuMs: Double
    var latencyMs: Double
    var scaler: String
    var interpolation: String
    var fallback: String?
    var sourceSize: String
    var outputSize: String
    var duplicate: Bool
}

final class EngineCoordinator: @unchecked Sendable {
    let context: MetalContext
    let mailbox = FrameMailbox()
    private let presenter: FramePresenter
    private let lock = NSLock()
    private var desired: EngineSettings?
    private var loop: Task<Void, Never>?
    private let onReport: @Sendable (EngineReport) -> Void
    private let onError: @Sendable (String) -> Void

    init(context: MetalContext, presenter: FramePresenter, onReport: @escaping @Sendable (EngineReport) -> Void, onError: @escaping @Sendable (String) -> Void) {
        self.context = context
        self.presenter = presenter
        self.onReport = onReport
        self.onError = onError
    }

    func configure(_ settings: EngineSettings?) {
        lock.withLock { desired = settings }
        if settings != nil && loop == nil {
            loop = Task.detached(priority: .userInitiated) { [weak self] in await self?.run() }
        }
    }

    private func currentSettings() -> EngineSettings? {
        lock.withLock { desired }
    }

    private func run() async {
        var pipeline: EnhancementPipeline?
        var built: EngineSettings?
        while !Task.isCancelled {
            let waiting = (pipeline?.inFlightCount ?? 0) > 0
            let frame = await mailbox.next(timeout: waiting ? 0.010 : 0.25)
            guard let settings = currentSettings(), settings.mode != .off else {
                if let pipeline { _ = try? await pipeline.drain() }
                pipeline = nil
                built = nil
                continue
            }
            do {
                if pipeline == nil || built.map({ needsRebuild($0, settings) }) ?? true {
                    if let pipeline { _ = try await pipeline.drain() }
                    presenter.reset()
                    let configuration = PipelineConfiguration(sourceWidth: settings.sourceWidth, sourceHeight: settings.sourceHeight, outputWidth: settings.outputWidth, outputHeight: settings.outputHeight, mode: settings.mode, profile: settings.profile, displayHeadroom: settings.headroom, displayHz: settings.displayHz, wipePosition: settings.wipe)
                    pipeline = try await EnhancementPipeline.make(context: context, configuration: configuration)
                    built = settings
                } else if built != settings, let active = pipeline {
                    _ = active.updateLiveParameters(profile: settings.profile, displayHeadroom: settings.headroom, wipePosition: settings.wipe)
                    built = settings
                }
                guard let active = pipeline else { continue }
                let results: [PipelineResult]
                if let frame {
                    guard CVPixelBufferGetWidth(frame.buffer) == settings.sourceWidth, CVPixelBufferGetHeight(frame.buffer) == settings.sourceHeight else { continue }
                    results = try await active.enqueue(frame.buffer, timestamp: frame.timestamp)
                } else {
                    results = try await active.drain()
                }
                for result in results { deliver(result, settings: settings) }
            } catch {
                onError(String(describing: error))
                pipeline = nil
                built = nil
            }
        }
    }

    private func needsRebuild(_ old: EngineSettings, _ new: EngineSettings) -> Bool {
        old.mode != new.mode || old.sourceWidth != new.sourceWidth || old.sourceHeight != new.sourceHeight
            || old.outputWidth != new.outputWidth || old.outputHeight != new.outputHeight || old.displayHz != new.displayHz
            || old.profile.superResolution != new.profile.superResolution || old.profile.motion != new.profile.motion
            || old.profile.cinemaDeJudder != new.profile.cinemaDeJudder || old.profile.allow120InRegular != new.profile.allow120InRegular
            || (old.profile.temporalDenoise > 0) != (new.profile.temporalDenoise > 0)
    }

    private func deliver(_ result: PipelineResult, settings: EngineSettings) {
        if !result.frames.isEmpty {
            presenter.enqueue(result.frames.map(\.texture), outputFPS: result.plan.outputFPS, displayHz: settings.displayHz)
        }
        onReport(EngineReport(result: PipelineResultSummary(
            sourceFPS: result.sourceFPS,
            outputFPS: result.plan.outputFPS,
            gpuMs: result.timings.gpuMs / Double(max(result.frames.count, 1)),
            latencyMs: result.timings.totalMs,
            scaler: result.backend.scaler.displayName,
            interpolation: result.backend.interpolation.displayName,
            fallback: result.backend.fallbackReason,
            sourceSize: "\(settings.sourceWidth)×\(settings.sourceHeight)",
            outputSize: "\(settings.outputWidth)×\(settings.outputHeight)",
            duplicate: result.analysis.kind == .duplicate
        ), droppedFrames: mailbox.dropped))
    }
}

enum WindowCatalog {
    static let browserBundles: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta", "org.chromium.Chromium",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.apple.Safari", "org.mozilla.firefox"
    ]

    static func shareableWindows() async throws -> [SCWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let ownBundle = Bundle.main.bundleIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter { window in
            window.frame.width >= 160 && window.frame.height >= 90 && window.windowLayer == 0
                && window.owningApplication?.processID != ownPID
                && (ownBundle == nil || window.owningApplication?.bundleIdentifier != ownBundle)
        }
    }

    static func display(containing rect: CGRect) async throws -> SCDisplay? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.displays.max { lhs, rhs in
            lhs.frame.intersection(rect).width * lhs.frame.intersection(rect).height < rhs.frame.intersection(rect).width * rhs.frame.intersection(rect).height
        }
    }

    static func bestBrowserWindow(for message: VideoTrackMessage, in windows: [SCWindow]) -> SCWindow? {
        let estimate = CGRect(x: message.viewport.screenX, y: message.viewport.screenY, width: message.viewport.outerWidth, height: message.viewport.outerHeight)
        let title = (message.title ?? "").trimmingCharacters(in: .whitespaces)
        let scored = windows.compactMap { window -> (SCWindow, Double)? in
            let isBrowser = window.owningApplication.map { browserBundles.contains($0.bundleIdentifier) } ?? false
            let distance = abs(window.frame.minX - estimate.minX) + abs(window.frame.minY - estimate.minY)
                + abs(window.frame.width - estimate.width) + abs(window.frame.height - estimate.height)
            var score = distance
            if !isBrowser { score += 400 }
            if !title.isEmpty, let windowTitle = window.title, windowTitle.contains(title.prefix(40)) { score -= 300 }
            return score < 600 ? (window, score) : nil
        }
        return scored.min { $0.1 < $1.1 }?.0
    }

    static func backingScale(forTopLeftRect rect: CGRect) -> Double {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? rect.maxY
        let cocoa = BridgeGeometry.cocoaFrame(fromTopLeftRect: rect, primaryScreenHeight: primaryHeight)
        let screen = NSScreen.screens.max { lhs, rhs in
            lhs.frame.intersection(cocoa).width * lhs.frame.intersection(cocoa).height < rhs.frame.intersection(cocoa).width * rhs.frame.intersection(cocoa).height
        }
        return Double(screen?.backingScaleFactor ?? 2)
    }

    static func screen(forTopLeftRect rect: CGRect) -> NSScreen? {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? rect.maxY
        let cocoa = BridgeGeometry.cocoaFrame(fromTopLeftRect: rect, primaryScreenHeight: primaryHeight)
        return NSScreen.screens.first { $0.frame.intersects(cocoa) } ?? NSScreen.main
    }
}
