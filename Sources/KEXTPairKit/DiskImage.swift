import Compression
import Foundation

/// The HFS partition of a UDIF disk image, decoded chunk by chunk on demand.
actor UDIFImage: ByteReading {
    private struct Chunk { let type: UInt32; let start, length, sourceOffset, sourceLength: UInt64 }
    nonisolated let length: UInt64
    private let source: any ByteReading
    private let chunks: [Chunk]
    private var cache: [Int: Data] = [:], cacheOrder: [Int] = []

    private init(source: any ByteReading, chunks: [Chunk]) {
        (self.source, self.chunks, length) = (source, chunks, chunks.map { $0.start + $0.length }.max() ?? 0)
    }

    /// Zero-filled and ignored chunks carry no data in the image.
    private static func holdsData(_ type: UInt32) -> Bool { type != 0 && type != 2 }

    static func open(_ source: any ByteReading) async throws -> any ByteReading {
        guard source.length >= 1536, source.length <= maximumSourceLength else { throw damaged() }
        let trailer = try await source.read(offset: source.length - 512, length: 512)
        guard trailer.prefix(4) == Data("koly".utf8) else {
            guard ["H+", "HX"].map({ Data($0.utf8) }).contains(try await source.read(offset: 1024, length: 2)) else {
                throw damaged(String(localized: "it is not a UDIF or HFS+ image"))
            }
            return source
        }
        let forkOffset: UInt64 = try trailer.be(24), xmlOffset: UInt64 = try trailer.be(216), xmlLength: UInt64 = try trailer.be(224)
        guard (1...(16 << 20)).contains(xmlLength), inBounds(xmlOffset, xmlLength, source.length), forkOffset <= source.length else { throw damaged() }
        let plist = try PropertyListSerialization.propertyList(from: try await source.read(offset: xmlOffset, length: Int(xmlLength)), format: nil) as? [String: Any]
        let blkx = ((plist?["resource-fork"] as? [String: Any])?["blkx"] as? [[String: Any]] ?? []).compactMap { entry in
            (entry["Data"] as? Data).map { (name: entry["Name"] as? String ?? "", data: $0) }
        }
        guard let mish = (blkx.first { $0.name.contains("HFS") } ?? blkx.max { $0.data.count < $1.data.count })?.data,
              mish.count >= 204, mish.prefix(4) == Data("mish".utf8) else { throw damaged(String(localized: "the image has no HFS+ volume")) }
        let base = forkOffset + min(try mish.be(24, as: UInt64.self), source.length), count = Int(try mish.be(200, as: UInt32.self))
        guard count <= (mish.count - 204) / 40 else { throw damaged() }
        var chunks: [Chunk] = []
        for e in stride(from: 204, to: 204 + count * 40, by: 40) {
            let type: UInt32 = try mish.be(e), sector: UInt64 = try mish.be(e + 8), sectors: UInt64 = try mish.be(e + 16)
            let offset: UInt64 = try mish.be(e + 24), length: UInt64 = try mish.be(e + 32)
            guard type != 0xFFFF_FFFF, type != 0x7FFF_FFFE, sectors > 0 else { continue }
            guard sector < 1 << 40, sectors < 1 << 40 else { throw damaged() }
            guard holdsData(type) else {
                // The offset and length of a zero-filled chunk are meaningless and are never used.
                chunks.append(Chunk(type: type, start: sector * 512, length: sectors * 512, sourceOffset: 0, sourceLength: 0))
                continue
            }
            guard sectors <= 1 << 17, length <= 64 << 20, offset <= source.length, inBounds(try checkedSum(base, offset), length, source.length) else { throw damaged() }
            chunks.append(Chunk(type: type, start: sector * 512, length: sectors * 512, sourceOffset: base + offset, sourceLength: length))
        }
        chunks.sort { $0.start < $1.start }
        guard !chunks.isEmpty, zip(chunks, chunks.dropFirst()).allSatisfy({ $0.start + $0.length <= $1.start }) else { throw damaged() }
        return UDIFImage(source: source, chunks: chunks)
    }

    /// Adjacent compressed chunks are fetched with one source read of up to 16 MiB.
    func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        let end = offset + UInt64(count)
        var lo = 0, hi = chunks.count
        while lo < hi { let mid = (lo + hi) / 2; if chunks[mid].start + chunks[mid].length <= offset { lo = mid + 1 } else { hi = mid } }
        let needed = chunks[lo...].prefix { $0.start < end }.indices.filter { Self.holdsData(chunks[$0].type) }
        var decoded = needed.reduce(into: [Int: Data]()) { $0[$1] = cache[$1] }, pending = needed.filter { decoded[$0] == nil }[...]
        while let first = pending.first.map({ chunks[$0] }) {
            var group = [pending.removeFirst()]
            while let next = pending.first, chunks[next].sourceOffset == chunks[group.last ?? next].sourceOffset + chunks[group.last ?? next].sourceLength,
                  chunks[next].sourceOffset + chunks[next].sourceLength - first.sourceOffset <= 16 << 20 { group.append(pending.removeFirst()) }
            let last = chunks[group.last ?? 0], span = try await source.read(offset: first.sourceOffset, length: Int(last.sourceOffset + last.sourceLength - first.sourceOffset))
            for index in group {
                try Task.checkCancellation()
                let chunk = chunks[index], at = Int(chunk.sourceOffset - first.sourceOffset), data = span.subdata(in: at..<(at + Int(chunk.sourceLength)))
                let value = switch chunk.type {
                case 1 where data.count >= Int(chunk.length): data.prefix(Int(chunk.length))
                case 0x8000_0005: try decompress(data, capacity: Int(chunk.length), algorithm: COMPRESSION_ZLIB, skip: 2)
                case 0x8000_0006: try decompress(data, capacity: Int(chunk.length), algorithm: nil)
                case 0x8000_0007: try decompress(data, capacity: Int(chunk.length), algorithm: COMPRESSION_LZFSE)
                case 0x8000_0008: try decompress(data, capacity: Int(chunk.length), algorithm: COMPRESSION_LZMA)
                default: throw damaged(String(localized: "unsupported chunk type \(String(format: "0x%08X", chunk.type))"))
                }
                (decoded[index], cache[index]) = (value, value)
                cacheOrder.append(index)
                if cacheOrder.count > 32 { cache.removeValue(forKey: cacheOrder.removeFirst()) }
            }
        }
        var output = Data(count: count)
        for (index, data) in decoded {
            let chunk = chunks[index], from = max(offset, chunk.start), to = min(end, chunk.start + chunk.length)
            output.replaceSubrange(Int(from - offset)..<Int(to - offset), with: data[Int(from - chunk.start)..<Int(to - chunk.start)])
        }
        return output
    }
}

/// One HFS+ fork, read through its extents.
struct ForkReader: ByteReading {
    let volume: any ByteReading
    let blockSize, length: UInt64
    let extents: [(start: UInt64, count: UInt64)]

    /// Bytes the extents cover, or nil when the extents of a damaged volume add up past 2^64.
    var coveredBytes: UInt64? {
        try? extents.reduce(UInt64(0)) { try checkedSum($0, try checkedProduct($1.count, blockSize)) }
    }

    func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        var output = Data(capacity: count), position = offset, remaining = UInt64(count), fileBase: UInt64 = 0
        for extent in extents where remaining > 0 {
            let size = try checkedProduct(extent.count, blockSize), extentEnd = try checkedSum(fileBase, size)
            if position < extentEnd {
                let take = min(remaining, extentEnd - position)
                let start = try checkedSum(try checkedProduct(extent.start, blockSize), position - fileBase)
                output.append(try await volume.read(offset: start, length: Int(take)))
                (position, remaining) = (position + take, remaining - take)
            }
            fileBase = extentEnd
        }
        guard remaining == 0 else { throw damaged() }
        return output
    }
}

enum HFSPackageLocator {
    static func locate(in volume: any ByteReading) async throws -> ForkReader {
        let header = try await volume.read(offset: 1024, length: 512), blockSize = UInt64(try header.be(40, as: UInt32.self))
        guard [0x482B, 0x4858].contains(try header.be(0, as: UInt16.self)) else { throw damaged(String(localized: "the image has no HFS+ volume")) }
        guard (512...(1 << 20)).contains(blockSize), blockSize & (blockSize - 1) == 0 else { throw damaged() }
        func extents(_ data: Data, at offset: Int) throws -> [(start: UInt64, count: UInt64)] {
            try stride(from: offset, to: offset + 64, by: 8).map { (UInt64(try data.be($0, as: UInt32.self)), UInt64(try data.be($0 + 4, as: UInt32.self))) }.filter {
                guard $0.1 == 0 || inBounds($0.0 * blockSize, $0.1 * blockSize, volume.length) else { throw damaged() }
                return $0.1 > 0
            }
        }
        func fork(_ data: Data, at offset: Int, more: [(start: UInt64, count: UInt64)] = []) throws -> ForkReader {
            let length: UInt64 = try data.be(offset)
            guard length <= maximumSourceLength else { throw damaged() }
            return ForkReader(volume: volume, blockSize: blockSize, length: length, extents: try extents(data, at: offset + 16) + more)
        }
        var packages: [(name: String, fileID: UInt32, node: Data, value: Int)] = []
        try await walkLeaves(try fork(header, at: 272)) { node, record in
            let keyLength = Int(try node.be(record, as: UInt16.self)), nameLength = Int(try node.be(record + 6, as: UInt16.self))
            let name = String(decoding: try (0..<nameLength).map { try node.be(record + 8 + $0 * 2, as: UInt16.self) }, as: UTF16.self)
            let value = (record + 2 + keyLength + 1) & ~1
            guard try node.be(value, as: UInt16.self) == 2, name.lowercased().hasSuffix(".pkg") else { return }
            packages.append((name, try node.be(value + 8), node, value + 88))
        }
        guard let package = packages.first(where: { $0.name.lowercased().contains("kerneldebugkit") }) ?? packages.first else { throw KDKError.packageNotFound }
        var reader = try fork(package.node, at: package.value)
        if (reader.coveredBytes ?? .max) < reader.length {
            var overflow: [(UInt32, [(start: UInt64, count: UInt64)])] = []
            try await walkLeaves(try fork(header, at: 192)) { node, record in
                guard try node.be(record, as: UInt16.self) == 10, try node.be(record + 2, as: UInt8.self) == 0,
                      try node.be(record + 4, as: UInt32.self) == package.fileID else { return }
                overflow.append((try node.be(record + 8), try extents(node, at: record + 12)))
            }
            reader = try fork(package.node, at: package.value, more: overflow.sorted { $0.0 < $1.0 }.flatMap(\.1))
        }
        guard let covered = reader.coveredBytes, covered >= reader.length else { throw damaged() }
        return reader
    }

    private static func walkLeaves(_ tree: ForkReader, _ visit: (Data, Int) throws -> Void) async throws {
        guard tree.length >= 512 else { return }
        let head = try await tree.read(offset: 0, length: 512), nodeSize = Int(try head.be(32, as: UInt16.self))
        guard (512...32768).contains(nodeSize), nodeSize & (nodeSize - 1) == 0 else { throw damaged() }
        var node = UInt64(try head.be(24, as: UInt32.self)), visited = 0
        while node != 0 {
            visited += 1
            try Task.checkCancellation()
            let data = try await tree.read(offset: node * UInt64(nodeSize), length: nodeSize)
            guard visited <= 16384, try data.be(8, as: Int8.self) == -1 else { throw damaged() }
            for index in 0..<Int(try data.be(10, as: UInt16.self)) {
                let record = Int(try data.be(nodeSize - 2 * (index + 1), as: UInt16.self))
                guard record >= 14, record < nodeSize else { throw damaged() }
                try visit(data, record)
            }
            node = UInt64(try data.be(0, as: UInt32.self))
        }
    }
}
