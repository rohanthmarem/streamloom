import AppKit
import Foundation
import Observation
import StreamLoomCore

enum CaptureTarget: Equatable {
    case automatic
    case window(windowID: CGWindowID, title: String)
    case region(CGRect)

    var label: String {
        switch self {
        case .automatic: "Auto-lock (browser extension)"
        case .window(_, let title): "Window: \(title)"
        case .region(let rect): "Region \(Int(rect.width))×\(Int(rect.height))"
        }
    }
}

struct Telemetry: Equatable {
    var sourceSize = "—"
    var outputSize = "—"
    var sourceFPS: Double = 0
    var outputFPS: Double = 0
    var gpuMilliseconds: Double = 0
    var latencyMilliseconds: Double = 0
    var scaler = "—"
    var interpolation = "—"
    var headroom: Double = 1
    var duplicatesPerSecond: Double = 0
    var fallback: String?

    var summaryLines: [String] {
        [
            "\(sourceSize) → \(outputSize)",
            String(format: "%.2f fps → %.0f fps", sourceFPS, outputFPS),
            String(format: "GPU %.2f ms · latency %.1f ms", gpuMilliseconds, latencyMilliseconds),
            "SR: \(scaler)",
            "FI: \(interpolation)",
            String(format: "EDR headroom %.2fx", headroom)
        ] + (fallback.map { ["Fallback: \($0)"] } ?? [])
    }
}

@MainActor
@Observable
final class AppModel {
    var mode: EnhancementMode = .off {
        didSet { if mode != oldValue { onModeChange?(mode) } }
    }
    var profiles: [EnhancementMode: ModeProfile] = [:]
    var wipeEnabled = false
    var wipePosition: Double = 0.5
    var telemetryVisible = true
    var compactHUDVisible = false
    var target: CaptureTarget = .automatic
    var telemetry = Telemetry()
    var bridgeStatus = "Starting…"
    var bridgeClients = 0
    var captureStatus = "Idle"
    var screenRecordingGranted = CGPreflightScreenCaptureAccess()
    var lastVideoDescription = "No video reported yet"

    @ObservationIgnored var onModeChange: ((EnhancementMode) -> Void)?
    @ObservationIgnored var onSettingsChange: (() -> Void)?
    @ObservationIgnored private let defaults = UserDefaults.standard

    init() {
        for mode in EnhancementMode.processingModes {
            if let data = defaults.data(forKey: "profile.\(mode.rawValue)"), let saved = try? JSONDecoder().decode(ModeProfile.self, from: data) {
                profiles[mode] = saved
            } else {
                profiles[mode] = ModeProfile.defaults(for: mode)
            }
        }
        telemetryVisible = defaults.object(forKey: "telemetryVisible") as? Bool ?? true
        compactHUDVisible = defaults.object(forKey: "compactHUDVisible") as? Bool ?? false
    }

    var activeProfile: ModeProfile? { profiles[mode] }

    func binding<Value>(_ keyPath: WritableKeyPath<ModeProfile, Value>) -> (get: () -> Value, set: (Value) -> Void)? {
        guard mode != .off, profiles[mode] != nil else { return nil }
        let current = mode
        return (
            get: { self.profiles[current]![keyPath: keyPath] },
            set: { value in
                self.profiles[current]![keyPath: keyPath] = value
                self.persist(current)
                self.onSettingsChange?()
            }
        )
    }

    func resetActiveProfile() {
        guard let defaultsProfile = ModeProfile.defaults(for: mode) else { return }
        profiles[mode] = defaultsProfile
        persist(mode)
        onSettingsChange?()
    }

    func settingsChanged() {
        defaults.set(telemetryVisible, forKey: "telemetryVisible")
        defaults.set(compactHUDVisible, forKey: "compactHUDVisible")
        onSettingsChange?()
    }

    private func persist(_ mode: EnhancementMode) {
        if let profile = profiles[mode], let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: "profile.\(mode.rawValue)")
        }
    }
}
