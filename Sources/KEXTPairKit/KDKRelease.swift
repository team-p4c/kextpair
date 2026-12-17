import Foundation
import KEXTPairCore

/// A KDK from Dortania's KdkSupportPkg mirror catalog (Apple has no public KDK API) or a disk image the person added.
package struct KDKRelease: Decodable, Hashable, Identifiable, Sendable {
    package static let catalogURL = URL(string: "https://raw.githubusercontent.com/dortania/KdkSupportPkg/gh-pages/manifest.json")!
    package static let mirrorProjectURL = URL(string: "https://github.com/dortania/KdkSupportPkg")!
    package static let appleDownloadsURL = URL(string: "https://developer.apple.com/download/all/?q=kernel%20debug%20kit")!

    package let version, build: String, url: URL, fileSize: Int64
    package var date: String? = nil

    package var id: String { build }
    package var displayName: String { MacOSPlatform.displayName(version: version, build: build) }
    package var isLocalDiskImage: Bool { url.isFileURL }
    /// A local image is recorded by file name only, so a shared manifest does not reveal folders.
    package var origin: String { isLocalDiskImage ? url.lastPathComponent : url.absoluteString }
    /// Apple prerelease builds end in a lowercase seed letter, such as `26A5425a`.
    package var isPrerelease: Bool { build.unicodeScalars.last.map(CharacterSet.lowercaseLetters.contains) ?? false }
    package var train: BuildTrain { BuildTrain(build: build) }

    /// Reads the version and build from the package's own SystemVersion.plist, so any file name works.
    /// A package that cannot be read that way is named by Apple's file name pattern instead.
    package static func importedDiskImage(at url: URL) async throws -> KDKRelease {
        let file = url.standardizedFileURL, name = file.lastPathComponent
        guard file.pathExtension.caseInsensitiveCompare("dmg") == .orderedSame,
              FileManager.default.isReadableFile(atPath: file.path) else { throw KDKError.invalidLocalDiskImage(name) }
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw KDKError.invalidLocalDiskImage(name) }
        let unnamed = KDKRelease(version: "", build: name, url: file, fileSize: size)
        let declared = try? await KDKArchive.open(unnamed) { _, _, _ in }.systemVersion()
        try Task.checkCancellation()
        guard let parsed = declared ?? parseVersionAndBuild(from: name), (MacOSPlatform.majorVersion(parsed.version) ?? 0) >= 12 else {
            throw KDKError.unsupportedLocalKDK(name)
        }
        return KDKRelease(version: parsed.version, build: parsed.build, url: file, fileSize: size)
    }

    package static func parseVersionAndBuild(from filename: String) -> (version: String, build: String)? {
        let stem = (filename as NSString).deletingPathExtension
        let pattern = #"(?i)(?:(?:kernel|kernal)[_ -]*debug[_ -]*kit|kdk)[_ -]+([0-9]+(?:[._][0-9]+){0,2})(?:[_ -]+build)?[_ -]+(?:star[a-z]*seed)?([0-9]{2}[a-z][a-z0-9]+)"#
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
              let versionRange = Range(match.range(at: 1), in: stem), let buildRange = Range(match.range(at: 2), in: stem) else { return nil }
        let version = stem[versionRange].replacingOccurrences(of: "_", with: ".")
        return (version.contains(".") ? version : version + ".0", String(stem[buildRange]))
    }

    /// A version such as `27.2.1` and a build such as `26B131` or `26A5425a`.
    static func isPlausible(version: String, build: String) -> Bool {
        version.range(of: #"^[0-9]{1,3}(\.[0-9]{1,3}){0,2}$"#, options: .regularExpression) != nil
            && build.range(of: #"^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?$"#, options: .regularExpression) != nil
    }
}

/// Apple builds a release on the main train, such as `26B131`, and sometimes on device-specific
/// trains for new hardware, such as `26B7131` and `26B8132`, whose build number has four digits.
/// Builds from different trains differ in nearly every KEXT, so only same-train pairs isolate a fix.
package struct BuildTrain: Hashable, Sendable {
    /// The build prefix every build of a device-specific train shares, such as `26B7`; nil for the main train.
    package let prefix: String?

    package init(build: String) {
        guard let match = build.range(of: #"^[0-9]+[A-Z][0-9]+$"#, options: .regularExpression),
              let letter = build[match].lastIndex(where: \.isLetter),
              let number = Int(build[build.index(after: letter)...]), number >= 1000 else {
            prefix = nil
            return
        }
        prefix = String(build[...letter]) + String(number / 1000)
    }

    package var isMain: Bool { prefix == nil }
    package var label: String { prefix.map { String(localized: "\($0)xxx train") } ?? String(localized: "main train") }
}

/// A release KEXT executable, or a release kernel, as the package bill of materials lists it.
package struct PackagedKEXT: Hashable, Identifiable, Sendable {
    package static let extensionsPrefix = "./System/Library/Extensions/"
    package static let kernelsPrefix = "./System/Library/Kernels/"

    package let bundleArchivePath, binaryArchivePath: String, dwarfArchivePath: String?, executableName, displayName: String
    package let kind: ComponentKind

    package var id: String { bundleArchivePath.lowercased() }
    package var symbolAvailability: SymbolAvailability { dwarfArchivePath == nil ? .machOSymbolsOnly : .dwarfCompanion }
    /// The bundle path below System/Library/Extensions, or the kernel's path below the volume root.
    package var bundlePath: String {
        if kind == .kernel { return String(bundleArchivePath.dropFirst(2)) }
        return bundleArchivePath.hasPrefix(Self.extensionsPrefix) ? String(bundleArchivePath.dropFirst(Self.extensionsPrefix.count)) : bundleArchivePath
    }

    package init(bundleArchivePath: String, binaryArchivePath: String, dwarfArchivePath: String?, executableName: String, displayName: String) {
        (self.bundleArchivePath, self.binaryArchivePath) = (Self.canonicalArchivePath(bundleArchivePath), Self.canonicalArchivePath(binaryArchivePath))
        (self.dwarfArchivePath, self.executableName, self.displayName) = (dwarfArchivePath.map(Self.canonicalArchivePath), executableName, displayName)
        kind = .kext
    }

    /// A kernel such as `kernel.release.t8152`; its binary path also identifies it.
    package init(kernel name: String, binaryArchivePath: String, dwarfArchivePath: String?) {
        (bundleArchivePath, self.binaryArchivePath) = (Self.canonicalArchivePath(binaryArchivePath), Self.canonicalArchivePath(binaryArchivePath))
        (self.dwarfArchivePath, executableName, displayName, kind) = (dwarfArchivePath.map(Self.canonicalArchivePath), name, name, .kernel)
    }

    /// `kernel` (Intel) and `kernel.release.<SoC>`; development and KASAN kernels are left out like their KEXT variants.
    static func isReleaseKernel(_ name: String) -> Bool {
        name == "kernel" || name.range(of: #"^kernel\.release\.[a-z0-9]+$"#, options: .regularExpression) != nil
    }

    /// Package member paths keep their leading `./`.
    package static func canonicalArchivePath(_ path: String) -> String {
        path.hasPrefix("./") ? path : "./" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Accepts only `./System/Library/Extensions/…` and `./System/Library/Kernels/…` paths
    /// with no empty, `.` or `..` component and no control character.
    package static func validateArchivePath(_ path: String) throws {
        let components = path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix(extensionsPrefix) || path.hasPrefix(kernelsPrefix), path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw KDKError.unsafeArchivePath(path) }
    }

    /// Kernels first, then KEXTs by name.
    static func sorted(_ values: [PackagedKEXT]) -> [PackagedKEXT] {
        values.sorted {
            if $0.kind != $1.kind { return $0.kind == .kernel }
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.bundleArchivePath < $1.bundleArchivePath : order == .orderedAscending
        }
    }
}

package enum KDKCatalog {
    package static func fetchReleases(from url: URL = KDKRelease.catalogURL, includePrereleases: Bool) async throws -> [KDKRelease] {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse else { throw KDKError.invalidCatalogResponse }
        guard (200..<300).contains(http.statusCode) else { throw KDKError.httpStatus(http.statusCode) }
        return try decode(data, includePrereleases: includePrereleases)
    }

    /// Skips entries without an HTTPS URL or a size, but rejects a catalog with no usable entry.
    package static func decode(_ data: Data, includePrereleases: Bool = false) throws -> [KDKRelease] {
        let decoded: [KDKRelease]
        do { decoded = try JSONDecoder().decode([KDKRelease].self, from: data) } catch { throw KDKError.invalidCatalogEntry(error.localizedDescription) }
        let usable = decoded.filter { $0.url.scheme?.lowercased() == "https" && $0.fileSize > 0 && (includePrereleases || !$0.isPrerelease) }
        guard !usable.isEmpty else { throw KDKError.invalidCatalogResponse }
        return usable.sorted(by: newestFirst)
    }

    /// Newest version first, then the newest build of that version.
    package static func newestFirst(_ lhs: KDKRelease, _ rhs: KDKRelease) -> Bool {
        let order = lhs.version.compare(rhs.version, options: [.numeric, .caseInsensitive])
        return order != .orderedSame ? order == .orderedDescending : lhs.build.localizedStandardCompare(rhs.build) == .orderedDescending
    }
}

package enum ReleaseComparison {
    /// The day a mirror entry was listed. It is the upload date, not Apple's release date, so it is shown but never compared.
    package static func catalogDay(_ raw: String?) -> String? {
        guard let raw, raw.count >= 10 else { return nil }
        let day = String(raw.prefix(10)), formatter = DateFormatter()
        (formatter.locale, formatter.timeZone, formatter.dateFormat, formatter.isLenient) = (Locale(identifier: "en_US_POSIX"), TimeZone(secondsFromGMT: 0), "yyyy-MM-dd", false)
        guard let parsed = formatter.date(from: day), formatter.string(from: parsed) == day,
              day >= "2000-01-01", parsed <= Date().addingTimeInterval(86_400) else { return nil }
        return day
    }

    package static func warnings(from: KDKReleaseOption, to: KDKReleaseOption) -> [String] {
        [
            (MacOSPlatform.majorVersion(from.version) != MacOSPlatform.majorVersion(to.version),
             String(localized: "These builds belong to different macOS families (\(from.platformFamily) and \(to.platformFamily)). A higher version number does not mean a later patch.")),
            (from.train != to.train,
             String(localized: "These builds come from different build trains (\(from.train.label) and \(to.train.label)). Nearly every KEXT differs between trains, so a diff will not isolate a fix.")),
            (from.isBeta || to.isBeta, String(localized: "A beta build is selected. Its files differ from the matching public release.")),
        ].filter(\.0).map(\.1)
    }
}

package enum KDKError: LocalizedError, Sendable {
    case invalidCatalogResponse, invalidCatalogEntry(String), httpStatus(Int), malformedDiskImage(String), packageNotFound
    case untrustedPackageSignature(String), payloadNotFound, invalidBOM(String), unsafeArchivePath(String)
    case extractionFailed(String), invalidLocalDiskImage(String), unsupportedLocalKDK(String)

    package var errorDescription: String? {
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
        case .unsupportedLocalKDK(let name): String(localized: "Neither the package nor the name of \(name) gives a macOS 12 or later version and build.")
        }
    }
}
