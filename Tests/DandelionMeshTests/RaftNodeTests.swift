import Testing
@testable import DandelionMesh

@Suite struct RaftNodeTests {
    typealias Message = RaftMessage<String>
    let a = PeerID(rawValue: "a")
    let b = PeerID(rawValue: "b")
    let c = PeerID(rawValue: "c")

    private func follower() -> RaftNode<String> {
        RaftNode(
            id: a, peers: [a, b, c], electionTimeout: .seconds(2) ... .seconds(4),
            heartbeatInterval: .milliseconds(400), now: .zero)
    }

    private func leader() -> RaftNode<String> {
        var node = follower()
        node.tick(.seconds(5))
        node.receive(.preVoteResult(term: 1, granted: true), from: b, .seconds(5))
        node.receive(.voteResult(term: 1, granted: true), from: b, .seconds(5))
        #expect(node.role == .leader)
        _ = node.drain()
        return node
    }

    private func entries(_ terms: Int...) -> [RaftEntry<String>] {
        terms.map { RaftEntry(term: $0, command: "of term \($0)") }
    }

    @Test func votesOncePerTerm() {
        var node = follower()
        node.receive(.requestVote(term: 1, lastIndex: 0, lastTerm: 0), from: b, .zero)
        node.receive(.requestVote(term: 1, lastIndex: 0, lastTerm: 0), from: c, .zero)
        node.receive(.requestVote(term: 1, lastIndex: 0, lastTerm: 0), from: b, .zero)
        let votes = node.drain().messages.map { message -> Bool? in
            if case .voteResult(1, let granted) = message.message { granted } else { nil }
        }
        #expect(votes == [true, false, true])
    }

    @Test func doesNotVoteForSomeoneWhoMissesEntries() {
        var node = follower()
        node.receive(.append(term: 2, previousIndex: 0, previousTerm: 0, entries: entries(1, 2), commitIndex: 0), from: b, .zero)
        _ = node.drain()
        for (index, term) in [(1, 2), (5, 1)] {
            node.receive(.requestVote(term: node.term + 1, lastIndex: index, lastTerm: term), from: c, .zero)
            guard case .voteResult(_, granted: false)? = node.drain().messages.first?.message else {
                Issue.record("voted for a log that ends with \(index) of term \(term)")
                return
            }
        }
    }

    @Test func replacesConflictingEntriesAndSaysWhereToGoOn() {
        var node = follower()
        node.receive(.append(term: 2, previousIndex: 0, previousTerm: 0, entries: entries(1, 2, 2, 2), commitIndex: 1), from: b, .zero)
        _ = node.drain()

        node.receive(.append(term: 3, previousIndex: 9, previousTerm: 3, entries: [], commitIndex: 1), from: c, .zero)
        guard case .appendRejected(3, retryIndex: 5)? = node.drain().messages.first?.message else {
            Issue.record("a short log goes on after its end")
            return
        }
        node.receive(.append(term: 3, previousIndex: 4, previousTerm: 3, entries: [], commitIndex: 1), from: c, .zero)
        guard case .appendRejected(3, retryIndex: 2)? = node.drain().messages.first?.message else {
            Issue.record("a conflict goes on with the first entry of the term")
            return
        }
        node.receive(.append(term: 3, previousIndex: 1, previousTerm: 1, entries: entries(3), commitIndex: 2), from: c, .zero)
        #expect(node.log.map(\.term) == [1, 3])
        let committed = node.drain().committed.map(\.index)
        #expect(committed == [2])
    }

    @Test func commitsOnlyWhatTheLeaderHasConfirmed() {
        var node = follower()
        node.receive(.append(term: 1, previousIndex: 0, previousTerm: 0, entries: entries(1, 1, 1), commitIndex: 0), from: b, .zero)
        // The leader has committed three entries, but says nothing about our second and third
        node.receive(.append(term: 2, previousIndex: 1, previousTerm: 1, entries: [], commitIndex: 3), from: c, .zero)
        #expect(node.commitIndex == 1)
    }

    @Test func neverTakesBackWhatIsCommitted() {
        var node = follower()
        node.receive(.append(term: 1, previousIndex: 0, previousTerm: 0, entries: entries(1, 1), commitIndex: 2), from: b, .zero)
        node.receive(.append(term: 2, previousIndex: 0, previousTerm: 0, entries: entries(2, 2, 2), commitIndex: 3), from: c, .zero)
        #expect(node.log.map(\.term) == [1, 1])
        #expect(node.commitIndex == 2)
    }

    @Test func entriesOfOldTermsAreOnlyCommittedWithOneOfTheOwn() {
        var node = follower()
        node.receive(.append(term: 1, previousIndex: 0, previousTerm: 0, entries: entries(1), commitIndex: 0), from: b, .zero)
        node.tick(.seconds(5))
        node.receive(.preVoteResult(term: 2, granted: true), from: c, .seconds(5))
        node.receive(.voteResult(term: 2, granted: true), from: c, .seconds(5))
        #expect(node.log.map(\.term) == [1, 2])
        // A majority has the old entry now, but another leader could still replace it
        node.receive(.appended(term: 2, matchIndex: 1), from: c, .seconds(5))
        #expect(node.commitIndex == 0)
        node.receive(.appended(term: 2, matchIndex: 2), from: c, .seconds(5))
        #expect(node.commitIndex == 2)
    }

    @Test func holdsOnToALeaderThatIsAlive() {
        var node = follower()
        node.receive(.append(term: 1, previousIndex: 0, previousTerm: 0, entries: [], commitIndex: 0), from: b, .seconds(1))
        _ = node.drain()
        for (time, expected) in [(Duration.seconds(2), false), (.seconds(3.5), true)] {
            node.receive(.preVote(term: 2, lastIndex: 0, lastTerm: 0), from: c, time)
            guard case .preVoteResult(_, let granted)? = node.drain().messages.first?.message else {
                Issue.record("no answer")
                return
            }
            #expect(granted == expected)
        }
        #expect(node.term == 1)
    }

    @Test func leaderStepsDownInANewerTerm() {
        var node = leader()
        node.receive(.appendRejected(term: 7, retryIndex: 1), from: b, .seconds(5))
        #expect(node.role == .follower)
        #expect(node.term == 7)
        #expect(node.leader == nil)
        let isAccepted = node.propose("late", .seconds(5))
        #expect(!isAccepted)
    }

    @Test func survivesSenselessMessages() {
        let messages: [Message] = [
            .preVote(term: .max, lastIndex: .max, lastTerm: .max),
            .requestVote(term: -1, lastIndex: -5, lastTerm: 0),
            .append(term: .max, previousIndex: 0, previousTerm: 0, entries: [], commitIndex: .max),
            .append(term: 1, previousIndex: -1, previousTerm: 0, entries: entries(1), commitIndex: 0),
            .append(term: 1, previousIndex: .max, previousTerm: 0, entries: entries(1), commitIndex: 0),
            .append(term: 1, previousIndex: 0, previousTerm: 0, entries: [], commitIndex: 1000),
            .appended(term: 1, matchIndex: 1000),
            .appended(term: 1, matchIndex: .min),
            .appendRejected(term: 1, retryIndex: 1000),
            .appendRejected(term: 1, retryIndex: 0),
            .voteResult(term: 1, granted: true),
        ]
        for var node in [follower(), leader()] {
            for message in messages {
                node.receive(message, from: b, .seconds(5))
                node.receive(message, from: PeerID(rawValue: "stranger"), .seconds(5))
                node.tick(.seconds(6))
            }
            #expect(node.commitIndex == 0)
            #expect(node.term <= 2)
        }
    }
}
