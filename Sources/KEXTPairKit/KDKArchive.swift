import Foundation
import KEXTPairCore

/// An opened, Apple-signature-verified KDK: its KEXT and kernel index and random access to its Payload.
package struct KDKArchive: Sendable {
    package typealias FileInfo = (size: Int64, checksum: UInt32?)
    static let systemVersionPath = "./System/Library/CoreServices/SystemVersion.plist"

    package let release: KDKRelease
    package let components: [PackagedKEXT]
    private let payload: any ByteReading
    private let entries: [String: BOMIndex.Entry]
    private let totalUncompressed: Int64
    private let hints = PBZXExtractor.BlockHints()

    package static func open(_ release: KDKRelease, counter: (@Sendable (Int64) -> Void)? = nil,
                             progress: @Sendable (ServiceStage, Double, String) -> Void) async throws -> KDKArchive {
        progress(.preparing, 0.05, String(localized: "Opening \(release.displayName)…"))
        let source: any ByteReading = release.isLocalDiskImage ? try FileByteReader(url: release.url) : try await HTTPByteReader.open(release.url, counter: counter)
        let package = try await HFSPackageLocator.locate(in: try await UDIFImage.open(source))
        progress(.verifying, 0.35, String(localized: "Verifying the Apple signature of \(release.displayName)…"))
        let (payload, bom) = try await XARPackage.open(package)
        progress(.indexing, 0.75, String(localized: "Indexing the KEXTs in \(release.displayName)…"))
        let index = try BOMIndex.parse(bomData: bom)
        guard index.components.contains(where: { $0.kind == .kext }) else {
            throw KDKError.invalidBOM(String(localized: "the package contains no release KEXT executables"))
        }
        progress(.indexing, 1, String(localized: "Verified \(release.displayName)."))
        return KDKArchive(release: release, components: index.components, payload: payload, entries: index.entries, totalUncompressed: index.totalUncompressedBytes)
    }

    init(release: KDKRelease, components: [PackagedKEXT], payload: any ByteReading, entries: [String: BOMIndex.Entry], totalUncompressed: Int64) {
        (self.release, self.components, self.payload, self.entries, self.totalUncompressed) = (release, components, payload, entries, totalUncompressed)
    }

    package func read(_ paths: Set<String>) async throws -> [String: Data] {
        try await PBZXExtractor.extract(paths: paths, from: payload, entries: entries, totalUncompressed: totalUncompressed, hints: hints)
    }

    /// Where a file sits in the Payload; reading files in this order reuses what was already downloaded.
    package func payloadOrder(_ path: String) -> Int { entries[path]?.rank ?? .max }

    /// The size and CRC the signed bill of materials records for a file.
    package func fileInfo(_ path: String) -> FileInfo? { entries[path].map { ($0.size, $0.checksum) } }

    /// The macOS version and build the package itself declares in its SystemVersion.plist.
    package func systemVersion() async throws -> (version: String, build: String)? {
        guard entries[Self.systemVersionPath] != nil, let data = try await read([Self.systemVersionPath])[Self.systemVersionPath] else { return nil }
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let version = plist?["ProductVersion"] as? String, let build = plist?["ProductBuildVersion"] as? String,
              KDKRelease.isPlausible(version: version, build: build) else { return nil }
        return (version, build)
    }
}
