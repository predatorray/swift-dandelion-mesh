public enum MeshError: Error, Equatable {
    /// The mesh was closed before the message was accepted.
    case closed
    /// The recipient does not play in this match, or the match is not ready yet.
    case unknownPeer
}

public struct MeshMessage<Content: Codable & Sendable>: Sendable {
    /// The place of the message in the log. It is the same on every device.
    public let index: Int
    public let sender: PeerID
    /// Whether the message was sent to the local peer alone.
    public let isPrivate: Bool
    public let content: Content
}

extension MeshMessage: Equatable where Content: Equatable {}

public enum MeshEvent<Content: Codable & Sendable>: Sendable {
    /// Everybody is here. The peers, the local one included, have the same order on every device.
    case ready(peers: [PeerID])
    /// A message that the peers have agreed on. Everybody gets the same messages in the same order,
    /// except that private ones only reach their recipient. The local peer's own public messages
    /// come here too, so change the state of the game here and not when sending.
    case message(MeshMessage<Content>)
    /// A peer sent something that cannot be read: an error in the game, or an attempt to cheat.
    case unreadableMessage(from: PeerID)
    /// A peer has received other messages than we have, or claims to. Without cheating this does not
    /// happen: the app of the peer or of a leader is a modified one. Comes once for each peer.
    case disagreement(with: PeerID)
    case peerDisconnected(PeerID)
    case peerReconnected(PeerID)
    /// The peer whose device orders the messages at the moment. This matters to nobody but the
    /// network, but without a leader the match stands still.
    case leaderChanged(PeerID?)
    case failed(any Error)
}

public struct MeshConfiguration: Sendable {
    /// Who has to be there for the match to go on.
    public enum Quorum: Sendable {
        /// More than half of all peers of the match. The others can come back at any time, and no
        /// two devices ever disagree about the log. The match stands still while too few are there.
        case allPeers
        /// More than half of the peers who have not left. Whoever loses the connection is out for
        /// good, and the match goes on even for the last one.
        ///
        /// Devices that do not agree on who has left can go on separately, with different logs. That
        /// takes a network that breaks in the middle, not just peers who quit.
        case remainingPeers
    }

    public var quorum: Quorum
    /// How long to wait for a silent leader before electing another one. Each device picks a random
    /// time in this range.
    public var electionTimeout: ClosedRange<Duration>
    /// How often the leader reports. Has to be much shorter than the election timeout.
    public var heartbeatInterval: Duration

    public init(
        quorum: Quorum = .allPeers,
        electionTimeout: ClosedRange<Duration> = .seconds(2) ... .seconds(4),
        heartbeatInterval: Duration = .milliseconds(400)
    ) {
        self.quorum = quorum
        self.electionTimeout = electionTimeout
        self.heartbeatInterval = heartbeatInterval
    }
}
