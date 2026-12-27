#if canImport(Network)
import Foundation
import Network
import Testing
@testable import DandelionMesh

/// Several devices on one Mac, which really find each other with Bonjour.
@Suite(.serialized, .timeLimit(.minutes(2))) struct LocalNetworkTests {
    /// Another one for each test, so that nobody meets the devices of the last one.
    private let serviceType = "_dm\(UInt32.random(in: 0..<1_000_000))._tcp"

    private func transport(_ identity: MeshIdentity, group: String = "room") -> LocalNetworkTransport {
        LocalNetworkTransport(serviceType: serviceType, identity: identity, group: group)
    }

    /// Waits for an event, and skips the others.
    private func wait(for what: Comment, in events: inout AsyncStream<TransportEvent>.Iterator,
                      _ isIt: (TransportEvent) -> Bool) async throws {
        while let event = await events.next() {
            if case .failed(let error) = event { Issue.record("\(what): \(error)") }
            if isIt(event) { return }
        }
        Issue.record("the transport was closed before \(what)")
        throw CancellationError()
    }

    @Test func aMeshOverTheLocalNetwork() async throws {
        let identities = (0..<3).map { _ in MeshIdentity() }
        let peers = Set(identities.map(\.id))
        let outsider = transport(MeshIdentity(), group: "another room")
        defer { outsider.close() }
        let meshes = identities.map { Mesh<String>(transport: transport($0), identity: $0, peers: peers) }
        for mesh in meshes { await mesh.start() }
        let big = String(repeating: "牌", count: 50_000)
        try await meshes[0].send("hello")
        try await meshes[0].send(big)
        for mesh in meshes {
            var contents: [String] = []
            for await event in mesh.events {
                switch event {
                case .ready(let all): #expect(all == peers.sorted())
                case .message(let message):
                    #expect(message.sender == identities[0].id)
                    contents.append(message.content)
                case .disagreement, .failed: Issue.record("unexpected \(event)")
                default: break
                }
                if contents.count == 2 { break }
            }
            #expect(contents == ["hello", big])
        }
        for mesh in meshes { await mesh.close() }
    }

    @Test func aDeviceCanComeBack() async throws {
        let (alice, bob) = (MeshIdentity(), MeshIdentity())
        let a = transport(alice)
        var b = transport(bob)
        var events = a.events.makeAsyncIterator()
        for _ in 0..<2 {
            try await wait(for: "the connection", in: &events) {
                if case .connected(bob.id.rawValue) = $0 { true } else { false }
            }
            // nobody searches any longer than needed
            a.setSearching(false)
            var others = b.events.makeAsyncIterator()
            try await wait(for: "the connection back", in: &others) {
                if case .connected(alice.id.rawValue) = $0 { true } else { false }
            }
            try b.send(Data("hi".utf8), to: alice.id.rawValue)
            try await wait(for: "the message", in: &events) {
                if case .received(Data("hi".utf8), bob.id.rawValue) = $0 { true } else { false }
            }
            b.close()
            try await wait(for: "the loss", in: &events) {
                if case .disconnected(bob.id.rawValue) = $0 { true } else { false }
            }
            a.setSearching(true)
            b = transport(bob)
        }
        a.close()
        b.close()
    }

    @Test func roomsAreListed() async throws {
        let identity = MeshIdentity()
        let host = LocalNetworkTransport(
            serviceType: serviceType, identity: identity, group: "abc", attributes: ["host": "Åsa 浪人"])
        var expected = ["host": "Åsa 浪人"]
        for await result in LocalNetworkTransport.nearbyPeers(serviceType: serviceType) {
            guard let peer = try result.get().first else {
                // gone at the end
                if expected.isEmpty { break }
                continue
            }
            #expect(peer.id == identity.id && peer.group == "abc")
            guard peer.attributes == expected else { continue }
            if expected["free"] == nil {
                expected = ["host": "Åsa 浪人", "free": "2"]
                host.setAttributes(expected)
            } else {
                expected = [:]
                host.close()
            }
        }
        #expect(expected.isEmpty)
    }
}
#endif
