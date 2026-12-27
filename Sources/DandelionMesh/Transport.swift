import Foundation

public enum TransportEvent: Sendable {
    /// Sent once for every remote peer, also for those who were connected from the start.
    case connected(String)
    case disconnected(String)
    case received(Data, from: String)
    case failed(any Error)
}

/// Carries bytes between the devices of a match, such as ``LocalNetworkTransport`` or ``GameKitTransport``.
///
/// Remote peers are known by names that only need to have a meaning on this device. What is sent to
/// a peer has to arrive complete and in order for as long as the peer is connected, and
/// `received(_:from:)` has to name the real sender.
public protocol Transport: Sendable {
    /// Read by one ``Mesh``.
    var events: AsyncStream<TransportEvent> { get }

    /// The size of the biggest message that ``send(_:to:)`` takes, in bytes.
    var maximumMessageSize: Int { get }

    func send(_ data: Data, to peer: String) throws

    /// Leaves the match.
    func close()
}
