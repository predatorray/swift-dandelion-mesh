import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The public keys of a peer.
struct Credentials: Codable, Hashable, Sendable {
    let signingKey: Data
    let agreementKey: Data

    var id: PeerID {
        PeerID(rawValue: SHA256.hash(data: signingKey + agreementKey).map { String(format: "%02x", $0) }.joined())
    }

    var isValid: Bool {
        (try? Curve25519.Signing.PublicKey(rawRepresentation: signingKey)) != nil
            && (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: agreementKey)) != nil
    }
}

/// The secret keys of the local peer, made for one match.
struct Identity: Sendable {
    private let signing = Curve25519.Signing.PrivateKey()
    private let agreement = Curve25519.KeyAgreement.PrivateKey()

    var credentials: Credentials {
        Credentials(
            signingKey: signing.publicKey.rawRepresentation, agreementKey: agreement.publicKey.rawRepresentation)
    }

    func sign(_ data: Data) throws -> Data {
        try signing.signature(for: data)
    }

    func open(_ box: Data, context: Data) throws -> Data {
        var recipient = try HPKE.Recipient(
            privateKey: agreement, ciphersuite: .match, info: context,
            encapsulatedKey: box.prefix(Roster.encapsulatedKeySize))
        return try recipient.open(box.dropFirst(Roster.encapsulatedKeySize))
    }
}

extension HPKE.Ciphersuite {
    fileprivate static let match = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
}

/// A message of a peer as it stands in the log. Everybody can check who wrote it, so the leader
/// cannot make up messages of others or change them.
struct SignedMessage: Codable, Sendable {
    let sender: PeerID
    /// Counts the messages of the sender from 0, so that each is delivered once and in order.
    let sequence: Int
    /// `nil` if the message is for everybody. Otherwise only this peer can read the body.
    let recipient: PeerID?
    let body: Data
    var signature = Data()
}

/// The peers of a match and their public keys.
struct Roster: Sendable {
    fileprivate static let encapsulatedKeySize = 32

    let peers: [PeerID]
    private let credentials: [PeerID: Credentials]
    /// Everything signed or encrypted is tied to this, so it means nothing among other peers.
    private let fingerprint: Data

    init(_ credentials: [Credentials]) {
        self.credentials = Dictionary(credentials.map { ($0.id, $0) }) { first, _ in first }
        peers = self.credentials.keys.sorted()
        fingerprint = Data(SHA256.hash(data: Data(peers.map(\.rawValue).joined().utf8)))
    }

    func contains(_ peer: PeerID) -> Bool { credentials[peer] != nil }

    /// Encrypts something that only `recipient` can read.
    func seal(_ data: Data, from sender: PeerID, to recipient: PeerID) throws -> Data {
        guard let keys = credentials[recipient] else { throw MeshError.unknownPeer }
        var hpke = try HPKE.Sender(
            recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: keys.agreementKey),
            ciphersuite: .match, info: context(sender: sender))
        let ciphertext = try hpke.seal(data)
        return hpke.encapsulatedKey + ciphertext
    }

    func open(_ message: SignedMessage, with identity: Identity) throws -> Data {
        try identity.open(message.body, context: context(sender: message.sender))
    }

    func sign(_ message: SignedMessage, with identity: Identity) throws -> SignedMessage {
        var signed = message
        signed.signature = try identity.sign(signedBytes(of: message))
        return signed
    }

    func isAuthentic(_ message: SignedMessage) -> Bool {
        guard message.recipient.map(contains) ?? true, let keys = credentials[message.sender],
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keys.signingKey) else { return false }
        return key.isValidSignature(message.signature, for: signedBytes(of: message))
    }

    private func context(sender: PeerID) -> Data {
        Data("dandelion-mesh private".utf8) + fingerprint + Data(sender.rawValue.utf8)
    }

    /// All parts but the last have a fixed size, so two different messages never give the same bytes.
    private func signedBytes(of message: SignedMessage) -> Data {
        var bytes = Data("dandelion-mesh message".utf8) + fingerprint + Data(message.sender.rawValue.utf8)
        withUnsafeBytes(of: UInt64(bitPattern: Int64(message.sequence)).bigEndian) { bytes.append(contentsOf: $0) }
        let recipient = message.recipient?.rawValue ?? String(repeating: "-", count: 64)
        return bytes + Data(recipient.utf8) + message.body
    }
}
