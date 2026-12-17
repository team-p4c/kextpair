import Compression
import CryptoKit
import Foundation
import Security
@testable import KEXTPairKit

struct DataReader: ByteReading {
    let data: Data
    init(_ data: Data) { self.data = data }
    var length: UInt64 { UInt64(data.count) }
    func read(offset: UInt64, length: Int) async throws -> Data {
        guard offset <= UInt64(data.count), length <= data.count - Int(offset) else { throw KDKError.malformedDiskImage("out of range") }
        return data.subdata(in: Int(offset)..<(Int(offset) + length))
    }
}

/// Builds odc CPIO archives and pbzx payloads the way Apple's packages store them.
enum CPIO {
    static func archive(_ files: [(String, Data)]) -> Data {
        var out = Data()
        for (index, (name, data)) in (files + [("TRAILER!!!", Data())]).enumerated() {
            let mode = name == "TRAILER!!!" ? 0 : data.isEmpty ? 0o40755 : 0o100755
            let fields = [(0, 6), (index + 1, 6), (mode, 6), (0, 6), (0, 6), (1, 6), (0, 6), (0, 11), (name.utf8.count + 1, 6), (data.count, 11)]
            out += Data(("070707" + fields.map { value, width in
                let octal = String(value, radix: 8)
                return String(repeating: "0", count: width - octal.count) + octal
            }.joined() + name).utf8) + [0] + data
        }
        return out
    }

    static func pbzx(_ raw: Data, blockSize: Int) throws -> Data {
        var out = Data("pbzx".utf8) + bigEndian(UInt64(blockSize))
        for start in stride(from: 0, to: raw.count, by: blockSize) {
            let chunk = raw.subdata(in: start..<min(start + blockSize, raw.count))
            var encoded = Data(count: chunk.count + 4_096)
            let size = encoded.withUnsafeMutableBytes { dst in
                chunk.withUnsafeBytes { src in
                    compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                              src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZMA)
                }
            }
            guard size > 0 else { throw CocoaError(.coderInvalidValue) }
            out += bigEndian(UInt64(chunk.count)) + bigEndian(UInt64(size)) + encoded.prefix(size)
        }
        return out
    }

    /// An `lsbom`-style listing of `files`, in payload order, with real CRCs.
    static func listing(_ files: [(String, Data)]) -> String {
        files.map { path, data in "\(path)\t\(data.isEmpty ? "40755" : "100755")\t0/0\t\(data.count)\t\(BOMIndex.posixChecksum(data))" }.joined(separator: "\n")
    }
}

/// Builds a XAR whose TOC checksum is correct and, when a key is given, whose RSA signature is correct too.
enum XAR {
    static func package(_ toc: String, sign key: SecKey?) throws -> Data {
        let xml = Data(toc.utf8)
        var deflated = Data(count: xml.count + 1_024)
        let size = deflated.withUnsafeMutableBytes { dst in
            xml.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        let compressed = Data([0x78, 0x9C]) + deflated.prefix(size)
        var heap = Data(Insecure.SHA1.hash(data: compressed))
        if let key {
            var error: Unmanaged<CFError>?
            guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA1, compressed as CFData, &error) as Data? else {
                throw error!.takeRetainedValue() as Error
            }
            heap += signature
        } else {
            heap += Data(count: 256)
        }
        heap += Data("BOM!PBZX".utf8)
        return Data("xar!".utf8) + bigEndian(UInt16(28)) + bigEndian(UInt16(1)) + bigEndian(UInt64(compressed.count))
            + bigEndian(UInt64(xml.count)) + bigEndian(UInt32(1)) + compressed + heap
    }
}

func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

/// Minimal Mach-O images: a 64-bit thin image with an optional LC_UUID and an LC_SYMTAB, and universal containers of them.
enum MachO {
    static let arm64e = (cpu: UInt32(0x0100_000C), subtype: UInt32(2)), x86_64 = (cpu: UInt32(0x0100_0007), subtype: UInt32(3))

    static func thin(_ arch: (cpu: UInt32, subtype: UInt32), uuid: UInt8, symbol: String = "_example") -> Data {
        let symoff = 32 + 48
        let strings = Data([0]) + Data(symbol.utf8) + Data([0])
        let nlist = le32(1) + Data([0x0F, 1, 0, 0]) + withUnsafeBytes(of: UInt64(0x4000).littleEndian) { Data($0) }
        var data = le32(0xFEED_FACF) + le32(arch.cpu) + le32(arch.subtype) + le32(0xB) + le32(2) + le32(48) + le32(0) + le32(0)
        data += le32(0x1B) + le32(24) + Data(repeating: uuid, count: 16)
        data += le32(0x02) + le32(24) + le32(UInt32(symoff)) + le32(1) + le32(UInt32(symoff + nlist.count)) + le32(UInt32(strings.count))
        return data + nlist + strings
    }

    static func fat(_ slices: [((cpu: UInt32, subtype: UInt32), Data)]) -> Data {
        var header = be32(0xCAFE_BABE) + be32(UInt32(slices.count)), body = Data(), offset = 0x100
        for (arch, slice) in slices {
            header += be32(arch.cpu) + be32(arch.subtype) + be32(UInt32(offset)) + be32(UInt32(slice.count)) + be32(4)
            let padded = slice + Data(count: (16 - slice.count % 16) % 16)
            (body, offset) = (body + padded, offset + padded.count)
        }
        return header + Data(count: 0x100 - header.count) + body
    }

    private static func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private static func be32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}

/// A KDK built in memory: an uncompressed CPIO payload and the index its BOM would give.
enum FixtureKDK {
    static func archive(build: String, version: String = "27.2", files: [(String, Data)]) throws -> (KDKArchive, KDKReleaseOption) {
        let all = [(".", Data()), ("./System", Data())] + files
        let index = try BOMIndex.parseListing(CPIO.listing(all))
        let release = KDKRelease(version: version, build: build, url: URL(fileURLWithPath: "/fixtures/KDK_\(version)_\(build).dmg"), fileSize: 1)
        let archive = KDKArchive(release: release, components: index.components, payload: DataReader(CPIO.archive(all)),
                                 entries: index.entries, totalUncompressed: index.totalUncompressedBytes)
        return (archive, KDKReleaseOption(id: build, version: version, build: build, isAvailableLocally: true))
    }
}

/// Answers URLSession requests from a script, recording each request's URL.
final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (status: Int, headers: [String: String], body: Data, url: URL?)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?
    nonisolated(unsafe) private static var recorded: [URL] = []

    static func install(_ handler: @escaping Handler) -> URLSession {
        lock.lock()
        (Self.handler, recorded) = (handler, [])
        lock.unlock()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static var requests: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        if let url = request.url { Self.recorded.append(url) }
        Self.lock.unlock()
        do {
            guard let handler, let url = request.url else { throw URLError(.badURL) }
            let reply = try handler(request)
            let response = HTTPURLResponse(url: reply.url ?? url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
