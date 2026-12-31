import Foundation
import zlib

/// A server's WebSocket messages as bytes, for a script (`TestSSHServer.Socket.script`).
enum Wire {
    static func frame(_ opcode: UInt8, _ payload: Data, fin: Bool = true, rsv1: Bool = false) -> Data {
        var out = Data([(fin ? 0x80 : 0) | (rsv1 ? 0x40 : 0) | opcode])
        switch payload.count {
        case ..<126: out.append(UInt8(payload.count))
        case ..<65_536: out.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        default: out.append(127); out.append(contentsOf: withUnsafeBytes(of: UInt64(payload.count).bigEndian, Array.init))
        }
        return out + payload
    }

    /// The pong to a socket's ping of this number.
    static func pong(_ number: UInt64) -> Data { frame(0xA, withUnsafeBytes(of: number.bigEndian) { Data($0) }) }

    /// A message's payload as permessage-deflate sends it (RFC 7692 §7.2.1). `final`: in a block
    /// that says it is the last, which a sender may use too (§7.2.3.4).
    static func deflated(_ message: Data, final: Bool = false) -> Data {
        var z = z_stream()
        return withUnsafeMutablePointer(to: &z) { z in
            deflateInit2_(z, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            defer { deflateEnd(z) }
            var input = [UInt8](message), out = [UInt8](repeating: 0, count: message.count + message.count / 100 + 64)
            let count = input.withUnsafeMutableBufferPointer { i in
                out.withUnsafeMutableBufferPointer { o in
                    (z.pointee.next_in, z.pointee.avail_in) = (i.baseAddress, UInt32(i.count))
                    (z.pointee.next_out, z.pointee.avail_out) = (o.baseAddress, UInt32(o.count))
                    _ = deflate(z, final ? Z_FINISH : Z_SYNC_FLUSH)
                    return o.count - Int(z.pointee.avail_out)
                }
            }
            return final ? Data(out[..<count]) + [0] : Data(out[..<(count - 4)])
        }
    }
}
