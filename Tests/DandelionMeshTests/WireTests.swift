import Foundation
import Testing
@testable import DandelionMesh

@Suite struct WireTests {
    @Test(arguments: [0, 1, 9, 10, 11, 1000]) func messagesSurviveBeingCut(size: Int) {
        let message = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
        let pieces = Framing.split(message, maximumSize: 11)
        #expect(pieces.allSatisfy { $0.count <= 11 })
        var assembler = Framing.Assembler()
        let results = pieces.map { assembler.add($0) }
        #expect(results.last == message)
        #expect(results.dropLast().allSatisfy { $0 == nil })
    }

    @Test func aBrokenMessageDoesNotSpoilTheNext() {
        var assembler = Framing.Assembler()
        let results = [
            Data(),
            Data([2, 9]), // the end of something unknown
            Framing.split(Data(count: 50), maximumSize: 11)[0],
            Framing.split(Data([1, 2]), maximumSize: 11)[0],
        ].map { assembler.add($0) }
        #expect(results == [nil, nil, nil, Data([1, 2])])
    }

    @Test func onlyTheAuthorCanSign() throws {
        let (alice, bob) = (MeshIdentity(), MeshIdentity())
        let roster = Roster([alice.credentials, bob.credentials])
        let message = SignedMessage(
            sender: alice.credentials.id, sequence: 3, recipient: nil, body: Data("discard".utf8))
        let signed = try roster.sign(message, with: alice)
        #expect(roster.isAuthentic(signed))
        #expect(!roster.isAuthentic(message))
        #expect(!roster.isAuthentic(try roster.sign(message, with: bob)))

        func changed(sequence: Int = 3, recipient: PeerID? = nil, body: String = "discard") -> SignedMessage {
            SignedMessage(sender: message.sender, sequence: sequence, recipient: recipient,
                          body: Data(body.utf8), signature: signed.signature)
        }
        #expect(roster.isAuthentic(changed()))
        #expect(!roster.isAuthentic(changed(sequence: 4)))
        #expect(!roster.isAuthentic(changed(recipient: bob.credentials.id)))
        #expect(!roster.isAuthentic(changed(body: "riichi")))
        var forged = changed()
        forged.history.count = 1
        #expect(!roster.isAuthentic(forged))
        // Nor does it count at another roster
        #expect(!Roster([alice.credentials, MeshIdentity().credentials]).isAuthentic(signed))
    }

    @Test func onlyTheRecipientCanOpen() throws {
        let (alice, bob, eve) = (MeshIdentity(), MeshIdentity(), MeshIdentity())
        let roster = Roster([alice, bob, eve].map(\.credentials))
        let secret = Data("key 17".utf8)
        let body = try roster.seal(secret, from: alice.credentials.id, to: bob.credentials.id)
        let message = SignedMessage(
            sender: alice.credentials.id, sequence: 0, recipient: bob.credentials.id, body: body)
        #expect(try roster.open(message, with: bob) == secret)
        #expect(throws: (any Error).self) { try roster.open(message, with: eve) }
        // Eve cannot pass it off as her own either
        let stolen = SignedMessage(sender: eve.credentials.id, sequence: 0, recipient: message.recipient, body: body)
        #expect(throws: (any Error).self) { try roster.open(stolen, with: bob) }
        let empty = SignedMessage(sender: message.sender, sequence: 0, recipient: message.recipient, body: Data())
        #expect(throws: (any Error).self) { try roster.open(empty, with: bob) }
    }
}
