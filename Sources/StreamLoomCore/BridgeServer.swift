import Foundation
import Network

public final class BridgeServer: @unchecked Sendable {
    public typealias MessageHandler = @Sendable (BridgeInbound, UUID) -> BridgeOutbound?
    public typealias StateHandler = @Sendable (BridgeServerEvent) -> Void

    private let queue = DispatchQueue(label: "StreamLoom.bridge")
    private let requestedPort: UInt16
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private let onMessage: MessageHandler
    private let onEvent: StateHandler

    public init(port: UInt16 = BridgeProtocol.defaultPort, onMessage: @escaping MessageHandler, onEvent: @escaping StateHandler = { _ in }) {
        requestedPort = port
        self.onMessage = onMessage
        self.onEvent = onEvent
    }

    public static func isAllowedOrigin(_ origin: String?) -> Bool {
        guard let origin, !origin.isEmpty else { return true }
        let lowered = origin.lowercased()
        return lowered.hasPrefix("chrome-extension://") || lowered.hasPrefix("moz-extension://") || lowered.hasPrefix("safari-web-extension://")
    }

    public func start() throws {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = 64 * 1024
        options.setClientRequestHandler(queue) { _, headers in
            let origin = headers.first { $0.name.lowercased() == "origin" }?.value
            return NWProtocolWebSocket.Response(status: BridgeServer.isAllowedOrigin(origin) ? .accept : .reject, subprotocol: nil, additionalHeaders: nil)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onEvent(.listening(port: listener.port?.rawValue ?? self.requestedPort))
            case .failed(let error):
                self.onEvent(.failed(String(describing: error)))
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    public func broadcast(_ message: BridgeOutbound) {
        queue.async {
            for connection in self.connections.values { self.send(message, on: connection) }
        }
    }

    public var connectionCount: Int { queue.sync { connections.count } }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onEvent(.connected(id))
                self.receive(on: connection, id: id)
            case .failed, .cancelled:
                self.connections[id] = nil
                self.onEvent(.disconnected(id))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection, id: UUID) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata, metadata.opcode == .close {
                connection.cancel()
                return
            }
            if let content, !content.isEmpty {
                let inbound = BridgeInbound.decode(content)
                if let reply = self.onMessage(inbound, id) {
                    self.send(reply, on: connection)
                }
            }
            self.receive(on: connection, id: id)
        }
    }

    private func send(_ message: BridgeOutbound, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "bridge", metadata: [metadata])
        connection.send(content: message.encoded(), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }
}

public enum BridgeServerEvent: Sendable {
    case listening(port: UInt16)
    case failed(String)
    case connected(UUID)
    case disconnected(UUID)
}

public enum BridgeReplies {
    public static func standardReply(to inbound: BridgeInbound, mode: EnhancementMode) -> BridgeOutbound? {
        switch inbound {
        case .hello:
            return BridgeOutbound(type: "welcome", app: "StreamLoom", mode: mode.rawValue)
        case .video(let message):
            return BridgeOutbound(type: "ack", mode: mode.rawValue, accepted: true, videoId: message.videoId)
        case .videoLost(let message):
            return BridgeOutbound(type: "ack", mode: mode.rawValue, accepted: true, videoId: message.videoId)
        case .ping:
            return BridgeOutbound(type: "pong", mode: mode.rawValue)
        case .invalid(let reason):
            return BridgeOutbound(type: "error", accepted: false, error: reason)
        }
    }
}
