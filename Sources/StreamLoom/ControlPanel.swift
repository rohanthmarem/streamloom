import AppKit
import ScreenCaptureKit
import StreamLoomCore
import SwiftUI

struct WindowChoice: Identifiable, Hashable {
    let id: CGWindowID
    let title: String
}

struct ProfileSlider: View {
    let title: String
    let range: ClosedRange<Double>
    let format: String
    let value: (get: () -> Float, set: (Float) -> Void)

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: format, Double(value.get()))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(value.get()) }, set: { value.set(Float($0)) }), in: range)
                .controlSize(.small)
        }
    }
}

struct ProfileToggle: View {
    let title: String
    let value: (get: () -> Bool, set: (Bool) -> Void)

    var body: some View {
        Toggle(title, isOn: Binding(get: { value.get() }, set: { value.set($0) })).font(.caption).toggleStyle(.switch).controlSize(.mini)
    }
}

struct ControlPanelView: View {
    @Bindable var model: AppModel
    let windowChoices: () async -> [WindowChoice]
    let onPickWindow: (WindowChoice) -> Void
    let onPickRegion: () -> Void
    let onAutomatic: () -> Void
    let onRequestPermission: () -> Void
    @State private var windows: [WindowChoice] = []
    @State private var showTuning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("StreamLoom").font(.headline)
                Spacer()
                Text(model.bridgeClients > 0 ? "Extension connected" : model.bridgeStatus)
                    .font(.caption2).foregroundStyle(model.bridgeClients > 0 ? .green : .secondary)
            }
            Picker("Mode", selection: $model.mode) {
                ForEach([EnhancementMode.off, .regular, .sports, .movie], id: \.self) { mode in
                    Text("\(mode.displayName) ⌥⌘\(mode.hotKeyDigit)").tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if !model.screenRecordingGranted {
                Button("Grant Screen Recording permission…", action: onRequestPermission)
                    .font(.caption)
            }

            GroupBox("Target") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.target.label).font(.caption).lineLimit(1)
                    Text(model.lastVideoDescription).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    HStack {
                        Button("Auto", action: onAutomatic).controlSize(.small)
                        Menu("Window") {
                            ForEach(windows) { choice in
                                Button(choice.title) { onPickWindow(choice) }
                            }
                        }
                        .controlSize(.small)
                        .task { windows = await windowChoices() }
                        Button("Region…", action: onPickRegion).controlSize(.small)
                    }
                    Text(model.captureStatus).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Compare & diagnostics") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Split-screen before/after wipe", isOn: $model.wipeEnabled).font(.caption)
                        .onChange(of: model.wipeEnabled) { model.settingsChanged() }
                    if model.wipeEnabled {
                        Slider(value: $model.wipePosition, in: 0.05...0.95).controlSize(.small)
                            .onChange(of: model.wipePosition) { model.settingsChanged() }
                    }
                    Toggle("Telemetry", isOn: $model.telemetryVisible).font(.caption)
                        .onChange(of: model.telemetryVisible) { model.settingsChanged() }
                    Toggle("Compact floating HUD", isOn: $model.compactHUDVisible).font(.caption)
                        .onChange(of: model.compactHUDVisible) { model.settingsChanged() }
                    if model.telemetryVisible {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(model.telemetry.summaryLines, id: \.self) { line in
                                Text(line).font(.caption2.monospaced())
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if model.mode != .off {
                DisclosureGroup("Fine-tune \(model.mode.displayName)", isExpanded: $showTuning) {
                    tuning
                }
                .font(.caption)
            }

            HStack {
                Button("Reset mode defaults") { model.resetActiveProfile() }.controlSize(.small).disabled(model.mode == .off)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    @ViewBuilder
    private var tuning: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let value = model.binding(\.sharpening) { ProfileSlider(title: "Sharpening (CAS)", range: 0...1, format: "%.2f", value: value) }
            if let value = model.binding(\.vibrance) { ProfileSlider(title: "OKLab vibrance", range: 0...0.5, format: "%.2f", value: value) }
            if let value = model.binding(\.skinProtection) { ProfileSlider(title: "Skin-tone protection", range: 0...1, format: "%.2f", value: value) }
            if let value = model.binding(\.edrPeak) { ProfileSlider(title: "EDR highlight peak", range: 1...3, format: "%.2fx", value: value) }
            if let value = model.binding(\.edrThreshold) { ProfileSlider(title: "EDR highlight threshold", range: 0.5...0.95, format: "%.2f", value: value) }
            if let value = model.binding(\.grain) { ProfileSlider(title: "Film grain", range: 0...0.25, format: "%.2f", value: value) }
            if let value = model.binding(\.shadowRecovery) { ProfileSlider(title: "Shadow recovery", range: 0...0.4, format: "%.2f", value: value) }
            if let value = model.binding(\.microContrast) { ProfileSlider(title: "Micro-contrast", range: 0...0.3, format: "%.2f", value: value) }
            if let value = model.binding(\.deblockStrength) { ProfileSlider(title: "Deblocking", range: 0...1, format: "%.2f", value: value) }
            if let value = model.binding(\.debandStrength) { ProfileSlider(title: "Debanding", range: 0...1, format: "%.2f", value: value) }
            if let value = model.binding(\.temporalDenoise) { ProfileSlider(title: "Temporal denoise (VT)", range: 0...0.5, format: "%.2f", value: value) }
            if let value = model.binding(\.superResolution) { ProfileToggle(title: "ML super-resolution", value: value) }
            if let value = model.binding(\.hudProtection) { ProfileToggle(title: "HUD / scorebug protection", value: value) }
            if model.mode == .regular, let value = model.binding(\.allow120InRegular) { ProfileToggle(title: "Interpolate to 120 fps", value: value) }
            if model.mode == .movie, let value = model.binding(\.cinemaDeJudder) { ProfileToggle(title: "Cinema de-judder (subtle)", value: value) }
            if model.mode == .sports, let value = model.binding(\.turfRolloff) { ProfileSlider(title: "Turf anti-clip rolloff", range: 0...1, format: "%.2f", value: value) }
        }
    }
}

struct CompactHUDView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach([EnhancementMode.off, .regular, .sports, .movie], id: \.self) { mode in
                    Button(mode.displayName) { model.mode = mode }
                        .buttonStyle(.borderedProminent)
                        .tint(model.mode == mode ? .accentColor : .gray.opacity(0.4))
                        .controlSize(.small)
                }
            }
            if model.telemetryVisible {
                ForEach(model.telemetry.summaryLines, id: \.self) { line in
                    Text(line).font(.caption2.monospaced()).foregroundStyle(.white)
                }
            }
        }
        .padding(10)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}
