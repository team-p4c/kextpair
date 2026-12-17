import Compression
import CryptoKit
import Foundation
import Security

/// A flat XAR package. Its TOC is verified against Apple's Software Update signing chain before anything else is read.
enum XARPackage {
    private static let appleRootSHA256 = "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024"
    private struct Member { let offset, length, size: UInt64; let encoding, checksumStyle, checksum: String }

    static func open(_ package: any ByteReading) async throws -> (payload: any ByteReading, bom: Data) {
        let header = try await package.read(offset: 0, length: 28)
        guard header.prefix(4) == Data("xar!".utf8) else { throw KDKError.packageNotFound }
        let headerSize = UInt64(try header.be(4, as: UInt16.self)), compressed: UInt64 = try header.be(8), raw: UInt64 = try header.be(16)
        guard headerSize >= 28, (1...(64 << 20)).contains(compressed), (1...(256 << 20)).contains(raw), package.length <= maximumSourceLength,
              inBounds(headerSize, compressed, package.length) else {
            throw KDKError.untrustedPackageSignature(String(localized: "The package header is invalid."))
        }
        let tocData = try await package.read(offset: headerSize, length: Int(compressed)), heap = headerSize + compressed
        let toc = try parseTOC(try decompress(tocData, capacity: Int(raw), algorithm: COMPRESSION_ZLIB, skip: 2))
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

    /// The TOC comes from the network before its signature is checked, so no external entity or DTD is ever loaded.
    static func parseTOC(_ data: Data) throws -> XMLDocument {
        try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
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
