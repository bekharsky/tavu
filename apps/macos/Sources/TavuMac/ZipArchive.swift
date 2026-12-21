import Foundation
import zlib

enum ZipError: LocalizedError {
    case invalidArchive(String)
    case unsupportedCompression(UInt16)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail): "Invalid EPUB: \(detail)"
        case .unsupportedCompression(let method): "Unsupported ZIP compression method: \(method)"
        }
    }
}

struct ZipArchiveReader {
    struct Entry {
        let name: String
        let method: UInt16
        let checksum: UInt32
        let compressedSize: Int
        let size: Int
        let localOffset: Int
        let externalAttributes: UInt32
    }
    private let data: Data
    let entries: [String: Entry]

    private static let maximumEntries = 20_000
    private static let maximumEntrySize = 256 * 1024 * 1024
    private static let maximumTotalSize = 1024 * 1024 * 1024
    private static let maximumCompressionRatio = 500

    init(data: Data) throws {
        self.data = data
        guard data.count >= 22 else { throw ZipError.invalidArchive("file is too short") }
        let lower = max(0, data.count - 65_557)
        var eocd: Int?
        var cursor = data.count - 22
        while cursor >= lower {
            if data.u32(cursor) == 0x0605_4b50 { eocd = cursor; break }
            cursor -= 1
        }
        guard let eocd else { throw ZipError.invalidArchive("central directory is missing") }
        let count = Int(data.u16(eocd + 10))
        guard count <= Self.maximumEntries else { throw ZipError.invalidArchive("too many ZIP entries") }
        let centralSize = Int(data.u32(eocd + 12))
        var offset = Int(data.u32(eocd + 16))
        guard offset >= 0, centralSize >= 0, offset + centralSize <= eocd else {
            throw ZipError.invalidArchive("invalid central directory bounds")
        }
        var parsed: [String: Entry] = [:]
        var totalSize = 0
        for _ in 0..<count {
            guard offset + 46 <= data.count, data.u32(offset) == 0x0201_4b50 else {
                throw ZipError.invalidArchive("malformed central directory")
            }
            let method = data.u16(offset + 10)
            let checksum = data.u32(offset + 16)
            let compressedSize = Int(data.u32(offset + 20))
            let size = Int(data.u32(offset + 24))
            let nameLength = Int(data.u16(offset + 28))
            let extraLength = Int(data.u16(offset + 30))
            let commentLength = Int(data.u16(offset + 32))
            let externalAttributes = data.u32(offset + 38)
            let localOffset = Int(data.u32(offset + 42))
            guard offset + 46 + nameLength <= data.count else { throw ZipError.invalidArchive("truncated entry name") }
            let nameData = data.subdata(in: offset + 46..<offset + 46 + nameLength)
            guard let name = String(data: nameData, encoding: .utf8), Self.safe(name) else {
                throw ZipError.invalidArchive("unsafe entry path")
            }
            guard parsed[name] == nil else { throw ZipError.invalidArchive("duplicate ZIP entry: \(name)") }
            guard size <= Self.maximumEntrySize else { throw ZipError.invalidArchive("ZIP entry is too large: \(name)") }
            totalSize += size
            guard totalSize <= Self.maximumTotalSize else { throw ZipError.invalidArchive("expanded EPUB is too large") }
            if compressedSize == 0 {
                guard size == 0 else { throw ZipError.invalidArchive("invalid compressed size: \(name)") }
            } else if size / max(1, compressedSize) > Self.maximumCompressionRatio {
                throw ZipError.invalidArchive("suspicious compression ratio: \(name)")
            }
            parsed[name] = Entry(
                name: name, method: method, checksum: checksum,
                compressedSize: compressedSize, size: size, localOffset: localOffset,
                externalAttributes: externalAttributes
            )
            offset += 46 + nameLength + extraLength + commentLength
        }
        entries = parsed
    }

    func read(_ name: String) throws -> Data {
        guard let entry = entries[name] else { throw ZipError.invalidArchive("missing \(name)") }
        let offset = entry.localOffset
        guard offset + 30 <= data.count, data.u32(offset) == 0x0403_4b50 else {
            throw ZipError.invalidArchive("malformed local header")
        }
        let start = offset + 30 + Int(data.u16(offset + 26)) + Int(data.u16(offset + 28))
        guard start >= 0, start + entry.compressedSize <= data.count else { throw ZipError.invalidArchive("truncated entry data") }
        let compressed = data.subdata(in: start..<start + entry.compressedSize)
        let result: Data
        switch entry.method {
        case 0: result = compressed
        case 8: result = try inflateRaw(compressed, expectedSize: entry.size)
        default: throw ZipError.unsupportedCompression(entry.method)
        }
        guard result.count == entry.size else { throw ZipError.invalidArchive("entry size mismatch: \(name)") }
        let actualCRC = result.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(result.count))
        }
        guard UInt32(actualCRC) == entry.checksum else { throw ZipError.invalidArchive("entry checksum mismatch: \(name)") }
        return result
    }

    private static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && !path.split(separator: "/").contains("..")
    }
}

struct ZipArchiveWriter {
    struct File { let name: String; let data: Data }

    static func makeEPUB(files: [File]) -> Data {
        let sorted = files.sorted { lhs, rhs in
            lhs.name == "mimetype" || (rhs.name != "mimetype" && lhs.name < rhs.name)
        }
        var output = Data()
        var central = Data()
        for file in sorted {
            let name = Data(file.name.utf8)
            let offset = UInt32(output.count)
            let compressed = file.name == "mimetype" ? nil : deflateRaw(file.data)
            let useCompression = compressed.map { $0.count < file.data.count } ?? false
            let payload = useCompression ? compressed! : file.data
            let method = UInt16(useCompression ? 8 : 0)
            let checksum = file.data.withUnsafeBytes { raw in
                crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(file.data.count))
            }
            output.appendLE(UInt32(0x0403_4b50)); output.appendLE(UInt16(20)); output.appendLE(UInt16(0x0800))
            output.appendLE(method); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt32(checksum))
            output.appendLE(UInt32(payload.count)); output.appendLE(UInt32(file.data.count)); output.appendLE(UInt16(name.count)); output.appendLE(UInt16(0))
            output.append(name); output.append(payload)

            central.appendLE(UInt32(0x0201_4b50)); central.appendLE(UInt16(0x0314)); central.appendLE(UInt16(20)); central.appendLE(UInt16(0x0800))
            central.appendLE(method); central.appendLE(UInt16(0)); central.appendLE(UInt16(0)); central.appendLE(UInt32(checksum))
            central.appendLE(UInt32(payload.count)); central.appendLE(UInt32(file.data.count)); central.appendLE(UInt16(name.count)); central.appendLE(UInt16(0)); central.appendLE(UInt16(0))
            central.appendLE(UInt16(0)); central.appendLE(UInt16(0)); central.appendLE(UInt32(0o100644) << 16); central.appendLE(offset); central.append(name)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        output.appendLE(UInt32(0x0605_4b50)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0))
        output.appendLE(UInt16(sorted.count)); output.appendLE(UInt16(sorted.count)); output.appendLE(UInt32(central.count)); output.appendLE(centralOffset); output.appendLE(UInt16(0))
        return output
    }
}

private func deflateRaw(_ input: Data) -> Data? {
    guard !input.isEmpty else { return nil }
    var output = Data(count: Int(compressBound(uLong(input.count))))
    let outputCapacity = output.count
    var stream = z_stream()
    let status: Int32 = input.withUnsafeBytes { source in
        output.withUnsafeMutableBytes { destination in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
            stream.avail_out = uInt(outputCapacity)
            guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                return Z_STREAM_ERROR
            }
            defer { deflateEnd(&stream) }
            return deflate(&stream, Z_FINISH)
        }
    }
    guard status == Z_STREAM_END else { return nil }
    output.count = Int(stream.total_out)
    return output
}

private func inflateRaw(_ input: Data, expectedSize: Int) throws -> Data {
    var output = Data(count: max(expectedSize, 1))
    let outputCapacity = output.count
    var stream = z_stream()
    let status: Int32 = input.withUnsafeBytes { source in
        output.withUnsafeMutableBytes { destination in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
            stream.avail_out = uInt(outputCapacity)
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return Z_STREAM_ERROR }
            defer { inflateEnd(&stream) }
            return inflate(&stream, Z_FINISH)
        }
    }
    guard status == Z_STREAM_END else { throw ZipError.invalidArchive("entry could not be decompressed") }
    output.count = Int(stream.total_out)
    return output
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }
    func u32(_ offset: Int) -> UInt32 {
        UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
