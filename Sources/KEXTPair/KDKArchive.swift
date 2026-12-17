import Compression
import CryptoKit
import Foundation
import KEXTPairCore
import Security

/// Random access to a local or remote KDK without mounting, copying or installing it.
protocol ByteReading: Sendable {
    var length: UInt64 { get }
    func read(offset: UInt64, length: Int) async throws -> Data
}

private func inBounds(_ offset: UInt64, _ count: UInt64, _ limit: UInt64) -> Bool { offset <= limit && count <= limit - offset }
private func damaged(_ reason: String = String(localized: "a structure is invalid")) -> KDKError { .malformedDiskImage(reason) }

extension Data {
    /// Big-endian integer at `offset`; throws instead of trapping on short input.
    func be<T: FixedWidthInteger>(_ offset: Int, as _: T.Type = T.self) throws -> T {
        guard offset >= 0, offset <= count - MemoryLayout<T>.size else { throw damaged() }
        return T(bigEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }
}

/// libbz2 has no Swift module in the SDK, so its one-shot decoder is bound at run time.
private let bunzip2 = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY).flatMap { dlsym($0, "BZ2_bzBuffToBuffDecompress") }.map {
    unsafeBitCast($0, to: (@convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt32>, UnsafeRawPointer, UInt32, Int32, Int32) -> Int32).self)
}

/// Decodes exactly `capacity` bytes. A nil algorithm means bzip2.
func decompress(_ data: Data, capacity: Int, algorithm: compression_algorithm?, skip: Int = 0) throws -> Data {
    var output = Data(count: capacity)
    let written = output.withUnsafeMutableBytes { out in
        data.withUnsafeBytes { input -> Int in
            guard let dst = out.baseAddress, let src = input.baseAddress, input.count > skip, capacity < UInt32.max, input.count < UInt32.max else { return -1 }
            guard let algorithm else {
                var length = UInt32(capacity)
                return bunzip2?(dst, &length, src, UInt32(input.count), 0, 0) == 0 ? Int(length) : -1
            }
            return compression_decode_buffer(dst.assumingMemoryBound(to: UInt8.self), capacity, src.assumingMemoryBound(to: UInt8.self) + skip, input.count - skip, nil, algorithm)
        }
    }
    guard written == capacity else { throw damaged(String(localized: "compressed data is damaged")) }
    return output
}

final class FileByteReader: ByteReading {
    let length: UInt64
    private let descriptor: Int32

    init(url: URL) throws {
        descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if descriptor >= 0 { close(descriptor) }
            throw POSIXError(code)
        }
        length = UInt64(info.st_size)
    }

    deinit { close(descriptor) }

    func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count, let base = buffer.baseAddress {
                let n = pread(descriptor, base + done, count - done, off_t(offset) + off_t(done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                done += n
            }
        }
        return data
    }
}

struct HTTPByteReader: ByteReading {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }()
    let url: URL
    let length: UInt64
    let counter: (@Sendable (Int64) -> Void)?

    /// Learns the size from a one-byte range request without downloading the body.
    static func open(_ url: URL, counter: (@Sendable (Int64) -> Void)? = nil) async throws -> HTTPByteReader {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request)
        bytes.task.cancel()
        let http = response as? HTTPURLResponse
        guard http?.statusCode == 206 else { throw KDKError.httpStatus(http?.statusCode ?? 0) }
        guard let total = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ UInt64($0) }), total > 0 else { throw damaged() }
        return HTTPByteReader(url: url, length: total, counter: counter)
    }

    func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count > 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        let range = "\(offset)-\(offset + UInt64(count) - 1)"
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
        for attempt in 0..<2 {
            do {
                let (data, response) = try await Self.session.data(for: request)
                let http = response as? HTTPURLResponse
                guard http?.statusCode == 206 else { throw KDKError.httpStatus(http?.statusCode ?? 0) }
                guard http?.value(forHTTPHeaderField: "Content-Range") == "bytes \(range)/\(length)", data.count == count else {
                    throw damaged(String(localized: "the server returned an unexpected byte range"))
                }
                counter?(Int64(count))
                return data
            } catch let error as URLError where attempt == 0 && [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {}
        }
        throw URLError(.networkConnectionLost)
    }
}

private struct SliceReader: ByteReading {
    let base: any ByteReading
    let offset, length: UInt64
    func read(offset start: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(start, UInt64(count), length) else { throw damaged() }
        return try await base.read(offset: offset + start, length: count)
    }
}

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

    static func open(_ source: any ByteReading) async throws -> any ByteReading {
        guard source.length >= 1536 else { throw damaged() }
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
            guard sector < 1 << 40, sectors < 1 << 40, type == 0 || type == 2
                    || (sectors <= 1 << 17 && length <= 64 << 20 && offset <= source.length && inBounds(base + offset, length, source.length)) else { throw damaged() }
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
        let needed = chunks[lo...].prefix { $0.start < end }.indices.filter { chunks[$0].type != 0 && chunks[$0].type != 2 }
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
    var coveredBytes: UInt64 { extents.reduce(0) { $0 + $1.count * blockSize } }

    func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        var output = Data(capacity: count), position = offset, remaining = UInt64(count), fileBase: UInt64 = 0
        for extent in extents where remaining > 0 {
            let size = extent.count * blockSize
            if position < fileBase + size {
                let take = min(remaining, fileBase + size - position)
                output.append(try await volume.read(offset: extent.start * blockSize + position - fileBase, length: Int(take)))
                (position, remaining) = (position + take, remaining - take)
            }
            fileBase += size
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
            ForkReader(volume: volume, blockSize: blockSize, length: try data.be(offset), extents: try extents(data, at: offset + 16) + more)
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
        if reader.coveredBytes < reader.length {
            var overflow: [(UInt32, [(start: UInt64, count: UInt64)])] = []
            try await walkLeaves(try fork(header, at: 192)) { node, record in
                guard try node.be(record, as: UInt16.self) == 10, try node.be(record + 2, as: UInt8.self) == 0,
                      try node.be(record + 4, as: UInt32.self) == package.fileID else { return }
                overflow.append((try node.be(record + 8), try extents(node, at: record + 12)))
            }
            reader = try fork(package.node, at: package.value, more: overflow.sorted { $0.0 < $1.0 }.flatMap(\.1))
        }
        guard reader.coveredBytes >= reader.length else { throw damaged() }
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

/// A flat XAR package. Its TOC is verified against Apple's Software Update signing chain before anything else is read.
enum XARPackage {
    private static let appleRootSHA256 = "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024"
    private struct Member { let offset, length, size: UInt64; let encoding, checksumStyle, checksum: String }

    static func open(_ package: any ByteReading) async throws -> (payload: any ByteReading, bom: Data) {
        let header = try await package.read(offset: 0, length: 28)
        guard header.prefix(4) == Data("xar!".utf8) else { throw KDKError.packageNotFound }
        let headerSize = UInt64(try header.be(4, as: UInt16.self)), compressed: UInt64 = try header.be(8), raw: UInt64 = try header.be(16)
        guard headerSize >= 28, (1...(64 << 20)).contains(compressed), (1...(256 << 20)).contains(raw), inBounds(headerSize, compressed, package.length) else {
            throw KDKError.untrustedPackageSignature(String(localized: "The package header is invalid."))
        }
        let tocData = try await package.read(offset: headerSize, length: Int(compressed)), heap = headerSize + compressed
        let toc = try XMLDocument(data: try decompress(tocData, capacity: Int(raw), algorithm: COMPRESSION_ZLIB, skip: 2))
        try await verifySignature(toc, tocData: tocData, heap: heap, package: package)
        // The largest Payload with a Bom beside it: some KDKs also carry a small SDK sub-package.
        let candidates = try toc.nodes(forXPath: "//file[name='Payload']").compactMap { $0 as? XMLElement }.compactMap { node in
            try (node.nodes(forXPath: "../file[name='Bom']").first as? XMLElement).map { (try member(node, heap, package.length), try member($0, heap, package.length)) }
        }
        guard let (payload, bom) = candidates.max(by: { $0.0.length < $1.0.length }).map({ ($0.0, $0.1) }), payload.encoding.hasSuffix("octet-stream"),
              payload.length == payload.size, bom.length <= 64 << 20, bom.size <= 64 << 20 else { throw KDKError.payloadNotFound }
        let archived = try await package.read(offset: bom.offset, length: Int(bom.length))
        guard hex(try digest(bom.checksumStyle, archived).value) == bom.checksum else { throw KDKError.untrustedPackageSignature(String(localized: "Bom checksum mismatch")) }
        let algorithm = bom.encoding.hasSuffix("bzip2") ? nil : COMPRESSION_ZLIB
        let bomData = bom.encoding.hasSuffix("octet-stream") ? archived : try decompress(archived, capacity: Int(bom.size), algorithm: algorithm, skip: algorithm == nil ? 0 : 2)
        return (SliceReader(base: package, offset: payload.offset, length: payload.length), bomData)
    }

    private static func verifySignature(_ toc: XMLDocument, tocData: Data, heap: UInt64, package: any ByteReading) async throws {
        func untrusted(_ reason: String) -> KDKError { .untrustedPackageSignature(reason) }
        func number(_ path: String) -> UInt64? { toc.text(path).flatMap { UInt64($0) }.flatMap { $0 <= package.length ? heap + $0 : nil } }
        guard let style = toc.text("/xar/toc/checksum/@style"), let checksumOffset = number("/xar/toc/checksum/offset"),
              let checksumSize = toc.text("/xar/toc/checksum/size").flatMap({ UInt64($0) }), toc.text("/xar/toc/signature/@style") == "RSA",
              let signatureOffset = number("/xar/toc/signature/offset"), let signatureSize = toc.text("/xar/toc/signature/size").flatMap({ UInt64($0) }),
              checksumSize <= 64, signatureSize <= 4096, inBounds(checksumOffset, checksumSize, package.length), inBounds(signatureOffset, signatureSize, package.length) else {
            throw untrusted(String(localized: "The package has no RSA signature."))
        }
        let certificates = try toc.nodes(forXPath: "/xar/toc/signature//*[local-name()='X509Certificate']").compactMap {
            $0.stringValue.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }.flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        }
        guard let leafKey = certificates.first.flatMap(SecCertificateCopyKey) else { throw untrusted(String(localized: "The signature has no certificate.")) }
        let stored = try await package.read(offset: checksumOffset, length: Int(checksumSize))
        let signature = try await package.read(offset: signatureOffset, length: Int(signatureSize))
        let (computed, algorithm) = try digest(style, tocData)
        guard stored == computed else { throw untrusted(String(localized: "The table of contents checksum does not match.")) }
        guard SecKeyVerifySignature(leafKey, algorithm, tocData as CFData, signature as CFData, nil) else { throw untrusted(String(localized: "The RSA signature is invalid.")) }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else {
            throw untrusted(String(localized: "The certificate chain cannot be evaluated."))
        }
        SecTrustSetNetworkFetchAllowed(trust, false)
        if let created = toc.text("/xar/toc/creation-time").flatMap({ ISO8601DateFormatter().date(from: $0.hasSuffix("Z") ? $0 : $0 + "Z") }) {
            SecTrustSetVerifyDate(trust, created as CFDate)
        }
        let chain = SecTrustEvaluateWithError(trust, nil) ? (SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []) : []
        guard chain.contains(where: { SecCertificateCopySubjectSummary($0) as String? == "Apple Software Update Certification Authority" }),
              let root = chain.last, hex(SHA256.hash(data: SecCertificateCopyData(root) as Data)) == appleRootSHA256 else {
            throw untrusted(String(localized: "The certificate chain does not lead to Apple Root CA through Apple Software Update."))
        }
    }

    private static func member(_ file: XMLElement, _ heap: UInt64, _ limit: UInt64) throws -> Member {
        guard let offset = file.text("data/offset").flatMap({ UInt64($0) }), let length = file.text("data/length").flatMap({ UInt64($0) }),
              let size = file.text("data/size").flatMap({ UInt64($0) }), offset <= limit, inBounds(heap + offset, length, limit) else { throw KDKError.payloadNotFound }
        return Member(offset: heap + offset, length: length, size: size, encoding: file.text("data/encoding/@style") ?? "",
                      checksumStyle: file.text("data/archived-checksum/@style") ?? "", checksum: file.text("data/archived-checksum")?.lowercased() ?? "")
    }

    private static func digest(_ style: String, _ data: Data) throws -> (value: Data, algorithm: SecKeyAlgorithm) {
        switch style.lowercased() {
        case "sha1": (Data(Insecure.SHA1.hash(data: data)), .rsaSignatureMessagePKCS1v15SHA1)
        case "sha256": (Data(SHA256.hash(data: data)), .rsaSignatureMessagePKCS1v15SHA256)
        case "sha512": (Data(SHA512.hash(data: data)), .rsaSignatureMessagePKCS1v15SHA512)
        default: throw KDKError.untrustedPackageSignature(String(localized: "Unsupported checksum \(style)."))
        }
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}

private extension XMLNode {
    func text(_ path: String) -> String? { (try? nodes(forXPath: path))?.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum BOMIndex {
    /// `checksum` is the POSIX `cksum` CRC the BOM records for a regular file.
    struct Entry: Sendable { let rank: Int; let size: Int64; let approxOffset: Int64; var checksum: UInt32? }
    typealias Index = (components: [PackagedKEXT], entries: [String: Entry], totalUncompressedBytes: Int64)
    private typealias Row = (path: String, mode: Int, size: Int64, checksum: UInt32)

    /// Reads the BOM natively. File IDs record the order in which the package was built,
    /// which is exactly the order of the Payload's CPIO entries; `lsbom` sorts by path instead.
    static func parse(bomData data: Data) throws -> Index {
        let bad = KDKError.invalidBOM(String(localized: "the BOM structure is invalid"))
        guard data.prefix(8) == Data("BOMStore".utf8) else { throw bad }
        let table = Int(try data.be(16, as: UInt32.self)), vars = Int(try data.be(24, as: UInt32.self)), blocks = Int(try data.be(table, as: UInt32.self))
        func block(_ index: UInt32) throws -> Data {
            let at = Int(try data.be(table + 4 + Int(index) * 8, as: UInt32.self)), length = Int(try data.be(table + 8 + Int(index) * 8, as: UInt32.self))
            guard Int(index) < blocks, at <= data.count, length <= data.count - at else { throw bad }
            return data.subdata(in: at..<(at + length))
        }
        var tree: Data?, cursor = vars + 4
        for _ in 0..<min(Int(try data.be(vars, as: UInt32.self)), 64) {
            let index: UInt32 = try data.be(cursor), length = Int(try data.be(cursor + 4, as: UInt8.self))
            guard cursor + 5 + length <= data.count else { throw bad }
            if data.subdata(in: (cursor + 5)..<(cursor + 5 + length)) == Data("Paths".utf8) { tree = try block(index) }
            cursor += 5 + length
        }
        guard let tree, tree.prefix(4) == Data("tree".utf8) else { throw bad }
        var node = try block(try tree.be(8)), visited = 0, rows: [UInt32: (parent: UInt32, name: String, row: Row)] = [:]
        while visited <= blocks {
            visited += 1
            guard try node.be(0, as: UInt16.self) != 0 else { node = try block(try node.be(12)); continue }
            for i in 0..<Int(try node.be(2, as: UInt16.self)) {
                let info = try block(try node.be(12 + i * 8)), file = try block(try node.be(16 + i * 8)), attributes = try block(try info.be(4))
                rows[try info.be(0)] = (try file.be(0), String(decoding: file.dropFirst(4).prefix { $0 != 0 }, as: UTF8.self),
                                        ("", Int(try attributes.be(4, as: UInt16.self)), Int64(try attributes.be(18, as: UInt32.self)), try attributes.be(23)))
            }
            let forward: UInt32 = try node.be(4)
            guard forward != 0 else {
                return try index(rows.keys.sorted().compactMap { id in
                    var names: [String] = [], current = id
                    while let row = rows[current], names.count < 256 { (names, current) = (names + [row.name], row.parent) }
                    return rows[id].map { (names.reversed().joined(separator: "/"), $0.row.mode, $0.row.size, $0.row.checksum) }
                })
            }
            node = try block(forward)
        }
        throw bad
    }

    /// Parses `lsbom` output whose lines are already in Payload order.
    static func parseListing(_ text: String) throws -> Index {
        try index(text.utf8.split(separator: 0x0A).compactMap { line in
            let fields = line.split(separator: 0x09, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            return fields.count < 2 ? nil : (fields[0], Int(fields[1], radix: 8) ?? 0, fields.count > 3 ? Int64(fields[3]) ?? 0 : 0, fields.count > 4 ? UInt32(fields[4]) ?? 0 : 0)
        })
    }

    private static func index(_ rows: [Row]) throws -> Index {
        var entries: [String: Entry] = [:], binaries: [String: [String]] = [:], dwarfs: [String: [String]] = [:], cursor: Int64 = 0
        for (path, mode, listedSize, checksum) in rows {
            let type = mode & 0o170000, size = type == 0o100000 || type == 0o120000 ? max(listedSize, 0) : 0
            entries[path] = Entry(rank: entries.count, size: size, approxOffset: cursor, checksum: type == 0o100000 ? checksum : nil)
            cursor += Int64(77 + path.utf8.count) + size
            guard path.hasPrefix(PackagedKEXT.extensionsPrefix), type == 0o100000 else { continue }
            try PackagedKEXT.validateArchivePath(path)
            let parts = path.dropFirst(2).split(separator: "/").map(String.init)
            guard let name = parts.last?.lowercased(), !name.hasSuffix("_development"), !name.hasSuffix("_kasan") else { continue }
            if mode & 0o111 != 0, let kext = parts.lastIndex(where: { $0.lowercased().hasSuffix(".kext") }),
               parts.count == kext + 2 || (parts.count == kext + 4 && parts[kext + 1] == "Contents" && parts[kext + 2] == "MacOS") {
                binaries["./" + parts[...kext].joined(separator: "/"), default: []].append(path)
            } else if let dsym = parts.lastIndex(where: { $0.lowercased().hasSuffix(".kext.dsym") }), parts.count == dsym + 5,
                      parts[(dsym + 1)...(dsym + 3)].elementsEqual(["Contents", "Resources", "DWARF"]) {
                dwarfs["./" + (parts[..<dsym] + [String(parts[dsym].dropLast(5))]).joined(separator: "/"), default: []].append(path)
            }
        }
        func preferred(_ paths: [String], _ name: String) -> String? {
            paths.min { ($0.hasSuffix("/" + name) ? 0 : 1, $0.count) < ($1.hasSuffix("/" + name) ? 0 : 1, $1.count) }
        }
        let components = binaries.compactMap { bundle, paths -> PackagedKEXT? in
            let displayName = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
            guard let binary = preferred(paths, displayName) else { return nil }
            let executable = (binary as NSString).lastPathComponent
            let dwarf = dwarfs[bundle].flatMap { $0.first { ($0 as NSString).lastPathComponent == executable } ?? preferred($0, displayName) }
            return PackagedKEXT(bundleArchivePath: bundle, binaryArchivePath: binary, dwarfArchivePath: dwarf, executableName: executable, displayName: displayName)
        }.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.bundleArchivePath < $1.bundleArchivePath : order == .orderedAscending
        }
        return (components, entries, cursor)
    }

    private static let crcTable: [UInt32] = (0..<256).map { (0..<8).reduce(UInt32($0) << 24) { c, _ in c & 0x8000_0000 != 0 ? c << 1 ^ 0x04C1_1DB7 : c << 1 } }

    /// The POSIX `cksum` CRC: CRC-32/CKSUM over the bytes, then over the length.
    static func posixChecksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0, length = data.count
        data.withUnsafeBytes { for byte in $0 { crc = crc << 8 ^ crcTable[Int(crc >> 24 ^ UInt32(byte))] } }
        while length > 0 { (crc, length) = (crc << 8 ^ crcTable[Int(crc >> 24 ^ UInt32(length & 0xFF))], length >> 8) }
        return ~crc
    }
}

/// Random access into a pbzx Payload: searches the XZ blocks by the first CPIO entry they
/// contain, then streams only the blocks that hold the targets.
enum PBZXExtractor {
    private typealias Target = (path: String, entry: BOMIndex.Entry)
    private typealias Block = (offset: UInt64, raw: UInt64, compressed: UInt64)
    private enum Header { case incomplete, invalid, entry(name: String, dataStart: Int, size: Int) }
    private static let xzMagic = Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]), window = 3 << 20

    static func extract(paths: Set<String>, from payload: any ByteReading, entries: [String: BOMIndex.Entry], totalUncompressed: Int64) async throws -> [String: Data] {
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
                        var found: [String: Data] = [:], offset = try await locate(cluster[0].entry, in: payload, blockSize: blockSize, large: large, entries: entries, total: totalUncompressed)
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
                               entries: [String: BOMIndex.Entry], total: Int64) async throws -> UInt64 {
        var lo = (offset: UInt64(12), mark: Int64(0)), hi = (offset: payload.length, mark: total), best: UInt64 = 12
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

/// An opened, Apple-signature-verified KDK: its KEXT index and random access to its Payload.
struct KDKArchive: Sendable {
    let release: KDKRelease
    let components: [PackagedKEXT]
    private let payload: any ByteReading
    private let entries: [String: BOMIndex.Entry]
    private let totalUncompressed: Int64

    static func open(_ release: KDKRelease, counter: (@Sendable (Int64) -> Void)? = nil,
                     progress: @Sendable (ServiceStage, Double, String) -> Void) async throws -> KDKArchive {
        progress(.preparing, 0.05, String(localized: "Opening \(release.displayName)…"))
        let source: any ByteReading = release.isLocalDiskImage ? try FileByteReader(url: release.url) : try await HTTPByteReader.open(release.url, counter: counter)
        let package = try await HFSPackageLocator.locate(in: try await UDIFImage.open(source))
        progress(.verifying, 0.35, String(localized: "Verifying the Apple signature of \(release.displayName)…"))
        let (payload, bom) = try await XARPackage.open(package)
        progress(.indexing, 0.75, String(localized: "Indexing the KEXTs in \(release.displayName)…"))
        let index = try BOMIndex.parse(bomData: bom)
        guard !index.components.isEmpty else { throw KDKError.invalidBOM(String(localized: "the package contains no release KEXT executables")) }
        progress(.indexing, 1, String(localized: "Verified \(release.displayName)."))
        return KDKArchive(release: release, components: index.components, payload: payload, entries: index.entries, totalUncompressed: index.totalUncompressedBytes)
    }

    func read(_ paths: Set<String>) async throws -> [String: Data] {
        try await PBZXExtractor.extract(paths: paths, from: payload, entries: entries, totalUncompressed: totalUncompressed)
    }
}
