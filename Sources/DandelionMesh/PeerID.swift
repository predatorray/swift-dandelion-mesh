/// Identifies a peer of a match, in the same way on every device.
///
/// It is the fingerprint of the peer's public keys, so nobody can take the ID of someone else.
public struct PeerID: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (a: PeerID, b: PeerID) -> Bool { a.rawValue < b.rawValue }

    public var description: String { String(rawValue.prefix(8)) }
}
