struct RaftEntry<Command: Codable & Sendable>: Codable, Sendable {
    var term: Int
    /// `nil` in the entry that a new leader starts its term with.
    var command: Command?
}

enum RaftMessage<Command: Codable & Sendable>: Codable, Sendable {
    /// Asks whether the sender could win an election for `term`, without starting it.
    case preVote(term: Int, lastIndex: Int, lastTerm: Int)
    case preVoteResult(term: Int, granted: Bool)
    case requestVote(term: Int, lastIndex: Int, lastTerm: Int)
    case voteResult(term: Int, granted: Bool)
    case append(term: Int, previousIndex: Int, previousTerm: Int, entries: [RaftEntry<Command>], commitIndex: Int)
    case appended(term: Int, matchIndex: Int)
    /// The entry before the new ones is missing or another one. `retryIndex` is where to go on.
    case appendRejected(term: Int, retryIndex: Int)

    var term: Int {
        switch self {
        case .preVote(let term, _, _), .preVoteResult(let term, _), .requestVote(let term, _, _),
             .voteResult(let term, _), .append(let term, _, _, _, _), .appended(let term, _),
             .appendRejected(let term, _):
            term
        }
    }

    /// Whether all numbers are in a range in which calculating with them cannot overflow.
    var isPlausible: Bool {
        let numbers: [Int] = switch self {
        case .preVote(let term, let lastIndex, let lastTerm), .requestVote(let term, let lastIndex, let lastTerm):
            [term, lastIndex, lastTerm]
        case .preVoteResult(let term, _), .voteResult(let term, _):
            [term]
        case .append(let term, let previousIndex, let previousTerm, let entries, let commitIndex):
            [term, previousIndex, previousTerm, commitIndex] + entries.map(\.term)
        case .appended(let term, let index), .appendRejected(let term, let index):
            [term, index]
        }
        return numbers.allSatisfy { (0...(1 << 48)).contains($0) }
    }
}

/// One node of a Raft cluster: agrees with the other nodes on a leader and on the order of a log.
///
/// This is only the state machine. Its owner passes in messages and the time, and then takes what
/// ``drain()`` returns. That makes every run of it reproducible in tests.
///
/// It follows the Raft paper, with these additions:
/// - Pre-votes (section 9.6 of the Raft dissertation): a node that was suspended or cut off for a
///   while does not depose a leader that works for everybody else.
/// - A leader starts its term with an empty entry, which also commits what earlier leaders left.
///
/// Raft expects that nodes may fail but do not lie. Log indices start at 1.
struct RaftNode<Command: Codable & Sendable> {
    enum Role { case follower, preCandidate, candidate, leader }

    struct Output {
        var messages: [(to: PeerID, message: RaftMessage<Command>)] = []
        var committed: [(index: Int, command: Command)] = []
        var isEmpty: Bool { messages.isEmpty && committed.isEmpty }
    }

    let id: PeerID
    /// The other nodes of the cluster.
    private(set) var peers: Set<PeerID>
    private(set) var role = Role.follower
    private(set) var term = 0
    private(set) var leader: PeerID?
    private(set) var log: [RaftEntry<Command>] = []
    private(set) var commitIndex = 0

    private let electionTimeout: ClosedRange<Duration>
    private let heartbeatInterval: Duration
    private var random: any RandomNumberGenerator & Sendable

    private var votedFor: PeerID?
    private var votes: Set<PeerID> = []
    /// Only the leader uses these: the next entry to send to each peer, and the last one it has.
    private var nextIndex: [PeerID: Int] = [:]
    private var matchIndex: [PeerID: Int] = [:]

    private var electionDue: Duration
    private var heartbeatDue = Duration.zero
    private var lastHeardFromLeader: Duration?
    private var output = Output()

    init(
        id: PeerID, peers: Set<PeerID>, electionTimeout: ClosedRange<Duration>, heartbeatInterval: Duration,
        now: Duration, random: any RandomNumberGenerator & Sendable = SystemRandomNumberGenerator()
    ) {
        self.id = id
        self.peers = peers.subtracting([id])
        self.electionTimeout = electionTimeout
        self.heartbeatInterval = heartbeatInterval
        self.random = random
        electionDue = now
        if !self.peers.isEmpty { resetElectionTimer(now) }
    }

    private var lastIndex: Int { log.count }
    private var lastTerm: Int { log.last?.term ?? 0 }
    private func term(at index: Int) -> Int { index == 0 ? 0 : log[index - 1].term }
    private func isMajority(_ count: Int) -> Bool { count > (peers.count + 1) / 2 }

    // MARK: Input

    /// Has to be called often, compared with the heartbeat interval.
    mutating func tick(_ now: Duration) {
        if role == .leader {
            if now >= heartbeatDue { replicate(now) }
        } else if now >= electionDue {
            campaign(as: .preCandidate, now)
        }
    }

    /// Adds a command to the log. Only the leader can do that.
    mutating func propose(_ command: Command, _ now: Duration) -> Bool {
        guard role == .leader else { return false }
        log.append(RaftEntry(term: term, command: command))
        replicate(now)
        advanceCommitIndex(now)
        return true
    }

    /// Goes on without a peer, for good. A majority is counted among the remaining nodes from now on.
    ///
    /// If nodes disagree about who is gone, parts of the cluster can commit different entries.
    mutating func remove(_ peer: PeerID, _ now: Duration) {
        guard peers.remove(peer) != nil else { return }
        votes.remove(peer)
        if leader == peer { leader = nil }
        switch role {
        case .leader: advanceCommitIndex(now)
        case .candidate, .preCandidate: countVotes(now)
        case .follower: if peers.isEmpty { electionDue = now }
        }
    }

    mutating func receive(_ message: RaftMessage<Command>, from peer: PeerID, _ now: Duration) {
        guard peers.contains(peer), message.isPlausible else { return }

        switch message {
        case .preVote, .preVoteResult(_, granted: true): break // of a term that has not started
        default: if message.term > term { stepDown(to: message.term, now) }
        }

        switch message {
        case .preVote(let newTerm, let lastIndex, let lastTerm):
            let granted = newTerm > term && isUpToDate(lastIndex, lastTerm) && !hasLiveLeader(now)
            send(.preVoteResult(term: granted ? newTerm : term, granted: granted), to: peer)

        case .preVoteResult(let newTerm, let granted):
            guard role == .preCandidate, granted, newTerm == term + 1 else { return }
            votes.insert(peer)
            countVotes(now)

        case .requestVote(let candidateTerm, let lastIndex, let lastTerm):
            let granted = candidateTerm == term && (votedFor == nil || votedFor == peer)
                && isUpToDate(lastIndex, lastTerm)
            if granted {
                votedFor = peer
                resetElectionTimer(now)
            }
            send(.voteResult(term: term, granted: granted), to: peer)

        case .voteResult(let voteTerm, let granted):
            guard role == .candidate, granted, voteTerm == term else { return }
            votes.insert(peer)
            countVotes(now)

        case .append(let leaderTerm, let previousIndex, let previousTerm, let entries, let leaderCommit):
            guard leaderTerm == term else {
                // An old leader steps down when it sees our term
                send(.appendRejected(term: term, retryIndex: 1), to: peer)
                return
            }
            guard role != .leader else { return }
            role = .follower
            leader = peer
            lastHeardFromLeader = now
            resetElectionTimer(now)
            append(entries, after: previousIndex, previousTerm, leaderCommit: leaderCommit, to: peer)

        case .appended(let followerTerm, let index):
            guard role == .leader, followerTerm == term, index <= lastIndex else { return }
            matchIndex[peer] = max(matchIndex[peer] ?? 0, index)
            nextIndex[peer] = max(nextIndex[peer] ?? 1, index + 1)
            advanceCommitIndex(now)

        case .appendRejected(let followerTerm, let retryIndex):
            guard role == .leader, followerTerm == term else { return }
            // Always at least one entry back, or a peer could keep us from getting anywhere
            let next = min(retryIndex, (nextIndex[peer] ?? 1) - 1)
            nextIndex[peer] = max(next, (matchIndex[peer] ?? 0) + 1)
            sendEntries(to: peer)
        }
    }

    /// Takes the messages to send and the newly committed commands.
    mutating func drain() -> Output {
        defer { output = Output() }
        return output
    }

    // MARK: Elections

    private mutating func campaign(as candidate: Role, _ now: Duration) {
        role = candidate
        leader = nil
        votes = [id]
        resetElectionTimer(now)
        if candidate == .candidate {
            term += 1
            votedFor = id
        }
        for peer in peers {
            send(candidate == .candidate
                ? .requestVote(term: term, lastIndex: lastIndex, lastTerm: lastTerm)
                : .preVote(term: term + 1, lastIndex: lastIndex, lastTerm: lastTerm), to: peer)
        }
        countVotes(now)
    }

    private mutating func countVotes(_ now: Duration) {
        guard isMajority(votes.count) else { return }
        if role == .preCandidate {
            campaign(as: .candidate, now)
        } else if role == .candidate {
            role = .leader
            leader = id
            nextIndex = Dictionary(uniqueKeysWithValues: peers.map { ($0, lastIndex + 1) })
            matchIndex = [:]
            log.append(RaftEntry(term: term, command: nil))
            replicate(now)
            advanceCommitIndex(now)
        }
    }

    private mutating func stepDown(to newTerm: Int, _ now: Duration) {
        if role == .leader { resetElectionTimer(now) }
        term = newTerm
        votedFor = nil
        leader = nil
        role = .follower
    }

    private func isUpToDate(_ index: Int, _ term: Int) -> Bool {
        (term, index) >= (lastTerm, lastIndex)
    }

    private func hasLiveLeader(_ now: Duration) -> Bool {
        if role == .leader { return true }
        guard leader != nil, let lastHeardFromLeader else { return false }
        return now - lastHeardFromLeader < electionTimeout.lowerBound
    }

    private mutating func resetElectionTimer(_ now: Duration) {
        let spread = electionTimeout.upperBound - electionTimeout.lowerBound
        electionDue = now + electionTimeout.lowerBound + spread * Double.random(in: 0...1, using: &random)
    }

    // MARK: Replication

    private mutating func replicate(_ now: Duration) {
        heartbeatDue = now + heartbeatInterval
        for peer in peers { sendEntries(to: peer) }
    }

    private mutating func sendEntries(to peer: PeerID) {
        let next = nextIndex[peer] ?? 1
        send(.append(
            term: term, previousIndex: next - 1, previousTerm: term(at: next - 1),
            entries: Array(log[(next - 1)...]), commitIndex: commitIndex), to: peer)
        // Expect them to arrive instead of sending them again with every message. If they do not,
        // the peer rejects the next message and says where to go on.
        nextIndex[peer] = lastIndex + 1
    }

    private mutating func append(
        _ entries: [RaftEntry<Command>], after previousIndex: Int, _ previousTerm: Int, leaderCommit: Int,
        to leader: PeerID
    ) {
        guard previousIndex <= lastIndex else {
            send(.appendRejected(term: term, retryIndex: lastIndex + 1), to: leader)
            return
        }
        guard term(at: previousIndex) == previousTerm else {
            // Skip all entries of the conflicting term at once
            var first = previousIndex
            while first > commitIndex + 1, term(at: first - 1) == term(at: previousIndex) { first -= 1 }
            send(.appendRejected(term: term, retryIndex: first), to: leader)
            return
        }
        for (offset, entry) in entries.enumerated() {
            let index = previousIndex + 1 + offset
            if index <= lastIndex {
                if term(at: index) == entry.term { continue }
                // Cannot happen unless somebody cheats: what is committed stays
                guard index > commitIndex else { return }
                log.removeSubrange((index - 1)...)
            }
            log.append(entry)
        }
        let matchIndex = previousIndex + entries.count
        commit(upTo: min(leaderCommit, matchIndex))
        send(.appended(term: term, matchIndex: matchIndex), to: leader)
    }

    private mutating func advanceCommitIndex(_ now: Duration) {
        // Entries of earlier terms are only committed together with one of this term (section 5.4.2)
        for index in stride(from: lastIndex, to: commitIndex, by: -1) where term(at: index) == term {
            guard isMajority(1 + peers.count { (matchIndex[$0] ?? 0) >= index }) else { continue }
            commit(upTo: index)
            // Tell the others at once, so that they do not wait for the next heartbeat
            replicate(now)
            return
        }
    }

    private mutating func commit(upTo index: Int) {
        while commitIndex < index {
            commitIndex += 1
            if let command = log[commitIndex - 1].command {
                output.committed.append((commitIndex, command))
            }
        }
    }

    private mutating func send(_ message: RaftMessage<Command>, to peer: PeerID) {
        output.messages.append((peer, message))
    }
}
