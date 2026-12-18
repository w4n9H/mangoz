import Foundation
import zlib

/// gzip（RFC 1952）压缩 / 解压：系统 zlib，零第三方依赖。
enum Gzip {
    static func compress(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(
            &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            throw SnapshotError.compressionFailed(code: -1)
        }
        defer { deflateEnd(&stream) }

        let capacity = 32 * 1024
        let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: capacity)
        defer { buffer.deallocate() }

        var output = Data()
        var status: Int32 = Z_OK

        func pump() -> Int {
            stream.next_out = buffer
            stream.avail_out = uInt(capacity)
            status = deflate(&stream, Z_FINISH)
            return capacity - Int(stream.avail_out)
        }

        if data.isEmpty {
            stream.next_in = nil
            stream.avail_in = 0
            repeat {
                let produced = pump()
                if produced > 0 { output.append(buffer, count: produced) }
            } while status == Z_OK
        } else {
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(data.count)
                repeat {
                    let produced = pump()
                    if produced > 0 { output.append(buffer, count: produced) }
                } while status == Z_OK
            }
        }
        guard status == Z_STREAM_END else {
            throw SnapshotError.compressionFailed(code: status)
        }
        return output
    }

    static func decompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw SnapshotError.decompressionFailed(code: -1)
        }
        defer { inflateEnd(&stream) }

        let capacity = 64 * 1024
        let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: capacity)
        defer { buffer.deallocate() }

        var output = Data()
        var status: Int32 = Z_OK
        return try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else {
                throw SnapshotError.decompressionFailed(code: -1)
            }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)
            repeat {
                stream.next_out = buffer
                stream.avail_out = uInt(capacity)
                status = inflate(&stream, Z_NO_FLUSH)
                guard status == Z_OK || status == Z_STREAM_END else {
                    throw SnapshotError.decompressionFailed(code: status)
                }
                let produced = capacity - Int(stream.avail_out)
                if produced > 0 { output.append(buffer, count: produced) }
            } while status != Z_STREAM_END
            return output
        }
    }
}
