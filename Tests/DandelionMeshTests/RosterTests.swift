import Foundation
import Testing
@testable import DandelionMesh

/// Leaves a message out of what it passes on to one peer, as the modified app of a leader could.
private final class CheatingTransport: Transport, @unchecked Sendable {
    let own: InMemoryTransport
    private let lock = NSLock()
    private var victim: String?

    init(_ own: InMemoryTransport) { self.own = own }

    var events: AsyncStream<TransportEvent> { own.events }
    var maximumMessageSize: Int { own.maximumMessageSize }
    func close() { own.close() }
    func hide(from victim: String) { lock.withLock { self.victim = victim } }

    func send(_ data: Data, to peer: String) throws {
        let isVictim = lock.withLock { victim == peer }
        try own.send(isVictim ? hidden(data) : data, to: peer)
    }

    private func hidden(_ data: Data) -> Data {
        guard var packet = try? JSONSerialization.jsonObject(with: data.dropFirst()) as? [String: [String: [String: Any]]],
              var append = packet["raft"]?["_0"]?["append"] as? [String: Any],
              var entries = append["entries"] as? [[String: Any]] else { return data }
        for i in entries.indices {
            guard let body = (entries[i]["command"] as? [String: Any])?["body"] as? String,
                  Data(base64Encoded: body) == Data(#""hidden""#.utf8) else { continue }
            entries[i]["command"] = nil
        }
        append["entries"] = entries
        packet["raft"]!["_0"]!["append"] = append
        return data.prefix(1) + (try! JSONSerialization.data(withJSONObject: packet))
    }
}

/// Writes down what a mesh reports.
private actor Log {
    private(set) var leader: PeerID?
    private(set) var contents: [String] = []
    private(set) var disagreeing: [PeerID] = []
    private(set) var peers: [PeerID] = []

    func follow(_ mesh: Mesh<String>) async {
        Task {
            for await event in mesh.events {
                switch event {
                case .ready(let peers): self.peers = peers
                case .leaderChanged(let leader): self.leader = leader
                case .message(let message): contents.append(message.content)
                case .disagreement(let peer): disagreeing.append(peer)
                default: break
                }
            }
        }
        await mesh.start()
    }
}

private func until(_ what: Comment, _ condition: () async -> Bool) async throws {
    for _ in 0..<1500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting until \(what)")
    throw CancellationError()
}

private let quick = MeshConfiguration(
    electionTimeout: .milliseconds(300) ... .milliseconds(600), heartbeatInterval: .milliseconds(50))

@Suite(.serialized, .timeLimit(.minutes(1))) struct RosterTests {
    @Test func aLeaderCannotHideAMessageFromOnePeer() async throws {
        let transports = InMemoryTransport.connected(count: 4).map(CheatingTransport.init)
        let meshes = transports.map { Mesh<String>(transport: $0, peerCount: 4, configuration: quick) }
        let logs = meshes.map { _ in Log() }
        for (log, mesh) in zip(logs, meshes) { await log.follow(mesh) }
        for log in logs { try await until("there is a leader") { await log.leader != nil } }

        let leader = await logs[0].leader
        let cheat = try #require(meshes.firstIndex { $0.localPeer == leader })
        let honest = meshes.indices.filter { $0 != cheat }
        let victim = honest[0]
        transports[cheat].hide(from: transports[victim].own.name)

        try await meshes[honest[1]].send("hidden")
        try await until("the others have it") { await logs[honest[2]].contents == ["hidden"] }
        for log in logs { #expect(await log.disagreeing.isEmpty) }

        // the next message of anybody who has seen it shows the victim that something is missing
        try await meshes[honest[2]].send("next")
        try await until("the victim notices") { await logs[victim].disagreeing == [meshes[honest[2]].localPeer] }
        #expect(await logs[victim].contents == ["next"])
        // and the other way round
        try await meshes[victim].send("last")
        try await until("the others notice") { await logs[honest[1]].disagreeing == [meshes[victim].localPeer] }
        for mesh in meshes { await mesh.close() }
    }

    @Test func onlyTheExpectedPeersTakePart() async throws {
        let transports = InMemoryTransport.connected(count: 3)
        let identities = transports.map { _ in MeshIdentity() }
        let peers = Set(identities[..<2].map(\.id))
        // the third one is connected as well, and wants to play with them
        let meshes = zip(transports, identities).map {
            Mesh<String>(transport: $0, identity: $1, peers: peers.union([$1.id]), configuration: quick)
        }
        let logs = meshes.map { _ in Log() }
        for i in [2, 0, 1] { await logs[i].follow(meshes[i]) }
        try await meshes[0].send("hello")
        for log in logs[..<2] {
            try await until("it is there") { await log.contents == ["hello"] }
            #expect(await log.peers == peers.sorted())
            #expect(await log.disagreeing.isEmpty)
        }
        #expect(meshes[0].localPeer == identities[0].id)
        // it waits for them in vain
        #expect(await logs[2].leader == nil)
        #expect(await logs[2].contents.isEmpty)
        for mesh in meshes { await mesh.close() }
    }
}
