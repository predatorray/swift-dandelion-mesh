import Foundation
import Testing
@testable import DandelionMesh

@Suite struct HandshakeTests {
    /// What comes out when two devices talk to each other.
    private func meet(_ a: inout Handshake, _ b: inout Handshake) throws -> (PeerID?, PeerID?) {
        let (helloA, helloB) = (try a.hello(), try b.hello())
        guard case .reply(let proofA) = try a.receive(helloB), case .reply(let proofB) = try b.receive(helloA),
              case .done(let seenByA) = try a.receive(proofB), case .done(let seenByB) = try b.receive(proofA)
        else { return (nil, nil) }
        return (seenByA, seenByB)
    }

    @Test func bothLearnWhoTheOtherIs() throws {
        let (alice, bob) = (MeshIdentity(), MeshIdentity())
        var (a, b) = (Handshake(identity: alice, group: "room"), Handshake(identity: bob, group: "room"))
        #expect(try meet(&a, &b) == (bob.id, alice.id))
    }

    @Test func otherGroupsAreTurnedAway() throws {
        var (a, b) = (Handshake(identity: MeshIdentity(), group: "room"), Handshake(identity: MeshIdentity(), group: "roof"))
        #expect(throws: Handshake.Failure.otherGroup) { try meet(&a, &b) }
    }

    @Test func nobodyCanPassForSomebodyElse() throws {
        let (alice, bob, eve) = (MeshIdentity(), MeshIdentity(), MeshIdentity())
        // Eve has met Bob before, and repeats what he said then
        var (old, bobs) = (Handshake(identity: eve, group: "room"), Handshake(identity: bob, group: "room"))
        let hello = try bobs.hello()
        guard case .reply(let proof) = try bobs.receive(try old.hello()) else { return #expect(Bool(false)) }
        var a = Handshake(identity: alice, group: "room")
        _ = try a.receive(hello)
        #expect(throws: Handshake.Failure.wrongProof) { try a.receive(proof) }

        // or signs with her own keys
        var eves = Handshake(identity: eve, group: "room")
        guard case .reply(let own) = try eves.receive(try a.hello()) else { return #expect(Bool(false)) }
        #expect(throws: Handshake.Failure.wrongProof) { try a.receive(own) }
    }

    @Test func anEchoIsNoPeer() throws {
        var a = Handshake(identity: MeshIdentity(), group: "room")
        #expect(throws: Handshake.Failure.ourselves) { try a.receive(try a.hello()) }
    }

    @Test func garbageIsRefused() throws {
        let identity = MeshIdentity()
        for data in [Data(), Data("{}".utf8), Data(#"{"proof":{"_0":"AAAA"}}"#.utf8)] {
            var a = Handshake(identity: identity, group: "room")
            #expect(throws: Handshake.Failure.garbage) { try a.receive(data) }
        }
        // two greetings would let the other device change its mind
        var (a, b) = (Handshake(identity: identity, group: "room"), Handshake(identity: MeshIdentity(), group: "room"))
        _ = try a.receive(try b.hello())
        b = Handshake(identity: MeshIdentity(), group: "room")
        #expect(throws: Handshake.Failure.garbage) { try a.receive(try b.hello()) }
    }
}
