import Foundation
import KEXTPairCore

/// A KDK from Dortania's KdkSupportPkg mirror catalog (Apple has no public KDK API) or a disk image the person added.
struct KDKRelease: Decodable, Hashable, Identifiable, Sendable {
    static let catalogURL = URL(string: "https://raw.githubusercontent.com/dortania/KdkSupportPkg/gh-pages/manifest.json")!
    static let mirrorProjectURL = URL(string: "https://github.com/dortania/KdkSupportPkg")!
    static let appleDownloadsURL = URL(string: "https://developer.apple.com/download/all/?q=kernel%20debug%20kit")!

    let version, build: String, url: URL, fileSize: Int64
    var date: String? = nil

    var id: String { build }
    var displayName: String { MacOSPlatform.displayName(version: version, build: build) }
    var isLocalDiskImage: Bool { url.isFileURL }
    /// A local image is recorded by file name only, so a shared manifest does not reveal folders.
    var origin: String { isLocalDiskImage ? url.lastPathComponent : url.absoluteString }
    /// Apple prerelease builds end in a lowercase seed letter, such as `26A5425a`.
    var isPrerelease: Bool { build.unicodeScalars.last.map(CharacterSet.lowercaseLetters.contains) ?? false }

    static func importedDiskImage(at url: URL) throws -> KDKRelease {
        let file = url.standardizedFileURL, name = file.lastPathComponent
        guard file.pathExtension.caseInsensitiveCompare("dmg") == .orderedSame,
              FileManager.default.isReadableFile(atPath: file.path) else { throw KDKError.invalidLocalDiskImage(name) }
        guard let parsed = parseVersionAndBuild(from: name), (MacOSPlatform.majorVersion(parsed.version) ?? 0) >= 12 else {
            throw KDKError.unsupportedLocalKDK(name)
        }
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw KDKError.invalidLocalDiskImage(name) }
        return KDKRelease(version: parsed.version, build: parsed.build, url: file, fileSize: size)
    }

    static func parseVersionAndBuild(from filename: String) -> (version: String, build: String)? {
        let stem = (filename as NSString).deletingPathExtension
        let pattern = #"(?i)(?:(?:kernel|kernal)[_ -]*debug[_ -]*kit|kdk)[_ -]+([0-9]+(?:[._][0-9]+){0,2})(?:[_ -]+build)?[_ -]+(?:star[a-z]*seed)?([0-9]{2}[a-z][a-z0-9]+)"#
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
              let versionRange = Range(match.range(at: 1), in: stem), let buildRange = Range(match.range(at: 2), in: stem) else { return nil }
        let version = stem[versionRange].replacingOccurrences(of: "_", with: ".")
        return (version.contains(".") ? version : version + ".0", String(stem[buildRange]))
    }
}

/// A release KEXT executable as the package bill of materials lists it.
struct PackagedKEXT: Hashable, Identifiable, Sendable {
    static let extensionsPrefix = "./System/Library/Extensions/"

    let bundleArchivePath, binaryArchivePath: String, dwarfArchivePath: String?, executableName, displayName: String

    var id: String { bundleArchivePath.lowercased() }
    var symbolAvailability: SymbolAvailability { dwarfArchivePath == nil ? .machOSymbolsOnly : .dwarfCompanion }
    /// The bundle path below System/Library/Extensions.
    var bundlePath: String {
        bundleArchivePath.hasPrefix(Self.extensionsPrefix) ? String(bundleArchivePath.dropFirst(Self.extensionsPrefix.count)) : bundleArchivePath
    }

    init(bundleArchivePath: String, binaryArchivePath: String, dwarfArchivePath: String?, executableName: String, displayName: String) {
        (self.bundleArchivePath, self.binaryArchivePath) = (Self.canonicalArchivePath(bundleArchivePath), Self.canonicalArchivePath(binaryArchivePath))
        (self.dwarfArchivePath, self.executableName, self.displayName) = (dwarfArchivePath.map(Self.canonicalArchivePath), executableName, displayName)
    }

    /// Package member paths keep their leading `./`.
    static func canonicalArchivePath(_ path: String) -> String {
        path.hasPrefix("./") ? path : "./" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Accepts only `./System/Library/Extensions/…` paths with no empty, `.`
    /// or `..` component and no control character.
    static func validateArchivePath(_ path: String) throws {
        let components = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix(extensionsPrefix), path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw KDKError.unsafeArchivePath(path) }
    }
}

enum KDKCatalog {
    static func fetchReleases(from url: URL = KDKRelease.catalogURL, includePrereleases: Bool) async throws -> [KDKRelease] {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse else { throw KDKError.invalidCatalogResponse }
        guard (200..<300).contains(http.statusCode) else { throw KDKError.httpStatus(http.statusCode) }
        return try decode(data, includePrereleases: includePrereleases)
    }

    /// Skips entries without an HTTPS URL or a size, but rejects a catalog with no usable entry.
    static func decode(_ data: Data, includePrereleases: Bool = false) throws -> [KDKRelease] {
        let decoded: [KDKRelease]
        do { decoded = try JSONDecoder().decode([KDKRelease].self, from: data) } catch { throw KDKError.invalidCatalogEntry(error.localizedDescription) }
        let usable = decoded.filter { $0.url.scheme?.lowercased() == "https" && $0.fileSize > 0 && (includePrereleases || !$0.isPrerelease) }
        guard !usable.isEmpty else { throw KDKError.invalidCatalogResponse }
        return usable.sorted(by: newestFirst)
    }

    /// Newest version first, then the newest build of that version.
    static func newestFirst(_ lhs: KDKRelease, _ rhs: KDKRelease) -> Bool {
        let order = lhs.version.compare(rhs.version, options: [.numeric, .caseInsensitive])
        return order != .orderedSame ? order == .orderedDescending : lhs.build.localizedStandardCompare(rhs.build) == .orderedDescending
    }
}

enum ReleaseComparison {
    static func catalogDay(_ raw: String?) -> String? {
        guard let raw, raw.count >= 10 else { return nil }
        let day = String(raw.prefix(10)), formatter = DateFormatter()
        (formatter.locale, formatter.timeZone, formatter.dateFormat, formatter.isLenient) = (Locale(identifier: "en_US_POSIX"), TimeZone(secondsFromGMT: 0), "yyyy-MM-dd", false)
        guard let parsed = formatter.date(from: day), formatter.string(from: parsed) == day,
              day >= "2000-01-01", parsed <= Date().addingTimeInterval(86_400) else { return nil }
        return day
    }

    static func warnings(from: KDKReleaseOption, to: KDKReleaseOption) -> [String] {
        let (first, second) = (catalogDay(from.catalogDate), catalogDay(to.catalogDate))
        return [
            (MacOSPlatform.majorVersion(from.version) != MacOSPlatform.majorVersion(to.version),
             String(localized: "These builds belong to different macOS families (\(from.platformFamily) and \(to.platformFamily)). A higher version number does not mean a later patch.")),
            (first != nil && second != nil && first ?? "" > second ?? "",
             String(localized: "The patched build has an earlier catalog date than the vulnerable build. Confirm that it really contains the fix.")),
            ([from, to].contains { $0.catalogDate != nil && catalogDay($0.catalogDate) == nil }, String(localized: "One build has no valid catalog date, so the dates are not compared.")),
            (from.isBeta || to.isBeta, String(localized: "A beta build is selected. Its files differ from the matching public release.")),
        ].filter(\.0).map(\.1)
    }
}

enum KDKError: LocalizedError, Sendable {
    case invalidCatalogResponse, invalidCatalogEntry(String), httpStatus(Int), malformedDiskImage(String), packageNotFound
    case untrustedPackageSignature(String), payloadNotFound, invalidBOM(String), unsafeArchivePath(String)
    case extractionFailed(String), invalidLocalDiskImage(String), unsupportedLocalKDK(String)

    var errorDescription: String? {
        switch self {
        case .invalidCatalogResponse: String(localized: "The KDK catalog returned an invalid response.")
        case .invalidCatalogEntry(let value): String(localized: "A KDK catalog entry is invalid: \(value)")
        case .httpStatus(let status): String(localized: "The KDK server responded with HTTP \(status).")
        case .malformedDiskImage(let reason): String(localized: "The KDK disk image is damaged or unsupported: \(reason)")
        case .packageNotFound: String(localized: "Could not find the KDK installer package in the disk image.")
        case .untrustedPackageSignature(let reason): String(localized: "The package is not signed by Apple Software.\n\(reason)")
        case .payloadNotFound: String(localized: "The KDK package has no Payload or Bom.")
        case .invalidBOM(let message): String(localized: "Could not read the KDK bill of materials: \(message)")
        case .unsafeArchivePath(let path): String(localized: "Unsafe package path: \(path)")
        case .extractionFailed(let message): String(localized: "Extracting the selected KEXT failed: \(message)")
        case .invalidLocalDiskImage(let name): String(localized: "\(name) is not a readable KDK disk image.")
        case .unsupportedLocalKDK(let name): String(localized: "The name \(name) does not contain a macOS 12 or later version and build.")
        }
    }
}
