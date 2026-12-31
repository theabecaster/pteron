import Foundation
import zlib

/// A message that the computer compressed (permessage-deflate, RFC 7692 §7.2.2), as it was before.
/// Every message stands alone, so nothing is kept from one to the next.
enum Inflate {
    /// `limit`: what the message may become, in bytes. No more than that is ever made of it.
    /// Throws `SSHFailure`'s errors for a message that is too long, damaged or cut.
    static func message(_ packed: Data, limit: Int) throws -> Data {
        var stream = z_stream()
        // zlib wants the stream at one address from its first call to its last.
        return try withUnsafeMutablePointer(to: &stream) { z in
            guard inflateInit2_(z, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw SSHFailure.protocolBroken("compressed message") }
            defer { inflateEnd(z) }
            return try packed.withUnsafeBytes { bytes in
                z.pointee.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: Bytef.self).baseAddress)
                z.pointee.avail_in = UInt32(bytes.count)
                return try run(z, room: min(max(packed.count * 4, 1024), limit + 1), limit: limit)
            }
        }
    }

    /// `room`: how large the result is taken to be at first. One byte over the limit at most, which
    /// tells a message that is too long from one that just fits.
    private static func run(_ z: UnsafeMutablePointer<z_stream>, room: Int, limit: Int) throws -> Data {
        var room = room, made = 0
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: room, alignment: 1)
        func grow() {
            let more = UnsafeMutableRawPointer.allocate(byteCount: min(room * 2, limit + 1), alignment: 1)
            more.copyMemory(from: buffer, byteCount: made)
            buffer.deallocate()
            buffer = more
            room = min(room * 2, limit + 1)
        }
        defer { buffer.deallocate() }
        while true {
            if made == room {
                guard room <= limit else { throw SSHFailure.messageTooLong }
                grow()
            }
            z.pointee.next_out = (buffer + made).assumingMemoryBound(to: Bytef.self)
            z.pointee.avail_out = UInt32(room - made)
            let status = inflate(z, Z_NO_FLUSH)
            made = room - Int(z.pointee.avail_out)
            switch status {
            case Z_STREAM_END:
                // The sender's last block. More may follow it, and at least one empty block does.
                inflateReset(z)
            case Z_OK where z.pointee.avail_out == 0:
                continue
            case Z_OK, Z_BUF_ERROR:
                // All was read. A whole message ends in an empty stored block whose four length
                // bytes the sender left out, so zlib now waits for exactly these. Anywhere else
                // the message was cut.
                guard z.pointee.avail_in == 0, inflateSyncPoint(z) == 1 else { throw SSHFailure.protocolBroken("compressed message") }
                return Data(bytes: buffer, count: made)
            default:
                throw SSHFailure.protocolBroken("compressed message")
            }
        }
    }
}
