import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// How two devices that have just connected prove who they are, over a network that does not tell.
///
/// Each sends its public keys and a random number, and signs the number of the other. Who cannot do
/// that has only copied the keys. This does not encrypt the connection.
struct Handshake: Sendable {
    enum Failure: Error { case garbage, otherVersion, otherGroup, ourselves, wrongProof }

    private enum Message: Codable {
        case hello(version: Int, group: String, Credentials, challenge: Data)
        case proof(Data)
    }

    private static let version = 1
    private static let challengeSize = 32

    private let identity: MeshIdentity
    private let group: String
    private let challenge = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
    /// The keys that the other device says it has, and the number it has sent.
    private var other: (credentials: Credentials, challenge: Data)?

    init(identity: MeshIdentity, group: String) {
        self.identity = identity
        self.group = group
    }

    /// What both devices send first.
    func hello() throws -> Data {
        try JSONEncoder().encode(Message.hello(
            version: Self.version, group: group, identity.credentials, challenge: challenge))
    }

    enum Step: Equatable {
        case reply(Data)
        /// The other device is this peer.
        case done(PeerID)
    }

    /// Takes the next message of the other device, and throws if something is wrong with it.
    mutating func receive(_ data: Data) throws -> Step {
        guard let message = try? JSONDecoder().decode(Message.self, from: data) else { throw Failure.garbage }
        switch message {
        case .hello(let version, let group, let credentials, let challenge):
            guard version == Self.version else { throw Failure.otherVersion }
            guard group == self.group else { throw Failure.otherGroup }
            guard other == nil, credentials.isValid, challenge.count == Self.challengeSize else { throw Failure.garbage }
            guard credentials != identity.credentials else { throw Failure.ourselves }
            other = (credentials, challenge)
            let signature = try identity.sign(signedBytes(
                challenge: challenge, own: self.challenge, signer: identity.id, reader: credentials.id))
            return .reply(try JSONEncoder().encode(Message.proof(signature)))

        case .proof(let signature):
            guard let other else { throw Failure.garbage }
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: other.credentials.signingKey)
            let bytes = signedBytes(
                challenge: challenge, own: other.challenge, signer: other.credentials.id, reader: identity.id)
            guard key.isValidSignature(signature, for: bytes) else { throw Failure.wrongProof }
            return .done(other.credentials.id)
        }
    }

    /// All parts but the last have a fixed size.
    private func signedBytes(challenge: Data, own: Data, signer: PeerID, reader: PeerID) -> Data {
        Data("dandelion-mesh connection".utf8) + challenge + own + Data(signer.rawValue.utf8)
            + Data(reader.rawValue.utf8) + Data(group.utf8)
    }
}
