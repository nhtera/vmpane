import Foundation
import Network
import VMPaneRemote

/// A port open for phones, with the keys it accepts fixed when it opens.
final class GatewayListener: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let ended: Task<Void, Never>

    /// `onFailure`: the port closed by itself later (a network change).
    static func open(
        _ keys: [RemoteTLS.Key], port: UInt16?, name: UUID, accept: @escaping @Sendable (NWConnection) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) async throws -> GatewayListener {
        let parameters = RemoteTLS.parameters(keys)
        // Phones connected through the port before stay connected when it opens again with other keys.
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        listener.service = NWListener.Service(name: name.uuidString, type: RemoteProtocol.serviceType)
        listener.newConnectionHandler = accept
        let (states, state) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { state.yield($0) }
        listener.start(queue: DispatchQueue(label: "app.vmpane.gateway"))
        for await state in states {
            switch state {
            case .ready:
                guard let port = listener.port?.rawValue else { continue }
                return GatewayListener(listener, port, states, onFailure)
            case .failed(let error), .waiting(let error):
                listener.cancel()
                throw error
            case .cancelled: throw CancellationError()
            default: continue
            }
        }
        listener.cancel()
        throw CancellationError()
    }

    private init(
        _ listener: NWListener, _ port: UInt16, _ states: AsyncStream<NWListener.State>, _ onFailure: @escaping @Sendable () -> Void
    ) {
        self.listener = listener
        self.port = port
        ended = Task {
            for await state in states {
                if case .cancelled = state { return }
                if case .failed = state { return onFailure() }
            }
        }
    }

    /// Returns once the port is free again.
    func close() async {
        listener.cancel()
        await ended.value
    }
}
