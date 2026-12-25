import Foundation

/// Cuts messages into pieces that the transport can send. The first byte of a piece says whether it
/// is the first and whether it is the last one of its message.
enum Framing {
    private static let first: UInt8 = 1
    private static let last: UInt8 = 2

    static func split(_ message: Data, maximumSize: Int) -> [Data] {
        let size = max(maximumSize - 1, 1)
        let starts = Array(stride(from: 0, to: max(message.count, 1), by: size))
        return starts.map { start in
            var flags: UInt8 = 0
            if start == 0 { flags |= first }
            if start == starts.last { flags |= last }
            return Data([flags]) + message.dropFirst(start).prefix(size)
        }
    }

    /// Puts the pieces from one peer together again.
    struct Assembler {
        /// Far more than a match needs. Without a limit a peer could fill our memory.
        static let limit = 16 << 20
        private var buffer: Data?

        /// Returns the message when the last piece of it is there.
        mutating func add(_ piece: Data) -> Data? {
            guard let flags = piece.first else { return nil }
            if flags & first != 0 { buffer = Data() }
            guard buffer != nil else { return nil }
            buffer!.append(piece.dropFirst())
            if buffer!.count > Assembler.limit {
                buffer = nil
                return nil
            }
            guard flags & last != 0 else { return nil }
            defer { buffer = nil }
            return buffer
        }
    }
}
