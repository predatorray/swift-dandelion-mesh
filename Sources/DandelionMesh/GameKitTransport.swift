#if canImport(GameKit) && !os(watchOS)
import Foundation
import GameKit

extension Mesh {
    /// Connects the players of a real-time Game Center match.
    ///
    /// Make the mesh as soon as GameKit hands over the match: it becomes the delegate of the match, and
    /// what arrives without a delegate can get lost.
    public init(match: GKMatch, configuration: MeshConfiguration = MeshConfiguration()) {
        let transport = GameKitTransport(match: match)
        self.init(transport: transport, peerCount: transport.peerCount, configuration: configuration)
    }

    /// The Game Center player behind a peer, for example to show the name and the picture. `nil` for the
    /// local peer, and if the mesh does not use Game Center.
    public func gameCenterPlayer(for peer: PeerID) -> GKPlayer? {
        guard let transport = transport as? GameKitTransport, let name = transportName(of: peer) else { return nil }
        return transport.player(named: name)
    }
}

/// Carries messages between the players of a real-time Game Center match.
///
/// ``Mesh/init(match:configuration:)`` makes one.
public final class GameKitTransport: NSObject, Transport, GKMatchDelegate, @unchecked Sendable {
    public let events: AsyncStream<TransportEvent>
    /// GameKit has a limit for reliable messages that it does not document any more. It was 87 kB.
    public let maximumMessageSize = 32 * 1024
    /// The number of players the match is made for, including the local one and those still to come.
    public let peerCount: Int

    private let match: GKMatch
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let lock = NSLock()
    private var players: [String: GKPlayer] = [:]

    public init(match: GKMatch) {
        self.match = match
        peerCount = match.players.count + match.expectedPlayerCount + 1
        (events, continuation) = AsyncStream.makeStream()
        super.init()
        match.delegate = self
        // GameKit does not report the players who were there before the delegate
        for player in match.players { connected(player) }
    }

    /// The Game Center player with the name that ``Mesh/transportName(of:)`` returns.
    public func player(named name: String) -> GKPlayer? {
        lock.withLock { players[name] }
    }

    public func send(_ data: Data, to player: String) throws {
        guard let player = self.player(named: player) else { return }
        try match.send(data, to: [player], dataMode: .reliable)
    }

    public func close() {
        match.delegate = nil
        match.disconnect()
        continuation.finish()
    }

    // The game player ID of a player can be another one on every device, which is why it is only used
    // as a name here and never sent to anybody
    private func connected(_ player: GKPlayer) {
        lock.withLock { players[player.gamePlayerID] = player }
        continuation.yield(.connected(player.gamePlayerID))
    }

    // MARK: GKMatchDelegate

    public func match(_ match: GKMatch, didReceive data: Data, fromRemotePlayer player: GKPlayer) {
        lock.withLock { players[player.gamePlayerID] = player }
        continuation.yield(.received(data, from: player.gamePlayerID))
    }

    public func match(_ match: GKMatch, player: GKPlayer, didChange state: GKPlayerConnectionState) {
        switch state {
        case .connected: connected(player)
        case .disconnected: continuation.yield(.disconnected(player.gamePlayerID))
        default: break
        }
    }

    public func match(_ match: GKMatch, didFailWithError error: (any Error)?) {
        continuation.yield(.failed(error ?? GKError(.unknown)))
    }

    /// GameKit only asks this in matches of two players.
    public func match(_ match: GKMatch, shouldReinviteDisconnectedPlayer player: GKPlayer) -> Bool {
        true
    }
}
#endif
