import Foundation

/// Lets the peers of a match agree on one list of messages without a server.
///
/// It reaches the other devices through a ``Transport``: the local network, Game Center, or any other.
///
/// The devices elect a leader, which puts the messages of all peers in order (with the Raft
/// algorithm). If the leader goes away, another device takes over. A game that changes its state only
/// by the messages from ``events`` has the same state on every device.
///
/// ```swift
/// let mesh = Mesh<Move>(match: match) // a GKMatch
/// await mesh.start()
/// for await event in mesh.events {
///     if case .message(let message) = event { game.apply(message.content, by: message.sender) }
/// }
/// ```
///
/// The leader cannot forge or change messages, because they are signed, and cannot read private ones.
/// If it shows different peers different messages, or another order, they notice it with the next
/// message of each other: ``MeshEvent/disagreement(with:)``. Raft does expect the devices to run the
/// real app, though: a modified one can still stop the match, or hold messages back.
public actor Mesh<Content: Codable & Sendable> {
    private enum Packet: Codable {
        /// `isReply` keeps two devices from greeting each other forever.
        case hello(version: Int, Credentials, isReply: Bool)
        case raft(RaftMessage<SignedMessage>)
        /// Asks the leader to put a message in the log.
        case propose(SignedMessage)
    }

    private struct Link {
        var assembler = Framing.Assembler()
        var credentials: Credentials?
        var isConnected = true
    }

    private struct Pending {
        let sequence: Int
        let recipient: PeerID?
        let body: Data
        let continuation: CheckedContinuation<Void, any Error>
        var signed: SignedMessage?
    }

    /// Where the pending messages were last sent to.
    private struct Attempt: Equatable {
        let leader: PeerID
        let term: Int
    }

    private static var version: Int { 2 }

    /// The local peer.
    public nonisolated let localPeer: PeerID
    /// What happens in the match. Can be read once.
    public nonisolated let events: AsyncStream<MeshEvent<Content>>

    let transport: any Transport
    private let peerCount: Int
    /// `nil` if whoever comes first takes part.
    private let expectedPeers: Set<PeerID>?
    private let configuration: MeshConfiguration
    private let identity: MeshIdentity
    private let eventContinuation: AsyncStream<MeshEvent<Content>>.Continuation
    private let startTime = ContinuousClock.now
    private var tasks: [Task<Void, Never>] = []
    private var isClosed = false

    private var links: [String: Link] = [:]
    private var helloDue = Duration.zero
    /// Both are set as soon as all peers are known.
    private var roster: Roster?
    private var node: RaftNode<SignedMessage>?
    private var reportedLeader: PeerID?

    private var pending: [Pending] = []
    private var sentCount = 0
    private var lastAttempt: Attempt?
    private var retryDue = Duration.zero
    /// The sequence number that the next message of each peer must have.
    private var nextSequence: [PeerID: Int] = [:]
    /// What we had received after each message, starting with none.
    private var histories = [History()]
    private var disagreeing: Set<PeerID> = []

    /// Starts a match with the first peers that connect.
    ///
    /// - Parameter peerCount: The number of peers of the match, including the local one. The match
    ///   starts when all of them are connected.
    public init(transport: any Transport, peerCount: Int, configuration: MeshConfiguration = MeshConfiguration()) {
        precondition(peerCount >= 1)
        self.init(transport, MeshIdentity(), peerCount, nil, configuration)
    }

    /// Starts a match with certain peers, for example those who have met in a lobby. Nobody else can
    /// take the place of one.
    ///
    /// - Parameter peers: The peers of the match. The local one may be left out.
    public init(
        transport: any Transport, identity: MeshIdentity, peers: Set<PeerID>,
        configuration: MeshConfiguration = MeshConfiguration()
    ) {
        let others = peers.subtracting([identity.id])
        self.init(transport, identity, others.count + 1, others, configuration)
    }

    private init(
        _ transport: any Transport, _ identity: MeshIdentity, _ peerCount: Int, _ expectedPeers: Set<PeerID>?,
        _ configuration: MeshConfiguration
    ) {
        self.transport = transport
        self.identity = identity
        self.peerCount = peerCount
        self.expectedPeers = expectedPeers
        self.configuration = configuration
        localPeer = identity.id
        (events, eventContinuation) = AsyncStream.makeStream()
    }

    deinit {
        for task in tasks { task.cancel() }
    }

    // MARK: API

    /// Starts to connect. The mesh works until ``close()``.
    public func start() {
        guard tasks.isEmpty, !isClosed else { return }
        let transportEvents = transport.events
        tasks.append(Task { [weak self] in
            for await event in transportEvents { await self?.handle(event) }
        })
        let interval = configuration.heartbeatInterval / 8
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: interval)
            }
        })
        completeRoster()
    }

    /// Sends a message to everybody, and returns when it has its place in the log.
    ///
    /// Messages of one peer keep their order. If the leader fails, the message is sent to the next
    /// one, so this can take as long as the match stands still. Cancelling the task does not take the
    /// message back.
    public func send(_ content: Content) async throws {
        try await enqueue(try JSONEncoder().encode(content), to: nil)
    }

    /// Sends a message that only one peer can read. It takes its place in the log like any other,
    /// and everybody can see that it was sent.
    public func send(_ content: Content, to peer: PeerID) async throws {
        guard let roster else { throw MeshError.unknownPeer }
        let body = try roster.seal(try JSONEncoder().encode(content), from: localPeer, to: peer)
        try await enqueue(body, to: peer)
    }

    /// The transport's name of a peer, for example to look up more about it there.
    public func transportName(of peer: PeerID) -> String? {
        links.first { $0.value.credentials?.id == peer }?.key
    }

    /// Leaves the match. Messages that were not accepted yet fail with ``MeshError/closed``.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        for task in tasks { task.cancel() }
        transport.close()
        let waiting = pending
        pending = []
        for message in waiting { message.continuation.resume(throwing: MeshError.closed) }
        eventContinuation.finish()
    }

    // MARK: Peers

    private var now: Duration { startTime.duration(to: .now) }

    private func handle(_ event: TransportEvent) {
        guard !isClosed else { return }
        switch event {
        case .connected(let name): connected(name)
        case .disconnected(let name): disconnected(name)
        case .failed(let error): eventContinuation.yield(.failed(error))
        case .received(let data, let name):
            // GameKit can deliver the first message before it reports the peer
            if links[name]?.isConnected != true { connected(name) }
            guard links[name]?.isConnected == true, let message = links[name]?.assembler.add(data),
                  let packet = try? JSONDecoder().decode(Packet.self, from: message) else { return }
            handle(packet, from: name)
        }
        pump()
    }

    private func connected(_ name: String) {
        guard links[name]?.isConnected != true else { return }
        // Only links of peers in the roster are kept after a disconnect, and those are out now
        if links[name] != nil, configuration.quorum == .remainingPeers { return }
        links[name, default: Link()].isConnected = true
        if let id = links[name]?.credentials?.id {
            eventContinuation.yield(.peerReconnected(id))
        } else {
            sendHello(to: name, isReply: false)
        }
    }

    private func disconnected(_ name: String) {
        guard let link = links[name], link.isConnected else { return }
        guard node != nil, let id = link.credentials?.id else {
            links[name] = nil
            return
        }
        links[name]!.isConnected = false
        links[name]!.assembler = Framing.Assembler()
        if configuration.quorum == .remainingPeers { node!.remove(id, now) }
        eventContinuation.yield(.peerDisconnected(id))
    }

    private func sendHello(to name: String, isReply: Bool) {
        send(.hello(version: Self.version, identity.credentials, isReply: isReply), to: name)
    }

    private func handle(_ packet: Packet, from name: String) {
        switch packet {
        case .hello(let version, let credentials, let isReply):
            guard version == Self.version, credentials.isValid else { return }
            let id = credentials.id
            guard expectedPeers?.contains(id) ?? true else { return }
            // The first keys of a peer are final, and no two peers can have the same
            let isKnown = links[name]?.credentials == credentials
            let isTaken = id == localPeer || transportName(of: id) != nil
            if !isKnown {
                guard roster == nil, links[name]?.credentials == nil, !isTaken else { return }
                links[name]?.credentials = credentials
            }
            if !isReply { sendHello(to: name, isReply: true) }
            completeRoster()

        case .raft(let message):
            guard let id = links[name]?.credentials?.id else { return }
            node?.receive(message, from: id, now)

        case .propose(let message):
            // Leave out what would not be delivered anyway
            guard let roster, node?.role == .leader, message.sender == links[name]?.credentials?.id,
                  message.sequence >= nextSequence[message.sender, default: 0],
                  roster.isAuthentic(message) else { return }
            _ = node?.propose(message, now)
        }
    }

    private func completeRoster() {
        let others = links.values.compactMap(\.credentials)
        guard roster == nil, others.count == peerCount - 1 else { return }
        let roster = Roster(others + [identity.credentials])
        self.roster = roster
        node = RaftNode(
            id: localPeer, peers: Set(roster.peers), electionTimeout: configuration.electionTimeout,
            heartbeatInterval: configuration.heartbeatInterval, now: now)
        eventContinuation.yield(.ready(peers: roster.peers))
    }

    private func tick() {
        guard !isClosed else { return }
        if now >= helloDue {
            helloDue = now + .seconds(1)
            // The other device may not have listened yet when we said hello
            for (name, link) in links where link.isConnected && link.credentials == nil {
                sendHello(to: name, isReply: false)
            }
        }
        node?.tick(now)
        pump()
    }

    // MARK: Messages

    private func enqueue(_ body: Data, to recipient: PeerID?) async throws {
        guard !isClosed else { throw MeshError.closed }
        try await withCheckedThrowingContinuation { continuation in
            pending.append(Pending(
                sequence: sentCount, recipient: recipient, body: body, continuation: continuation))
            sentCount += 1
            pump()
        }
    }

    /// Does what follows from the last input: sends messages, delivers what was agreed on.
    private func pump() {
        while !isClosed, node != nil {
            sendPending()
            let output = node!.drain()
            if output.isEmpty { break }
            for (peer, message) in output.messages { send(.raft(message), to: peer) }
            for (index, message) in output.committed { deliver(message, at: index) }
        }
        if let node, node.leader != reportedLeader {
            reportedLeader = node.leader
            eventContinuation.yield(.leaderChanged(node.leader))
        }
    }

    /// Hands messages to the leader: new ones at once, and all of them again if the leader changed or
    /// did not get them into the log for a while.
    private func sendPending() {
        guard let roster, let node, let leader = node.leader, !pending.isEmpty else { return }
        let attempt = Attempt(leader: leader, term: node.term)
        // What is in our own log stays there as long as we are the leader
        let sendAll = attempt != lastAttempt || (leader != localPeer && now >= retryDue)
        if sendAll {
            lastAttempt = attempt
            retryDue = now + configuration.electionTimeout.upperBound
        }
        for i in pending.indices where sendAll || pending[i].signed == nil {
            if pending[i].signed == nil {
                let message = SignedMessage(
                    sender: localPeer, sequence: pending[i].sequence, recipient: pending[i].recipient,
                    history: histories.last!, body: pending[i].body)
                // Signing with a key of our own does not fail
                pending[i].signed = try? roster.sign(message, with: identity)
            }
            guard let message = pending[i].signed else { continue }
            if leader == localPeer {
                _ = self.node?.propose(message, now)
            } else {
                send(.propose(message), to: leader)
            }
        }
    }

    /// Every device makes the same decisions here, because they depend on nothing but the log.
    private func deliver(_ message: SignedMessage, at index: Int) {
        guard let roster, message.sequence == nextSequence[message.sender, default: 0],
              roster.isAuthentic(message) else { return } // sent twice, out of order, or forged
        nextSequence[message.sender] = message.sequence + 1
        // Whatever the sender had received comes before this message, so we have it too
        let isKnown = histories.indices.contains(message.history.count) && histories[message.history.count] == message.history
        if !isKnown, disagreeing.insert(message.sender).inserted {
            eventContinuation.yield(.disagreement(with: message.sender))
        }
        histories.append(roster.history(histories.last!, adding: message))

        if message.recipient == nil || message.recipient == localPeer {
            let isPrivate = message.recipient != nil
            if let body = isPrivate ? try? roster.open(message, with: identity) : message.body,
               let content = try? JSONDecoder().decode(Content.self, from: body) {
                eventContinuation.yield(.message(MeshMessage(
                    index: index, sender: message.sender, isPrivate: isPrivate, content: content)))
            } else {
                eventContinuation.yield(.unreadableMessage(from: message.sender))
            }
        }
        if message.sender == localPeer, pending.first?.sequence == message.sequence {
            pending.removeFirst().continuation.resume()
        }
    }

    private func send(_ packet: Packet, to peer: PeerID) {
        guard let name = transportName(of: peer) else { return }
        send(packet, to: name)
    }

    private func send(_ packet: Packet, to name: String) {
        guard links[name]?.isConnected == true, let data = try? JSONEncoder().encode(packet) else { return }
        for piece in Framing.split(data, maximumSize: transport.maximumMessageSize) {
            // What does not arrive is sent again later: by Raft, or because it stays in `pending`
            do { try transport.send(piece, to: name) } catch { return }
        }
    }
}
