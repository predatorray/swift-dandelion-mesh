import Foundation

/// Connects peers inside one process: for tests, previews, and games against bots.
public final class InMemoryTransport: Transport {
    public let events: AsyncStream<TransportEvent>
    public let maximumMessageSize: Int
    /// The name that the other peers know this one by.
    public let name: String

    private let network: Network

    /// Makes the connected transports of `count` peers.
    public static func connected(count: Int, maximumMessageSize: Int = 32 * 1024) -> [InMemoryTransport] {
        let network = Network()
        let transports = (0..<count).map { index in
            let (events, continuation) = AsyncStream<TransportEvent>.makeStream()
            let name = "peer-\(index + 1)"
            network.join(name, continuation)
            return InMemoryTransport(name: name, events: events, maximumMessageSize: maximumMessageSize, network: network)
        }
        for (index, a) in transports.enumerated() {
            for b in transports[(index + 1)...] { network.setConnected(true, a.name, b.name) }
        }
        return transports
    }

    private init(name: String, events: AsyncStream<TransportEvent>, maximumMessageSize: Int, network: Network) {
        self.name = name
        self.events = events
        self.maximumMessageSize = maximumMessageSize
        self.network = network
    }

    public func send(_ data: Data, to peer: String) throws {
        network.send(data, from: name, to: peer)
    }

    public func close() {
        network.leave(name)
    }

    /// Cuts or restores the connection between two peers, to test how a game deals with it.
    public func setConnected(_ isConnected: Bool, to other: InMemoryTransport) {
        network.setConnected(isConnected, name, other.name)
    }

    private final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var peers: [String: AsyncStream<TransportEvent>.Continuation] = [:]
        private var connections: Set<Set<String>> = []

        func join(_ name: String, _ continuation: AsyncStream<TransportEvent>.Continuation) {
            lock.withLock { peers[name] = continuation }
        }

        func setConnected(_ isConnected: Bool, _ a: String, _ b: String) {
            lock.withLock {
                guard let toA = peers[a], let toB = peers[b] else { return }
                if isConnected {
                    guard connections.insert([a, b]).inserted else { return }
                    toA.yield(.connected(b))
                    toB.yield(.connected(a))
                } else {
                    guard connections.remove([a, b]) != nil else { return }
                    toA.yield(.disconnected(b))
                    toB.yield(.disconnected(a))
                }
            }
        }

        func send(_ data: Data, from sender: String, to recipient: String) {
            lock.withLock {
                guard connections.contains([sender, recipient]) else { return }
                _ = peers[recipient]?.yield(.received(data, from: sender))
            }
        }

        func leave(_ name: String) {
            let others = lock.withLock { peers.keys.filter { $0 != name } }
            for other in others { setConnected(false, name, other) }
            lock.withLock { peers.removeValue(forKey: name) }?.finish()
        }
    }
}
