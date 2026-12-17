import Compression
import Foundation

/// Random access into a pbzx Payload: searches the XZ blocks by the first CPIO entry they
/// contain, then streams only the blocks that hold the targets.
enum PBZXExtractor {
    private typealias Target = (path: String, entry: BOMIndex.Entry)
    private typealias Block = (offset: UInt64, raw: UInt64, compressed: UInt64)
    private enum Header { case incomplete, invalid, entry(name: String, dataStart: Int, size: Int) }
    private static let xzMagic = Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]), window = 3 << 20

    /// Blocks already located in one payload, so a later search starts next to its target instead of bisecting the whole payload.
    final class BlockHints: @unchecked Sendable {
        /// A block whose first CPIO header has `rank` and starts `mark` bytes into the uncompressed archive.
        struct Hint { let offset, end: UInt64; let rank: Int; let mark: Int64 }
        private let lock = NSLock()
        private var hints: [Hint] = []

        func record(_ hint: Hint) {
            lock.lock()
            defer { lock.unlock() }
            guard !hints.contains(where: { $0.offset == hint.offset }) else { return }
            hints.insert(hint, at: hints.firstIndex { $0.rank > hint.rank } ?? hints.count)
            if hints.count > 4096 { hints.remove(at: hints.count / 2) }
        }

        /// The nearest known blocks that start at or before the entry of `rank`, and after it.
        func bounds(for rank: Int) -> (below: Hint?, above: Hint?) {
            lock.lock()
            defer { lock.unlock() }
            return (hints.last { $0.rank <= rank }, hints.first { $0.rank > rank })
        }
    }

    static func extract(paths: Set<String>, from payload: any ByteReading, entries: [String: BOMIndex.Entry], totalUncompressed: Int64,
                        hints: BlockHints = BlockHints()) async throws -> [String: Data] {
        let targets = try paths.map { path -> Target in
            guard let entry = entries[path] else { throw KDKError.extractionFailed(String(localized: "\(path) is not in the bill of materials")) }
            return (path, entry)
        }.sorted { $0.entry.rank < $1.entry.rank }
        let head = try await payload.read(offset: 0, length: Int(min(12, payload.length)))
        var result: [String: Data] = [:]
        if head.starts(with: Data("070707".utf8)) {
            var cursor: UInt64 = 0
            try await walk(targets: paths, maxRank: .max, entries: entries, into: &result) {
                let count = Int(min(16 << 20, payload.length - cursor))
                defer { cursor += UInt64(count) }
                return count > 0 ? try await payload.read(offset: cursor, length: count) : nil
            }
        } else if !targets.isEmpty {
            let blockSize = try head.be(4, as: UInt64.self)
            guard head.prefix(4) == Data("pbzx".utf8), (1...(64 << 20)).contains(blockSize) else {
                throw KDKError.extractionFailed(String(localized: "the Payload is not a pbzx stream"))
            }
            var clusters: [[Target]] = []
            for target in targets {
                if let last = clusters.last?.last, target.entry.approxOffset - last.entry.approxOffset - last.entry.size <= 32 << 20 {
                    clusters[clusters.count - 1].append(target)
                } else { clusters.append([target]) }
            }
            let large = entries.values.filter { $0.size > Int64(blockSize) }
            result = try await withThrowingTaskGroup(of: [String: Data].self) { group in
                var merged: [String: Data] = [:]
                for (index, cluster) in clusters.enumerated() {
                    // At most four clusters stream at once, so memory stays bounded however many KEXTs are selected.
                    if index >= 4, let done = try await group.next() { merged.merge(done) { first, _ in first } }
                    group.addTask {
                        var found: [String: Data] = [:], offset = try await locate(cluster[0].entry, in: payload, blockSize: blockSize, large: large, entries: entries,
                                                                                   total: totalUncompressed, hints: hints)
                        var header = try await payload.read(offset: offset, length: Int(min(16, payload.length - offset)))
                        try await walk(targets: Set(cluster.map(\.path)), maxRank: cluster.map(\.entry.rank).max() ?? 0, entries: entries, into: &found) {
                            guard header.count == 16 else { return nil }
                            let raw: UInt64 = try header.be(0), compressed: UInt64 = try header.be(8)
                            guard (1...blockSize).contains(raw), (1...(blockSize + (1 << 20))).contains(compressed), inBounds(offset + 16, compressed, payload.length) else {
                                throw KDKError.extractionFailed(String(localized: "the Payload archive is damaged"))
                            }
                            // Each read also fetches the next block's header, so every block costs one request.
                            let data = try await payload.read(offset: offset + 16, length: Int(compressed + min(16, payload.length - offset - 16 - compressed)))
                            (offset, header) = (offset + 16 + compressed, data.dropFirst(Int(compressed)))
                            return try decodeBlock(data.prefix(Int(compressed)), size: Int(raw))
                        }
                        return found
                    }
                }
                for try await done in group { merged.merge(done) { first, _ in first } }
                return merged
            }
        }
        let missing = paths.subtracting(result.keys)
        guard missing.isEmpty else { throw KDKError.extractionFailed(String(localized: "\(missing.sorted().joined(separator: ", ")) was not found in the Payload")) }
        return result
    }

    /// A block whose first CPIO header ranks at or before `first`. Interpolates on the BOM's uncompressed
    /// offsets, clamped to the middle half so a bad estimate still halves the range.
    private static func locate(_ first: BOMIndex.Entry, in payload: any ByteReading, blockSize: UInt64, large: [BOMIndex.Entry],
                               entries: [String: BOMIndex.Entry], total: Int64, hints: BlockHints) async throws -> UInt64 {
        var lo = (offset: UInt64(12), mark: Int64(0)), hi = (offset: payload.length, mark: total), best: UInt64 = 12
        let known = hints.bounds(for: first.rank)
        if let below = known.below { (best, lo) = (below.offset, (below.end, below.mark)) }
        if let above = known.above, above.offset > lo.offset { hi = (above.offset, above.mark) }
        while hi.offset > lo.offset, hi.offset - lo.offset > UInt64(window) {
            try Task.checkCancellation()
            let estimate = Double(first.approxOffset - lo.mark) / Double(max(hi.mark - lo.mark, 1))
            let mid = lo.offset + UInt64(Double(hi.offset - lo.offset) * min(0.75, max(0.25, estimate)))
            guard let (block, bytes, base) = try await findBlock(from: mid, below: hi.offset, in: payload, blockSize: blockSize).map({ ($0.0, $0.1, $0.2) }) else {
                hi.offset = mid
                continue
            }
            var probe = block, hit: BOMIndex.Entry?
            for _ in 0..<3 {
                let start = probe.offset + 16, prefixLength = Int(min(probe.compressed, 131_072))
                let prefix = start >= base && start + UInt64(prefixLength) <= base + UInt64(bytes.count)
                    ? bytes.subdata(in: Int(start - base)..<Int(start - base) + prefixLength) : try await payload.read(offset: start, length: prefixLength)
                hit = firstHeader(in: [UInt8](decodePrefix(prefix, limit: 262_144)), entries: entries)?.entry
                if hit == nil, prefixLength < Int(probe.compressed) {
                    let data = try await payload.read(offset: start, length: Int(probe.compressed))
                    hit = firstHeader(in: [UInt8](try decodeBlock(data, size: Int(probe.raw))), entries: entries)?.entry
                }
                guard hit == nil, let next = try await header(at: start + probe.compressed, in: payload, blockSize: blockSize) else { break }
                probe = next
            }
            if let hit {
                hints.record(BlockHints.Hint(offset: block.offset, end: block.offset + 16 + block.compressed, rank: hit.rank, mark: hit.approxOffset))
                if hit.rank <= first.rank { (best, lo) = (block.offset, (block.offset + 16 + block.compressed, hit.approxOffset)) } else { hi = (mid, hit.approxOffset) }
            } else {
                // Inside a file larger than the probe: the BOM's large files tell which side of the target it is on.
                let guess = lo.mark + Int64(Double(hi.mark - lo.mark) * Double(mid - lo.offset) / Double(hi.offset - lo.offset))
                let file = large.filter { $0.approxOffset < hi.mark && $0.approxOffset + $0.size > lo.mark }
                    .min { abs($0.approxOffset + $0.size / 2 - guess) < abs($1.approxOffset + $1.size / 2 - guess) }
                if let file, file.approxOffset + file.size <= first.approxOffset { lo = (mid, file.approxOffset + file.size) } else { hi = (mid, file?.approxOffset ?? hi.mark) }
            }
        }
        return best
    }

    /// The first block header at or after `start`, scanning at most one block size ahead. A stored
    /// (uncompressed) block header is accepted only if the header after it is valid too.
    private static func findBlock(from start: UInt64, below limit: UInt64, in payload: any ByteReading, blockSize: UInt64) async throws -> (Block, Data, UInt64)? {
        let stored = Data((0..<16).map { UInt8(truncatingIfNeeded: blockSize >> (8 * (7 - $0 % 8))) })
        var base = start
        while base < limit, base - start <= blockSize {
            let bytes = try await payload.read(offset: base, length: Int(min(UInt64(window), payload.length - base)))
            var positions: [Int] = []
            for (pattern, shift) in [(xzMagic, -16), (stored, 0)] {
                var from = bytes.startIndex
                while let hit = bytes.range(of: pattern, in: from..<bytes.endIndex) { (positions, from) = (positions + [hit.lowerBound - bytes.startIndex + shift], hit.lowerBound + 1) }
            }
            for position in positions.sorted() where position >= 0 {
                guard let block = try await header(at: base + UInt64(position), in: payload, blockSize: blockSize, from: bytes, base: base), block.offset < limit else { continue }
                if block.raw == block.compressed, block.offset + 16 + block.compressed < payload.length,
                   try await header(at: block.offset + 16 + block.compressed, in: payload, blockSize: blockSize) == nil { continue }
                return (block, bytes, base)
            }
            base += UInt64(max(bytes.count - 32, 1))
        }
        return nil
    }

    /// A validated pbzx block header at `offset`, taken from `bytes` when it lies inside them.
    private static func header(at offset: UInt64, in payload: any ByteReading, blockSize: UInt64, from bytes: Data? = nil, base: UInt64 = 0) async throws -> Block? {
        guard offset + 16 <= payload.length else { return nil }
        let data = if let bytes, offset >= base, offset + 22 <= base + UInt64(bytes.count) { bytes.subdata(in: Int(offset - base)..<Int(offset - base) + 22) }
            else { try await payload.read(offset: offset, length: Int(min(22, payload.length - offset))) }
        guard let raw = try? data.be(0, as: UInt64.self), let compressed = try? data.be(8, as: UInt64.self), (1...blockSize).contains(raw),
              (1...blockSize).contains(compressed), raw == blockSize || offset + 16 + compressed == payload.length,
              inBounds(offset + 16, compressed, payload.length), compressed == raw || data.dropFirst(16).starts(with: xzMagic) else { return nil }
        return (offset, raw, compressed)
    }

    /// Walks odc CPIO entries across decoded chunks, keeping at most about 1 MiB plus the current target buffered.
    private static func walk(targets: Set<String>, maxRank: Int, entries: [String: BOMIndex.Entry], into result: inout [String: Data],
                             next: () async throws -> Data?) async throws {
        var buffer: [UInt8] = [], cursor = 0, skip = 0, synced = false, remaining = targets
        while !remaining.isEmpty, let chunk = try await next() {
            try Task.checkCancellation()
            guard skip < chunk.count else { skip -= chunk.count; continue }
            buffer.append(contentsOf: chunk.dropFirst(skip))
            skip = 0
            if !synced {
                guard let hit = firstHeader(in: buffer, entries: entries) else { buffer.removeFirst(max(0, buffer.count - 4200)); continue }
                (cursor, synced) = (hit.offset, true)
            }
            parsing: while case .entry(let name, let start, let size) = try parseHeader(buffer, at: cursor) {
                guard name != "TRAILER!!!" else { return }
                if remaining.contains(name) {
                    guard Int64(size) == entries[name]?.size else { throw KDKError.extractionFailed(String(localized: "\(name) has an unexpected size")) }
                    guard start + size <= buffer.count else { break parsing }
                    let data = Data(buffer[start..<(start + size)])
                    guard entries[name]?.checksum.map({ $0 == BOMIndex.posixChecksum(data) }) ?? true else {
                        throw KDKError.extractionFailed(String(localized: "\(name) does not match the checksum in the bill of materials"))
                    }
                    result[name] = data
                    remaining.remove(name)
                    if remaining.isEmpty { return }
                }
                if let rank = entries[name]?.rank, rank >= maxRank { return }
                guard start + size <= buffer.count else {
                    (skip, cursor) = (start + size - buffer.count, 0)
                    buffer.removeAll(keepingCapacity: true)
                    break parsing
                }
                cursor = start + size
            }
            if cursor > 1 << 20 { (buffer, cursor) = (Array(buffer[cursor...]), 0) }
        }
    }

    /// Parses an odc header at `i`: `.incomplete` needs more bytes; `try` variant throws on damage.
    private static func parseHeader(_ bytes: [UInt8], at i: Int) throws -> Header {
        let header = cpioHeader(bytes, at: i)
        if case .invalid = header { throw KDKError.extractionFailed(String(localized: "the Payload archive is damaged")) }
        return header
    }

    private static func cpioHeader(_ bytes: [UInt8], at i: Int) -> Header {
        guard bytes.count - i >= 76 else { return .incomplete }
        guard bytes[i..<(i + 6)].elementsEqual("070707".utf8), bytes[(i + 6)..<(i + 76)].allSatisfy({ (0x30...0x37).contains($0) }) else { return .invalid }
        func octal(_ range: Range<Int>) -> Int { bytes[(i + range.lowerBound)..<(i + range.upperBound)].reduce(0) { $0 * 8 + Int($1 - 0x30) } }
        let nameSize = octal(59..<65), size = octal(65..<76)
        guard (2...4096).contains(nameSize) else { return .invalid }
        guard bytes.count - i >= 76 + nameSize else { return .incomplete }
        guard bytes[i + 75 + nameSize] == 0 else { return .invalid }
        return .entry(name: String(decoding: bytes[(i + 76)..<(i + 75 + nameSize)], as: UTF8.self), dataStart: i + 76 + nameSize, size: size)
    }

    private static func firstHeader(in bytes: [UInt8], entries: [String: BOMIndex.Entry]) -> (offset: Int, entry: BOMIndex.Entry)? {
        var from = 0
        while let hit = bytes.withUnsafeBytes({ buffer -> Int? in
            guard let base = buffer.baseAddress, from < buffer.count, let found = memmem(base + from, buffer.count - from, "070707", 6) else { return nil }
            return base.distance(to: UnsafeRawPointer(found))
        }) {
            if case .entry(let name, _, _) = cpioHeader(bytes, at: hit), let entry = entries[name] { return (hit, entry) }
            from = hit + 1
        }
        return nil
    }

    private static func decodeBlock(_ data: Data, size: Int) throws -> Data {
        if data.starts(with: xzMagic) { return try decompress(data, capacity: size, algorithm: COMPRESSION_LZMA) }
        guard data.count == size else { throw KDKError.extractionFailed(String(localized: "the Payload archive is damaged")) }
        return data
    }

    /// Up to `limit` bytes decoded from the start of an XZ block whose tail has not been read.
    private static func decodePrefix(_ data: Data, limit: Int) -> Data {
        guard data.starts(with: xzMagic) else { return data.prefix(limit) }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else { return Data() }
        defer { compression_stream_destroy(stream) }
        var output = Data(count: limit)
        let produced = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input -> Int in
                guard let src = input.baseAddress, let dst = out.baseAddress else { return 0 }
                (stream.pointee.src_ptr, stream.pointee.src_size) = (src.assumingMemoryBound(to: UInt8.self), input.count)
                (stream.pointee.dst_ptr, stream.pointee.dst_size) = (dst.assumingMemoryBound(to: UInt8.self), limit)
                var before = (input.count + 1, limit + 1)
                while stream.pointee.dst_size > 0, stream.pointee.src_size > 0, before != (stream.pointee.src_size, stream.pointee.dst_size),
                      compression_stream_process(stream, 0) == COMPRESSION_STATUS_OK { before = (stream.pointee.src_size, stream.pointee.dst_size) }
                return limit - stream.pointee.dst_size
            }
        }
        return output.prefix(produced)
    }
}
