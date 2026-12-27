import Foundation
import Testing
@testable import DandelionMesh

/// A peer whose events are written down as they come.
private actor Seat {
    nonisolated let mesh: Mesh<String>
    nonisolated let transport: InMemoryTransport
    private(set) var peers: [PeerID] = []
    private(set) var messages: [MeshMessage<String>] = []
    private(set) var leader: PeerID?
    private(set) var disconnected: Set<PeerID> = []

    init(_ transport: InMemoryTransport, peerCount: Int, quorum: MeshConfiguration.Quorum) {
        self.transport = transport
        mesh = Mesh(transport: transport, peerCount: peerCount, configuration: MeshConfiguration(
            quorum: quorum, electionTimeout: .milliseconds(300) ... .milliseconds(600),
            heartbeatInterval: .milliseconds(50)))
    }

    func start() async {
        Task { for await event in mesh.events { record(event) } }
        await mesh.start()
    }

    private func record(_ event: MeshEvent<String>) {
        switch event {
        case .ready(let peers): self.peers = peers
        case .message(let message): messages.append(message)
        case .leaderChanged(let leader): self.leader = leader
        case .peerDisconnected(let peer): disconnected.insert(peer)
        case .peerReconnected(let peer): disconnected.remove(peer)
        case .unreadableMessage, .disagreement, .failed: Issue.record("unexpected \(event)")
        }
    }

    var contents: [String] { messages.map(\.content) }
}

private func waitUntil(
    _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool
) async throws {
    for _ in 0..<1500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting until \(what)", sourceLocation: sourceLocation)
    throw CancellationError()
}

private func makeMesh(
    of count: Int, quorum: MeshConfiguration.Quorum = .allPeers, maximumMessageSize: Int = 32 * 1024
) async throws -> [Seat] {
    let seats = InMemoryTransport.connected(count: count, maximumMessageSize: maximumMessageSize)
        .map { Seat($0, peerCount: count, quorum: quorum) }
    for seat in seats { await seat.start() }
    for seat in seats { try await waitUntil("there is a leader") { await seat.leader != nil } }
    return seats
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct MeshTests {
    @Test func everybodySeesTheSameMessagesInTheSameOrder() async throws {
        let seats = try await makeMesh(of: 4)
        let peers = await seats[0].peers
        #expect(Set(peers) == Set(seats.map(\.mesh.localPeer)))
        for seat in seats { #expect(await seat.peers == peers) }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, seat) in seats.enumerated() {
                group.addTask { for i in 0..<25 { try await seat.mesh.send("\(index)-\(i)") } }
            }
            try await group.waitForAll()
        }
        for seat in seats { try await waitUntil("all is there") { await seat.messages.count == 100 } }
        let messages = await seats[0].messages
        for seat in seats { #expect(await seat.messages == messages) }
        for (index, seat) in seats.enumerated() {
            #expect(messages.filter { $0.sender == seat.mesh.localPeer }.map(\.content) == (0..<25).map { "\(index)-\($0)" })
        }
        for seat in seats { await seat.mesh.close() }
    }

    @Test func privateMessagesReachOnlyTheirRecipient() async throws {
        let seats = try await makeMesh(of: 3)
        try await seats[0].mesh.send("secret", to: seats[1].mesh.localPeer)
        try await seats[0].mesh.send("public")
        for seat in seats { try await waitUntil("the public one is there") { await seat.contents.contains("public") } }
        #expect(await seats[0].contents == ["public"])
        #expect(await seats[1].contents == ["secret", "public"])
        #expect(await seats[1].messages.map(\.isPrivate) == [true, false])
        #expect(await seats[1].messages[0].sender == seats[0].mesh.localPeer)
        #expect(await seats[2].contents == ["public"])
        await #expect(throws: MeshError.unknownPeer) {
            try await seats[0].mesh.send("lost", to: PeerID(rawValue: "nobody"))
        }
        for seat in seats { await seat.mesh.close() }
    }

    @Test func messagesArriveOnceWhenTheLeaderLeaves() async throws {
        let seats = try await makeMesh(of: 4)
        let leader = try #require(await seats[0].leader)
        let others = seats.filter { $0.mesh.localPeer != leader }
        let sending = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, seat) in others.enumerated() {
                    group.addTask { for i in 0..<40 { try await seat.mesh.send("\(index)-\(i)") } }
                }
                try await group.waitForAll()
            }
        }
        try await waitUntil("the match is running") { await others[0].messages.count > 10 }
        await seats.first { $0.mesh.localPeer == leader }!.mesh.close()
        try await sending.value
        for seat in others { try await waitUntil("all is there") { await seat.messages.count >= 120 } }
        let messages = await others[0].messages
        #expect(messages.count == 120 && Set(messages.map(\.content)).count == 120)
        for seat in others {
            #expect(await seat.messages == messages)
            #expect(await seat.disconnected == [leader])
        }
        for seat in others { await seat.mesh.close() }
    }

    @Test func waitsForAMajorityAndGoesOnWhenItIsBack() async throws {
        let seats = try await makeMesh(of: 2)
        seats[0].transport.setConnected(false, to: seats[1].transport)
        try await waitUntil("the loss is noticed") { await !seats[0].disconnected.isEmpty }
        let sending = Task { try await seats[0].mesh.send("are you there?") }
        try await Task.sleep(for: .seconds(1))
        #expect(await seats[0].messages.isEmpty)

        seats[0].transport.setConnected(true, to: seats[1].transport)
        try await sending.value
        for seat in seats {
            try await waitUntil("the message is there") { await seat.contents == ["are you there?"] }
            #expect(await seat.disconnected.isEmpty)
        }
        for seat in seats { await seat.mesh.close() }
    }

    @Test func remainingPeersGoOnDownToTheLast() async throws {
        var seats = try await makeMesh(of: 4, quorum: .remainingPeers)
        var expected: [String] = []
        while let seat = seats.first {
            expected.append("\(seats.count) left")
            try await seat.mesh.send(expected.last!)
            for seat in seats { try await waitUntil("it is there") { await seat.contents == expected } }
            await seats.removeLast().mesh.close()
        }
    }

    @Test func whoeverDroppedOutStaysOut() async throws {
        let seats = try await makeMesh(of: 3, quorum: .remainingPeers)
        for other in seats[1...] { seats[0].transport.setConnected(false, to: other.transport) }
        try await waitUntil("the loss is noticed") { await seats[1].disconnected.count == 1 }
        for other in seats[1...] { seats[0].transport.setConnected(true, to: other.transport) }
        try await seats[0].mesh.send("alone")
        try await seats[1].mesh.send("together")
        try await waitUntil("it is there") { await seats[2].contents == ["together"] }
        #expect(await seats[0].contents == ["alone"])
        #expect(await seats[1].contents == ["together"])
        for seat in seats { await seat.mesh.close() }
    }

    @Test func aSinglePeerNeedsNobody() async throws {
        let seats = try await makeMesh(of: 1)
        try await seats[0].mesh.send("hello")
        try await waitUntil("it is there") { await seats[0].contents == ["hello"] }
        await seats[0].mesh.close()
    }

    @Test func cutsBigMessages() async throws {
        let seats = try await makeMesh(of: 2, maximumMessageSize: 100)
        let big = String(repeating: "牌", count: 20_000)
        try await seats[0].mesh.send(big)
        try await seats[1].mesh.send(big)
        for seat in seats { try await waitUntil("both are there") { await seat.contents == [big, big] } }
        for seat in seats { await seat.mesh.close() }
    }

    @Test func messagesSentBeforeTheStartWait() async throws {
        let transports = InMemoryTransport.connected(count: 2)
        let seats = transports.map { Seat($0, peerCount: 2, quorum: .allPeers) }
        await seats[0].start()
        let sending = Task { try await seats[0].mesh.send("early") }
        // The other device takes a while, and misses the first greeting
        try await Task.sleep(for: .milliseconds(300))
        await seats[1].start()
        try await sending.value
        try await waitUntil("it is there") { await seats[1].contents == ["early"] }
        for seat in seats { await seat.mesh.close() }
    }

    @Test func closingFailsWhatIsWaiting() async throws {
        let seat = Seat(InMemoryTransport.connected(count: 2)[0], peerCount: 2, quorum: .allPeers)
        await seat.start()
        let sending = Task { try await seat.mesh.send("never") }
        try await Task.sleep(for: .milliseconds(100))
        await seat.mesh.close()
        await #expect(throws: MeshError.closed) { try await sending.value }
        await #expect(throws: MeshError.closed) { try await seat.mesh.send("too late") }
    }

    @Test func garbageDoesNoHarm() async throws {
        let transports = InMemoryTransport.connected(count: 3)
        let seats = transports[..<2].map { Seat($0, peerCount: 2, quorum: .allPeers) }
        // The third one is no peer, but talks to them
        for seat in seats {
            for data in [Data(), Data([3]), Data([3, 1, 2]), Data([3]) + Data(#"{"hello":{}}"#.utf8)] {
                try transports[2].send(data, to: seat.transport.name)
            }
            await seat.start()
        }
        try await seats[0].mesh.send("fine")
        try await waitUntil("it is there") { await seats[1].contents == ["fine"] }
        for seat in seats { await seat.mesh.close() }
    }
}
