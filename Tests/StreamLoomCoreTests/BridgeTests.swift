import CoreGraphics
import Foundation
import Testing
@testable import StreamLoomCore

func videoMessage(rect: BridgeRect, inner: (Double, Double) = (1200, 720), dpr: Double = 2, fullscreen: Bool = false, size: (Int, Int) = (1920, 1080)) -> VideoTrackMessage {
    VideoTrackMessage(videoId: "v1", pageUrl: "https://www.twitch.tv/example", title: "Stream", playing: true, fullscreen: fullscreen, rect: rect, viewport: BridgeViewport(screenX: 100, screenY: 50, outerWidth: 1200, outerHeight: 800, innerWidth: inner.0, innerHeight: inner.1), dpr: dpr, videoWidth: size.0, videoHeight: size.1)
}

struct BridgeProtocolTests {
    @Test func decodesValidVideoMessages() throws {
        let data = try JSONEncoder().encode(videoMessage(rect: BridgeRect(x: 10, y: 20, width: 640, height: 360)))
        guard case .video(let message) = BridgeInbound.decode(data) else {
            Issue.record("expected video message")
            return
        }
        #expect(message.videoWidth == 1920)
        #expect(message.rect.width == 640)
    }

    @Test func rejectsMalformedAndUnsupportedMessages() {
        #expect(BridgeInbound.decode(Data("not json".utf8)) == .invalid("malformed JSON envelope"))
        #expect(BridgeInbound.decode(Data(#"{"v":9,"type":"video"}"#.utf8)) == .invalid("unsupported protocol version 9"))
        if case .invalid = BridgeInbound.decode(Data(#"{"v":1,"type":"video","videoId":"x"}"#.utf8)) {} else {
            Issue.record("schema violation should be invalid")
        }
        let zero = try? JSONEncoder().encode(videoMessage(rect: BridgeRect(x: 0, y: 0, width: 0, height: 10)))
        #expect(BridgeInbound.decode(zero ?? Data()) == .invalid("video rect must be positive and finite"))
        #expect(BridgeInbound.decode(Data(#"{"v":1,"type":"ping"}"#.utf8)) == .ping)
    }

    @Test func mapsViewportRectIntoWindowAndScreenSpace() {
        let window = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let message = videoMessage(rect: BridgeRect(x: 10, y: 20, width: 640, height: 360))
        #expect(BridgeGeometry.videoRectInWindow(message, windowFrame: window, backingScale: 2) == CGRect(x: 10, y: 100, width: 640, height: 360))
        #expect(BridgeGeometry.videoRectOnScreen(message, windowFrame: window, backingScale: 2) == CGRect(x: 110, y: 150, width: 640, height: 360))
    }

    @Test func accountsForPageZoom() {
        let window = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let message = videoMessage(rect: BridgeRect(x: 0, y: 0, width: 800, height: 450), inner: (960, 576), dpr: 2.5)
        let rect = BridgeGeometry.videoRectInWindow(message, windowFrame: window, backingScale: 2)
        #expect(rect == CGRect(x: 0, y: 80, width: 1000, height: 563))
    }

    @Test func fullscreenVideoUsesTheWholeWindow() {
        let window = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let message = videoMessage(rect: BridgeRect(x: 0, y: 0, width: 1512, height: 982), inner: (1512, 982), fullscreen: true)
        #expect(BridgeGeometry.videoRectInWindow(message, windowFrame: window, backingScale: 2) == window)
    }

    @Test func capturesAtNativeVideoResolutionWhenDisplayedLarger() {
        let size = BridgeGeometry.captureSize(for: CGRect(x: 0, y: 0, width: 1280, height: 720), backingScale: 2, videoWidth: 960, videoHeight: 540)
        #expect(size.width == 960 && size.height == 540)
        let small = BridgeGeometry.captureSize(for: CGRect(x: 0, y: 0, width: 320, height: 180), backingScale: 2, videoWidth: 1920, videoHeight: 1080)
        #expect(small.width == 640 && small.height == 360)
    }

    @Test func convertsTopLeftRectsToCocoaFrames() {
        #expect(BridgeGeometry.cocoaFrame(fromTopLeftRect: CGRect(x: 10, y: 20, width: 100, height: 50), primaryScreenHeight: 1000) == CGRect(x: 10, y: 930, width: 100, height: 50))
    }

    @Test func onlyExtensionOriginsMayConnect() {
        #expect(BridgeServer.isAllowedOrigin("chrome-extension://abcdefghijklmnop"))
        #expect(BridgeServer.isAllowedOrigin(nil))
        #expect(!BridgeServer.isAllowedOrigin("https://evil.example"))
        #expect(!BridgeServer.isAllowedOrigin("http://localhost:3000"))
    }
}

final class ReceivedMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [BridgeInbound] = []
    private var ports: [UInt16] = []

    func append(_ message: BridgeInbound) { lock.withLock { storage.append(message) } }
    func setPort(_ port: UInt16) { lock.withLock { ports.append(port) } }
    var messages: [BridgeInbound] { lock.withLock { storage } }
    var port: UInt16? { lock.withLock { ports.last } }
}

@Suite(.serialized)
struct BridgeServerTests {
    func startServer(_ received: ReceivedMessages) async throws -> (BridgeServer, UInt16) {
        let server = BridgeServer(port: 0, onMessage: { inbound, _ in
            received.append(inbound)
            return BridgeReplies.standardReply(to: inbound, mode: .sports)
        }, onEvent: { event in
            if case .listening(let port) = event { received.setPort(port) }
        })
        try server.start()
        for _ in 0..<100 where received.port == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        return (server, try #require(received.port))
    }

    @Test func roundTripsHelloAndVideoOverWebSocket() async throws {
        let received = ReceivedMessages()
        let (server, port) = try await startServer(received)
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)")!)
        request.setValue("chrome-extension://streamloomtest", forHTTPHeaderField: "Origin")
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        try await task.send(.string(#"{"v":1,"type":"hello","client":"test","version":"1.0.0"}"#))
        guard case .string(let welcome) = try await task.receive() else { throw StreamLoomError.unsupported("binary") }
        #expect(welcome.contains(#""type":"welcome""#))
        #expect(welcome.contains(#""mode":"sports""#))
        let video = String(data: try JSONEncoder().encode(videoMessage(rect: BridgeRect(x: 1, y: 2, width: 300, height: 200))), encoding: .utf8)!
        try await task.send(.string(video))
        guard case .string(let ack) = try await task.receive() else { throw StreamLoomError.unsupported("binary") }
        #expect(ack.contains(#""type":"ack""#))
        #expect(received.messages.contains { if case .video(let m) = $0 { return m.rect.width == 300 } else { return false } })
        task.cancel(with: .normalClosure, reason: nil)
    }

    @Test func rejectsWebPageOrigins() async throws {
        let received = ReceivedMessages()
        let (server, port) = try await startServer(received)
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)")!)
        request.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        await #expect(throws: (any Error).self) {
            try await task.send(.string(#"{"v":1,"type":"ping"}"#))
            _ = try await task.receive()
        }
        #expect(received.messages.isEmpty)
    }
}
