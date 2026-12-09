import AppKit
import ScreenCaptureKit
import StreamLoomCore
import SwiftUI

final class ModeSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var value: EnhancementMode = .off
    var mode: EnhancementMode {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private let presenter = FramePresenter()
    private let modeSnapshot = ModeSnapshot()
    private let regionPicker = RegionPicker()
    private let smokeTestSeconds: Double?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var hudPanel: NSPanel?
    private var metal: MetalContext?
    private var overlay: OverlayWindowController?
    private var capture: CaptureController?
    private var engine: EngineCoordinator?
    private var bridge: BridgeServer?
    private var hotKeys: HotKeyCenter?
    private var hotKeysRegistered = false
    private var bridgePort: UInt16?
    private var lastVideo: VideoTrackMessage?
    private var lastVideoAt = Date.distantPast
    private var cachedWindow: SCWindow?
    private var reconciling = false
    private var reconcileAgain = false
    private var refreshTimer: Timer?
    private var engineSettings: EngineSettings?
    private var lastTelemetryUpdate = Date.distantPast
    private var reportsSinceUpdate = 0
    private var duplicatesSinceUpdate = 0
    private var latestReport: PipelineResultSummary?
    private var smokeTimer: Timer?
    private var smokeFrameIndex = 0
    private var totalReports = 0

    init(smokeTestSeconds: Double?) {
        self.smokeTestSeconds = smokeTestSeconds
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            let metal = try MetalContext()
            self.metal = metal
            let renderer = try OverlayRenderer(device: metal.device, presenter: presenter)
            overlay = OverlayWindowController(renderer: renderer)
            let engine = EngineCoordinator(context: metal, presenter: presenter, onReport: { [weak self] report in
                Task { @MainActor in self?.handle(report) }
            }, onError: { [weak self] message in
                Task { @MainActor in self?.model.captureStatus = "Pipeline error: \(message)" }
            })
            self.engine = engine
            capture = CaptureController(onFrame: { frame in engine.mailbox.post(frame) }, onStop: { [weak self] reason in
                Task { @MainActor in self?.model.captureStatus = "Capture stopped: \(reason)" }
            })
        } catch {
            model.captureStatus = "Metal initialisation failed: \(error)"
        }
        startBridge()
        installStatusItem()
        let hotKeys = HotKeyCenter { [weak self] mode in self?.model.mode = mode }
        hotKeysRegistered = hotKeys.register()
        self.hotKeys = hotKeys
        model.onModeChange = { [weak self] mode in self?.modeChanged(mode) }
        model.onSettingsChange = { [weak self] in self?.settingsChanged() }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        updateHUDPanel()
        if let smokeTestSeconds { runSmokeTest(seconds: smokeTestSeconds) }
    }

    private func startBridge() {
        let snapshot = modeSnapshot
        let server = BridgeServer(port: BridgeProtocol.defaultPort, onMessage: { [weak self] inbound, _ in
            Task { @MainActor in self?.handleBridge(inbound) }
            return BridgeReplies.standardReply(to: inbound, mode: snapshot.mode)
        }, onEvent: { [weak self] event in
            Task { @MainActor in self?.handleBridgeEvent(event) }
        })
        do {
            try server.start()
            bridge = server
        } catch {
            model.bridgeStatus = "Bridge failed: \(error)"
        }
    }

    private func handleBridgeEvent(_ event: BridgeServerEvent) {
        switch event {
        case .listening(let port):
            bridgePort = port
            model.bridgeStatus = "Waiting for extension on 127.0.0.1:\(port)"
        case .failed(let reason):
            model.bridgeStatus = "Bridge failed: \(reason)"
        case .connected:
            model.bridgeClients += 1
        case .disconnected:
            model.bridgeClients = max(model.bridgeClients - 1, 0)
        }
    }

    private func handleBridge(_ inbound: BridgeInbound) {
        switch inbound {
        case .video(let message):
            let previous = lastVideo
            lastVideo = message
            lastVideoAt = Date()
            model.lastVideoDescription = "\(message.videoWidth)×\(message.videoHeight) \(message.playing ? "playing" : "paused")\(message.fullscreen ? " fullscreen" : "") · \(message.pageUrl.flatMap { URL(string: $0)?.host } ?? "page")"
            let moved = previous.map { $0.viewport != message.viewport || $0.fullscreen != message.fullscreen } ?? true
            if moved { cachedWindow = nil }
            if model.target == .automatic && model.mode != .off { reconcile() }
        case .videoLost:
            lastVideo = nil
            model.lastVideoDescription = "Video left the page or tab"
            if model.target == .automatic { suspendOutput(status: "Waiting for a playing video") }
        default:
            break
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "sparkles.tv", accessibilityDescription: "StreamLoom") ?? NSImage(systemSymbolName: "tv", accessibilityDescription: "StreamLoom")
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        statusItem = item
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ControlPanelView(
            model: model,
            windowChoices: { await AppController.windowChoices() },
            onPickWindow: { [weak self] choice in self?.selectTarget(.window(windowID: choice.id, title: choice.title)) },
            onPickRegion: { [weak self] in self?.pickRegion() },
            onAutomatic: { [weak self] in self?.selectTarget(.automatic) },
            onRequestPermission: { [weak self] in
                _ = CGRequestScreenCaptureAccess()
                self?.model.screenRecordingGranted = CGPreflightScreenCaptureAccess()
            }
        ))
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    static func windowChoices() async -> [WindowChoice] {
        guard let windows = try? await WindowCatalog.shareableWindows() else { return [] }
        return windows.map { window in
            let app = window.owningApplication?.applicationName ?? "App"
            let title = window.title.map { $0.isEmpty ? app : "\(app) — \($0)" } ?? app
            return WindowChoice(id: window.windowID, title: String(title.prefix(60)))
        }
    }

    private func selectTarget(_ target: CaptureTarget) {
        model.target = target
        cachedWindow = nil
        popover.performClose(nil)
        if model.mode == .off { model.mode = .regular } else { reconcile() }
    }

    private func pickRegion() {
        popover.performClose(nil)
        regionPicker.pick { [weak self] rect in
            guard let self, let rect else { return }
            self.selectTarget(.region(rect))
        }
    }

    private func modeChanged(_ mode: EnhancementMode) {
        modeSnapshot.mode = mode
        bridge?.broadcast(BridgeOutbound(type: "mode", mode: mode.rawValue))
        if mode == .off {
            suspendOutput(status: "Bypass (Off)")
        } else {
            reconcile()
        }
        updateHUDPanel()
    }

    private func settingsChanged() {
        updateHUDPanel()
        guard var settings = engineSettings, let profile = model.activeProfile else { return }
        settings.profile = profile
        settings.wipe = model.wipeEnabled ? Float(model.wipePosition) : nil
        engineSettings = settings
        engine?.configure(settings)
    }

    private func suspendOutput(status: String) {
        engine?.configure(nil)
        engineSettings = nil
        overlay?.hide()
        model.captureStatus = status
        let capture = capture
        Task { await capture?.stop() }
    }

    private func tick() {
        model.screenRecordingGranted = CGPreflightScreenCaptureAccess()
        if var settings = engineSettings {
            let headroom = currentHeadroom()
            if abs(settings.headroom - headroom) > 0.01 {
                settings.headroom = headroom
                engineSettings = settings
                engine?.configure(settings)
            }
        }
        if model.target == .automatic, lastVideo != nil, Date().timeIntervalSince(lastVideoAt) > 4 {
            lastVideo = nil
            suspendOutput(status: "Extension stopped reporting; paused")
        }
        if model.mode != .off, case .window = model.target { reconcile() }
    }

    private func currentHeadroom() -> Float {
        let screen = overlay.map { $0.panel.screen } ?? NSScreen.main
        return Float((screen ?? NSScreen.main)?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
    }

    private func reconcile() {
        guard !reconciling else {
            reconcileAgain = true
            return
        }
        reconciling = true
        Task { @MainActor in
            await performReconcile()
            reconciling = false
            if reconcileAgain {
                reconcileAgain = false
                reconcile()
            }
        }
    }

    private func performReconcile() async {
        guard model.mode != .off, let profile = model.activeProfile, let capture, let overlay, let engine else { return }
        guard CGPreflightScreenCaptureAccess() else {
            model.captureStatus = "Screen Recording permission required (System Settings › Privacy & Security)"
            return
        }
        do {
            guard let plan = try await capturePlan() else { return }
            let output = overlay.show(onScreenRect: plan.screenRect)
            let screen = WindowCatalog.screen(forTopLeftRect: plan.screenRect)
            let settings = EngineSettings(
                mode: model.mode,
                profile: profile,
                sourceWidth: plan.request.width,
                sourceHeight: plan.request.height,
                outputWidth: output.width,
                outputHeight: output.height,
                headroom: Float(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1),
                displayHz: Double(min(screen?.maximumFramesPerSecond ?? 60, 120)),
                wipe: model.wipeEnabled ? Float(model.wipePosition) : nil
            )
            if settings != engineSettings {
                engineSettings = settings
                engine.configure(settings)
            }
            try await capture.apply(plan.request)
            model.captureStatus = "Capturing \(plan.request.width)×\(plan.request.height) → \(output.width)×\(output.height)"
        } catch {
            model.captureStatus = "Capture failed: \(error.localizedDescription)"
        }
    }

    private struct CapturePlan {
        let request: CaptureRequest
        let screenRect: CGRect
    }

    private func capturePlan() async throws -> CapturePlan? {
        switch model.target {
        case .automatic:
            guard let message = lastVideo else {
                model.captureStatus = "Waiting for the extension to report a playing video (or pick a window/region)"
                return nil
            }
            let window: SCWindow
            if let cachedWindow {
                window = cachedWindow
            } else {
                guard let found = WindowCatalog.bestBrowserWindow(for: message, in: try await WindowCatalog.shareableWindows()) else {
                    model.captureStatus = "Could not match the browser window; try Window picker"
                    return nil
                }
                window = found
                cachedWindow = found
            }
            let scale = WindowCatalog.backingScale(forTopLeftRect: window.frame)
            let rectInWindow = BridgeGeometry.videoRectInWindow(message, windowFrame: window.frame, backingScale: scale)
            guard rectInWindow.width >= 32, rectInWindow.height >= 18 else { return nil }
            let size = BridgeGeometry.captureSize(for: rectInWindow, backingScale: scale, videoWidth: message.videoWidth, videoHeight: message.videoHeight)
            let request = CaptureRequest(filter: SCContentFilter(desktopIndependentWindow: window), filterKey: "window-\(window.windowID)", sourceRect: rectInWindow, width: size.width, height: size.height)
            return CapturePlan(request: request, screenRect: rectInWindow.offsetBy(dx: window.frame.minX, dy: window.frame.minY))
        case .window(let windowID, _):
            guard let window = try await WindowCatalog.shareableWindows().first(where: { $0.windowID == windowID }) else {
                model.captureStatus = "Selected window is no longer on screen"
                return nil
            }
            let local = CGRect(origin: .zero, size: window.frame.size)
            let size = BridgeGeometry.captureSize(for: local, backingScale: 1, videoWidth: 0, videoHeight: 0)
            let request = CaptureRequest(filter: SCContentFilter(desktopIndependentWindow: window), filterKey: "window-\(window.windowID)", sourceRect: local, width: size.width, height: size.height)
            return CapturePlan(request: request, screenRect: window.frame)
        case .region(let rect):
            guard let display = try await WindowCatalog.display(containing: rect) else { return nil }
            let local = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let size = BridgeGeometry.captureSize(for: local, backingScale: 1, videoWidth: 0, videoHeight: 0)
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let request = CaptureRequest(filter: filter, filterKey: "display-\(display.displayID)", sourceRect: local, width: size.width, height: size.height)
            return CapturePlan(request: request, screenRect: rect)
        }
    }

    private func handle(_ report: EngineReport) {
        latestReport = report.result
        totalReports += 1
        reportsSinceUpdate += 1
        if report.result.duplicate { duplicatesSinceUpdate += 1 }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTelemetryUpdate)
        guard elapsed > 0.25, let summary = latestReport else { return }
        model.telemetry = Telemetry(
            sourceSize: summary.sourceSize,
            outputSize: summary.outputSize,
            sourceFPS: summary.sourceFPS,
            outputFPS: summary.outputFPS,
            gpuMilliseconds: summary.gpuMs,
            latencyMilliseconds: summary.latencyMs,
            scaler: summary.scaler,
            interpolation: summary.interpolation,
            headroom: Double(engineSettings?.headroom ?? currentHeadroom()),
            duplicatesPerSecond: Double(duplicatesSinceUpdate) / elapsed,
            fallback: summary.fallback
        )
        lastTelemetryUpdate = now
        reportsSinceUpdate = 0
        duplicatesSinceUpdate = 0
    }

    private func updateHUDPanel() {
        guard model.compactHUDVisible else {
            hudPanel?.orderOut(nil)
            return
        }
        if hudPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 40, y: 40, width: 320, height: 160), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            panel.level = .floating
            panel.isMovableByWindowBackground = true
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.sharingType = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: CompactHUDView(model: model))
            if let screen = NSScreen.main {
                panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.maxX - 340, y: screen.visibleFrame.maxY - 200))
            }
            hudPanel = panel
        }
        hudPanel?.orderFrontRegardless()
    }

    private func runSmokeTest(seconds: Double) {
        guard let metal, let overlay, let engine else {
            print("SMOKE FAIL metal=\(metal != nil)")
            exit(1)
        }
        model.mode = .sports
        let output = overlay.show(onScreenRect: CGRect(x: 80, y: 120, width: 480, height: 270))
        let settings = EngineSettings(mode: .sports, profile: .sports, sourceWidth: 640, sourceHeight: 360, outputWidth: output.width, outputHeight: output.height, headroom: currentHeadroom(), displayHz: 120, wipe: 0.5)
        engineSettings = settings
        engine.configure(settings)
        let start = Date()
        smokeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Date().timeIntervalSince(start) > seconds {
                    self.smokeTimer?.invalidate()
                    self.finishSmokeTest(metalName: metal.device.name)
                    return
                }
                if let frame = SyntheticFrames.make(index: self.smokeFrameIndex, width: 640, height: 360) {
                    engine.mailbox.post(CapturedFrame(buffer: frame, timestamp: Double(self.smokeFrameIndex) / 30.0))
                }
                self.smokeFrameIndex += 1
            }
        }
    }

    static func sessionLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0
    }

    private func finishSmokeTest(metalName: String) {
        let presented = presenter.presentedFrames
        let telemetry = model.telemetry
        print("SMOKE device=\(metalName) bridge=\(bridgePort.map { "listening:\($0)" } ?? model.bridgeStatus) hotkeys=\(hotKeysRegistered) overlayVisible=\(overlay?.panel.isVisible ?? false) sharingNone=\(overlay?.panel.sharingType == NSWindow.SharingType.none) clickThrough=\(overlay?.panel.ignoresMouseEvents ?? false) edrLayer=\(overlay?.renderer.layer.wantsExtendedDynamicRangeContent ?? false) presentedFrames=\(presented) enqueuedFrames=\(presenter.enqueuedFrames) vsyncCallbacks=\(presenter.vsyncCallbacks) reports=\(totalReports) sourceFPS=\(String(format: "%.1f", telemetry.sourceFPS)) outputFPS=\(String(format: "%.0f", telemetry.outputFPS)) scaler=\"\(telemetry.scaler)\" interpolation=\"\(telemetry.interpolation)\" headroom=\(String(format: "%.2f", telemetry.headroom)) potentialHeadroom=\(String(format: "%.1f", NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)) sessionLocked=\(AppController.sessionLocked()) screenRecording=\(CGPreflightScreenCaptureAccess())")
        let healthy = presented > 0 && bridgePort != nil && telemetry.outputFPS > 0
        print(healthy ? "SMOKE PASS" : "SMOKE FAIL")
        exit(healthy ? 0 : 1)
    }
}

enum SyntheticFrames {
    static func make(index: Int, width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * stride + x * 4
                let moving = (x + index * 8) % width
                base[offset] = UInt8(80 + (y * 120) / height)
                base[offset + 1] = UInt8((moving * 200) / width)
                base[offset + 2] = y < 40 && x < 140 ? 250 : UInt8(140 + (moving % 64))
                base[offset + 3] = 255
            }
        }
        return buffer
    }
}
