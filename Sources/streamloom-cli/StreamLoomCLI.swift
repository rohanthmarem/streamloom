import AppKit
import AVFoundation
import CoreVideo
import Foundation
import Metal
import StreamLoomCore

@main
struct StreamLoomCLI {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        guard let command = arguments.first else {
            printUsage()
            exit(2)
        }
        arguments.removeFirst()
        do {
            switch command {
            case "bench": try await Bench(options: Options(arguments)).run()
            case "caps": try Caps.run()
            case "kernels": try await KernelProfile(options: Options(arguments)).run()
            case "serve": try Serve(options: Options(arguments)).run()
            default:
                printUsage()
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        usage:
          streamloom-cli bench --input <video> [--mode regular|sports|movie|all] [--out <dir>] [--frames N]
                               [--scale 2] [--browser-hz 0] [--headroom 2.0] [--expect-fps N] [--budget-ms 8]
          streamloom-cli caps
          streamloom-cli kernels [--iterations 40]
          streamloom-cli serve [--port 47821] [--exit-after N]
        """)
    }
}

struct Options {
    private var values: [String: String] = [:]

    init(_ arguments: [String]) {
        var index = 0
        while index < arguments.count {
            let key = arguments[index]
            if key.hasPrefix("--") {
                let name = String(key.dropFirst(2))
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") {
                    values[name] = arguments[index + 1]
                    index += 2
                    continue
                }
                values[name] = "true"
            }
            index += 1
        }
    }

    func string(_ name: String) -> String? { values[name] }
    func double(_ name: String) -> Double? { values[name].flatMap(Double.init) }
    func int(_ name: String) -> Int? { values[name].flatMap(Int.init) }
}

enum Caps {
    static func run() throws {
        let context = try MetalContext()
        let caps = ScalerCapabilities.live(device: context.device)
        print("device: \(context.device.name)")
        print("shader diagnostics: \(context.compileDiagnostics ?? "none")")
        print("VT low-latency super-resolution: supported=\(caps.superResolutionSupported) max-dimension=\(caps.superResolutionMaximumDimension)")
        for (width, height) in [(640, 360), (854, 480), (960, 540), (1280, 720), (1920, 1080), (3840, 2160)] {
            let factors = caps.superResolutionFactors(width, height)
            print("  \(width)x\(height): scale factors \(factors.isEmpty ? "none (MetalFX fallback)" : factors.map { String($0) }.joined(separator: ", "))")
        }
        print("VT low-latency frame interpolation: supported=\(caps.interpolationSupported) max-dimension=\(caps.interpolationMaximumDimension.map(String.init) ?? "n/a") max-pixels=\(caps.interpolationMaximumPixels.map(String.init) ?? "n/a")")
        print("VT temporal noise filter: supported=\(caps.temporalNoiseSupported)")
        print("MetalFX spatial scaler: supported=\(caps.metalFXSpatialSupported)")
        for mode in EnhancementMode.processingModes {
            let profile = ModeProfile.defaults(for: mode)!
            for (width, height) in [(960, 540), (1920, 1080)] {
                let plan = BackendSelector.select(sourceWidth: width, sourceHeight: height, targetWidth: width * 2, targetHeight: height * 2, profile: profile, capabilities: caps)
                print("plan \(mode.rawValue) \(width)x\(height)->\(width * 2)x\(height * 2): scaler=\(plan.scaler.displayName) interpolation=\(plan.interpolation.displayName) denoise=\(plan.temporalDenoise)\(plan.fallbackReason.map { " fallback=\($0)" } ?? "")")
            }
        }
    }
}

struct Serve {
    let options: Options

    func run() throws {
        let port = UInt16(options.int("port") ?? Int(BridgeProtocol.defaultPort))
        let exitAfter = options.int("exit-after")
        let counter = MessageCounter()
        let server = BridgeServer(port: port, onMessage: { inbound, _ in
            emit(inbound)
            let reply = BridgeReplies.standardReply(to: inbound, mode: .regular)
            if let exitAfter, counter.increment() >= exitAfter {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { exit(0) }
            }
            return reply
        }, onEvent: { event in
            switch event {
            case .listening(let port): emitLine("LISTENING \(port)")
            case .failed(let reason):
                emitLine("FAILED \(reason)")
                exit(1)
            case .connected: emitLine("CONNECTED")
            case .disconnected: emitLine("DISCONNECTED")
            }
        })
        try server.start()
        dispatchMain()
    }
}

final class MessageCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

func emitLine(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func emit(_ inbound: BridgeInbound) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    switch inbound {
    case .hello(let message):
        emitLine("HELLO " + (String(data: (try? encoder.encode(message)) ?? Data(), encoding: .utf8) ?? ""))
    case .video(let message):
        emitLine("VIDEO " + (String(data: (try? encoder.encode(message)) ?? Data(), encoding: .utf8) ?? ""))
    case .videoLost(let message):
        emitLine("LOST " + (String(data: (try? encoder.encode(message)) ?? Data(), encoding: .utf8) ?? ""))
    case .ping:
        emitLine("PING")
    case .invalid(let reason):
        emitLine("INVALID \(reason)")
    }
}
