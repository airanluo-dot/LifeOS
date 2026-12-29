import Foundation
import CZlib

/// A single, fixed regular member. Nothing is extracted to disk and no path
/// from either header is ever used to open a file. ZIP64 is unnecessary here.
enum ExchangeZip {
    private static let name = Array("control.json".utf8)

    static func pack(_ json: Data) throws -> Data {
        let compressed = try transform(json, encode: true)
        let deflate = compressed.count < json.count
        let content = deflate ? compressed : json
        var header = Data()
        header.word(20)
        header.word(0x800)
        header.word(deflate ? 8 : 0)
        header.word(0)
        header.word(33) // 1980-01-01; avoid leaking local time or host metadata.
        header.dword(checksum(json))
        header.dword(content.count)
        header.dword(json.count)
        header.word(name.count)
        header.word(0)

        var archive = Data()
        archive.dword(0x04034b50)
        archive += header
        archive += name
        archive += content
        let directory = archive.count
        archive.dword(0x02014b50)
        archive.word(20)
        archive += header
        archive.word(0)
        archive.word(0)
        archive.word(0)
        archive.dword(0)
        archive.dword(0)
        archive += name
        let length = archive.count - directory
        archive.dword(0x06054b50)
        archive.word(0)
        archive.word(0)
        archive.word(1)
        archive.word(1)
        archive.dword(length)
        archive.dword(directory)
        archive.word(0)
        return archive
    }

    static func unpack(_ input: Data) throws -> Data {
        let bytes = Array(input)
        let start = 30 + name.count
        let end = bytes.count - 22
        let directory = end - 46 - name.count
        guard directory >= start else { throw ExchangeError.invalidArchive }
        func word(_ i: Int) -> Int { Int(bytes[i]) + (Int(bytes[i + 1]) << 8) }
        func dword(_ i: Int) -> Int { word(i) + (word(i + 2) << 16) }
        let size = dword(22)
        guard size <= ControlExchange.maximumJSONBytes else { throw ExchangeError.quota }
        let kind = word(directory + 40) & 0xf000
        guard dword(end) == 0x06054b50, dword(end + 4) == 0,
              word(end + 8) == 1, word(end + 10) == 1,
              dword(end + 12) == end - directory, dword(end + 16) == directory, word(end + 20) == 0,
              dword(directory) == 0x02014b50, dword(directory + 32) == 0,
              word(directory + 38) & 0x10 == 0, kind == 0 || kind == 0x8000,
              dword(directory + 42) == 0, bytes[(directory + 46)..<end].elementsEqual(name),
              dword(0) == 0x04034b50, word(4) <= 20, [0, 0x800].contains(word(6)),
              [0, 8].contains(word(8)), dword(18) == directory - start, word(26) == name.count, word(28) == 0,
              bytes[30..<start].elementsEqual(name),
              bytes[4..<30].elementsEqual(bytes[(directory + 6)..<(directory + 32)])
        else { throw ExchangeError.invalidArchive }
        let payload = Data(bytes[start..<directory])
        let result = word(8) == 0 ? payload : try transform(payload, encode: false, size: size)
        guard result.count == size, checksum(result) == dword(14) else { throw ExchangeError.invalidArchive }
        return result
    }

    private static func checksum(_ input: Data) -> Int {
        input.withUnsafeBytes {
            Int(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(input.count)))
        }
    }

    private static func transform(_ input: Data, encode: Bool, size: Int = 0) throws -> Data {
        var stream = z_stream()
        let length = Int32(MemoryLayout<z_stream>.size)
        let status = encode
            ? deflateInit2_(&stream, Z_BEST_SPEED, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, length)
            : inflateInit2_(&stream, -15, ZLIB_VERSION, length)
        guard status == Z_OK else { throw ExchangeError.invalidArchive }
        defer { _ = encode ? deflateEnd(&stream) : inflateEnd(&stream) }
        // A forged length cannot trigger a grow-until-success loop.
        let bound = encode ? Int(deflateBound(&stream, uLong(input.count))) : size + 1
        var output = Data(count: bound)
        let end = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(bound)
                return encode ? deflate(&stream, Z_FINISH) : inflate(&stream, Z_FINISH)
            }
        }
        guard end == Z_STREAM_END, stream.total_in == input.count, encode || stream.total_out == size
        else { throw ExchangeError.invalidArchive }
        output.count = Int(stream.total_out)
        return output
    }
}

private extension Data {
    mutating func word(_ value: Int) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func dword(_ value: Int) {
        word(value)
        word(value >> 16)
    }
}
