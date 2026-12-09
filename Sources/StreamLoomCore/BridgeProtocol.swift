import CoreGraphics
import Foundation

public enum BridgeProtocol {
    public static let version = 1
    public static let defaultPort: UInt16 = 47_821
}

public struct BridgeRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public struct BridgeViewport: Codable, Equatable, Sendable {
    public var screenX: Double
    public var screenY: Double
    public var outerWidth: Double
    public var outerHeight: Double
    public var innerWidth: Double
    public var innerHeight: Double

    public init(screenX: Double, screenY: Double, outerWidth: Double, outerHeight: Double, innerWidth: Double, innerHeight: Double) {
        self.screenX = screenX
        self.screenY = screenY
        self.outerWidth = outerWidth
        self.outerHeight = outerHeight
        self.innerWidth = innerWidth
        self.innerHeight = innerHeight
    }
}

public struct VideoTrackMessage: Codable, Equatable, Sendable {
    public var v: Int
    public var type: String
    public var tabId: Int?
    public var videoId: String
    public var pageUrl: String?
    public var title: String?
    public var playing: Bool
    public var fullscreen: Bool
    public var rect: BridgeRect
    public var viewport: BridgeViewport
    public var dpr: Double
    public var videoWidth: Int
    public var videoHeight: Int
    public var inIframe: Bool?
    public var ts: Double?

    public init(v: Int = BridgeProtocol.version, type: String = "video", tabId: Int? = nil, videoId: String, pageUrl: String? = nil, title: String? = nil, playing: Bool, fullscreen: Bool, rect: BridgeRect, viewport: BridgeViewport, dpr: Double, videoWidth: Int, videoHeight: Int, inIframe: Bool? = nil, ts: Double? = nil) {
        self.v = v
        self.type = type
        self.tabId = tabId
        self.videoId = videoId
        self.pageUrl = pageUrl
        self.title = title
        self.playing = playing
        self.fullscreen = fullscreen
        self.rect = rect
        self.viewport = viewport
        self.dpr = dpr
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.inIframe = inIframe
        self.ts = ts
    }
}

public struct HelloMessage: Codable, Equatable, Sendable {
    public var v: Int
    public var type: String
    public var client: String
    public var version: String?
    public var browser: String?
}

public struct VideoLostMessage: Codable, Equatable, Sendable {
    public var v: Int
    public var type: String
    public var tabId: Int?
    public var videoId: String?
}

public enum BridgeInbound: Equatable, Sendable {
    case hello(HelloMessage)
    case video(VideoTrackMessage)
    case videoLost(VideoLostMessage)
    case ping
    case invalid(String)

    public static func decode(_ data: Data) -> BridgeInbound {
        struct Envelope: Decodable { var v: Int?; var type: String? }
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: data), let type = envelope.type else {
            return .invalid("malformed JSON envelope")
        }
        guard envelope.v == BridgeProtocol.version else {
            return .invalid("unsupported protocol version \(envelope.v.map(String.init) ?? "nil")")
        }
        do {
            switch type {
            case "hello": return .hello(try decoder.decode(HelloMessage.self, from: data))
            case "video":
                let message = try decoder.decode(VideoTrackMessage.self, from: data)
                guard message.rect.width > 0, message.rect.height > 0, message.dpr > 0,
                      message.rect.width.isFinite, message.rect.height.isFinite else {
                    return .invalid("video rect must be positive and finite")
                }
                return .video(message)
            case "video-lost": return .videoLost(try decoder.decode(VideoLostMessage.self, from: data))
            case "ping": return .ping
            default: return .invalid("unknown message type \(type)")
            }
        } catch {
            return .invalid("schema error for \(type): \(error)")
        }
    }
}

public struct BridgeOutbound: Codable, Equatable, Sendable {
    public var v: Int = BridgeProtocol.version
    public var type: String
    public var app: String?
    public var mode: String?
    public var accepted: Bool?
    public var error: String?
    public var videoId: String?
    public var sourceRect: BridgeRect?

    public init(type: String, app: String? = nil, mode: String? = nil, accepted: Bool? = nil, error: String? = nil, videoId: String? = nil, sourceRect: BridgeRect? = nil) {
        self.type = type
        self.app = app
        self.mode = mode
        self.accepted = accepted
        self.error = error
        self.videoId = videoId
        self.sourceRect = sourceRect
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)) ?? Data("{}".utf8)
    }
}

public enum BridgeGeometry {
    public static func pageZoom(dpr: Double, backingScale: Double) -> Double {
        guard backingScale > 0 else { return 1 }
        return dpr / backingScale
    }

    public static func contentOrigin(windowFrame: CGRect, viewport: BridgeViewport, zoom: Double, fullscreen: Bool) -> CGPoint {
        let contentWidth = viewport.innerWidth * zoom
        let contentHeight = viewport.innerHeight * zoom
        if fullscreen { return windowFrame.origin }
        let horizontalChrome = max(windowFrame.width - contentWidth, 0)
        let verticalChrome = max(windowFrame.height - contentHeight, 0)
        return CGPoint(x: windowFrame.minX + horizontalChrome / 2, y: windowFrame.minY + verticalChrome)
    }

    public static func videoRectInWindow(_ message: VideoTrackMessage, windowFrame: CGRect, backingScale: Double) -> CGRect {
        let zoom = pageZoom(dpr: message.dpr, backingScale: backingScale)
        let origin = contentOrigin(windowFrame: windowFrame, viewport: message.viewport, zoom: zoom, fullscreen: message.fullscreen)
        let rect = CGRect(
            x: origin.x - windowFrame.minX + message.rect.x * zoom,
            y: origin.y - windowFrame.minY + message.rect.y * zoom,
            width: message.rect.width * zoom,
            height: message.rect.height * zoom
        )
        let bounds = CGRect(origin: .zero, size: windowFrame.size)
        return rect.intersection(bounds).integral
    }

    public static func videoRectOnScreen(_ message: VideoTrackMessage, windowFrame: CGRect, backingScale: Double) -> CGRect {
        videoRectInWindow(message, windowFrame: windowFrame, backingScale: backingScale).offsetBy(dx: windowFrame.minX, dy: windowFrame.minY)
    }

    public static func estimatedWindowFrame(_ message: VideoTrackMessage, backingScale: Double) -> CGRect {
        CGRect(x: message.viewport.screenX, y: message.viewport.screenY, width: message.viewport.outerWidth, height: message.viewport.outerHeight)
    }

    public static func cocoaFrame(fromTopLeftRect rect: CGRect, primaryScreenHeight: Double) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func captureSize(for rectInPoints: CGRect, backingScale: Double, videoWidth: Int, videoHeight: Int) -> (width: Int, height: Int) {
        let displayWidth = rectInPoints.width * backingScale
        let displayHeight = rectInPoints.height * backingScale
        guard videoWidth > 0, videoHeight > 0 else {
            return (evenDimension(displayWidth), evenDimension(displayHeight))
        }
        let scale = min(Double(videoWidth) / max(displayWidth, 1), Double(videoHeight) / max(displayHeight, 1), 1)
        return (evenDimension(displayWidth * scale), evenDimension(displayHeight * scale))
    }

    static func evenDimension(_ value: Double) -> Int {
        max(Int((value / 2).rounded()) * 2, 2)
    }
}
