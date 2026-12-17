import Foundation

/// Marketing families are separate servicing branches, not a patch chronology.
/// Unknown future majors deliberately have no invented marketing name.
public enum MacOSPlatform {
    public static func majorVersion(_ version: String) -> Int? { Int(version.split(separator: ".").first ?? "") }

    private static let families = [11: "Big Sur", 12: "Monterey", 13: "Ventura", 14: "Sonoma", 15: "Sequoia", 26: "Tahoe", 27: "Golden Gate"]
    public static func familyName(for version: String) -> String? { majorVersion(version).flatMap { families[$0] } }

    public static func label(for version: String) -> String {
        familyName(for: version).map { "macOS \($0)" } ?? "macOS \(majorVersion(version).map(String.init) ?? version)"
    }

    public static func displayName(version: String, build: String) -> String {
        "macOS \(familyName(for: version).map { "\($0) " } ?? "")\(version) (\(build))"
    }
}

/// "Before" has the bug and "after" has the fix; output folders use these names.
public enum PairSide: String, Codable, CaseIterable, Sendable { case before, after }

public enum SymbolAvailability: String, Codable, Sendable { case dwarfCompanion, machOSymbolsOnly }

/// One KEXT from one build, already read out of the KDK payload.
public struct KEXTSource: Hashable, Sendable {
    public let version, build, origin, bundlePath, displayName, executableName: String
    public let binaryData: Data
    public let dwarfData: Data?
    public var symbolAvailability: SymbolAvailability { dwarfData == nil ? .machOSymbolsOnly : .dwarfCompanion }

    public init(version: String, build: String, origin: String, bundlePath: String, displayName: String,
                executableName: String, binaryData: Data, dwarfData: Data? = nil) {
        (self.version, self.build, self.origin, self.bundlePath) = (version, build, origin, bundlePath)
        (self.displayName, self.executableName, self.binaryData, self.dwarfData) = (displayName, executableName, binaryData, dwarfData)
    }

    public init(version: String, build: String, origin: String, bundlePath: String, displayName: String,
                executableName: String, binaryURL: URL, dwarfURL: URL? = nil) throws {
        self.init(version: version, build: build, origin: origin, bundlePath: bundlePath, displayName: displayName,
                  executableName: executableName, binaryData: try Data(contentsOf: binaryURL, options: .mappedIfSafe),
                  dwarfData: try dwarfURL.map { try Data(contentsOf: $0, options: .mappedIfSafe) })
    }
}

public struct KEXTPair: Identifiable, Hashable, Sendable {
    public let id: String
    public let before, after: KEXTSource
    public var displayName: String { before.displayName }
    public init(id: String, before: KEXTSource, after: KEXTSource) { (self.id, self.before, self.after) = (id, before, after) }
    public func source(_ side: PairSide) -> KEXTSource { side == .before ? before : after }
}

public struct PairExtractionRequest: Sendable {
    public let pair: KEXTPair
    public let architecture: String
    public let outputDirectory: URL
    public let overwriteExisting: Bool

    public init(pair: KEXTPair, architecture: String, outputDirectory: URL, overwriteExisting: Bool = false) {
        (self.pair, self.architecture) = (pair, architecture)
        (self.outputDirectory, self.overwriteExisting) = (outputDirectory.standardizedFileURL, overwriteExisting)
    }
}

public struct SideExtractionManifest: Codable, Hashable, Sendable {
    public let side: PairSide
    public let platformFamily: String?
    public let macOSVersion, build, source, componentName, sourceBundlePath, architecture, binaryFile, symbolFile: String
    public let symbolAvailability: SymbolAvailability
    public let uuid: String
    public let uuidMatched: Bool?
}

public struct PairExtractionManifest: Codable, Hashable, Sendable {
    public static let currentFormatVersion = 2
    public let formatVersion: Int
    public let generatedAt: Date
    public let componentIdentity, componentName, architecture: String
    public let before, after: SideExtractionManifest
}

public struct PairExtractionResult: Sendable {
    public let outputDirectory: URL, manifest: PairExtractionManifest
    public func directory(_ side: PairSide) -> URL { outputDirectory.appendingPathComponent(side.rawValue, isDirectory: true) }
    public var manifestURL: URL { outputDirectory.appendingPathComponent("manifest.json", isDirectory: false) }
}

public enum ExtractionPhase: String, Codable, Sendable { case preparing, extractingBefore, extractingAfter, verifying, finishing, completed }

public struct ExtractionEvent: Sendable {
    public let phase: ExtractionPhase, fractionCompleted: Double, message: String
    public init(phase: ExtractionPhase, fractionCompleted: Double, message: String) {
        (self.phase, self.fractionCompleted, self.message) = (phase, min(max(fractionCompleted, 0), 1), message)
    }
}

/// arm64e, then arm64, then x86_64, then the rest by name.
public enum ArchitectureOrder {
    public static let preferred = ["arm64e", "arm64", "x86_64"]
    public static func sorted(_ values: some Sequence<String>) -> [String] {
        values.sorted {
            let (l, r) = (preferred.firstIndex(of: $0) ?? preferred.count, preferred.firstIndex(of: $1) ?? preferred.count)
            return l != r ? l < r : $0 < $1
        }
    }
}

public enum KDKExtractorError: LocalizedError, Sendable {
    case componentNotCommon(String), invalidArchitecture(String), architectureUnavailable(String, String)
    case architectureAmbiguous(String, String, Int), malformedMachO(path: String, reason: String)
    case missingUUID(path: String, architecture: String), uuidMismatch(binary: String, symbols: String, architecture: String)
    case outputAlreadyExists(URL), unsafeFileName(String), commitFailed(String)

    public var errorDescription: String? {
        switch self {
        case .componentNotCommon(let name): String(localized: "\(name) is not present in both KDKs.")
        case .invalidArchitecture(let arch): String(localized: "Invalid Mach-O architecture name: \(arch)")
        case .architectureUnavailable(let arch, let path): String(localized: "There is no \(arch) slice in \(path)")
        case .architectureAmbiguous(let arch, let path, let count): String(localized: "\(path) has \(count) \(arch) slices, so none can be chosen safely.")
        case .malformedMachO(let path, let reason): String(localized: "The Mach-O container is damaged: \(path) (\(reason))")
        case .missingUUID(let path, let arch): String(localized: "No \(arch) UUID was found in \(path)")
        case .uuidMismatch(let binary, let symbols, let arch): String(localized: "The \(arch) binary and dSYM UUIDs differ: \(binary) ≠ \(symbols)")
        case .outputAlreadyExists(let url): String(localized: "\(url.path) already exists. Choose another folder or turn on Replace Existing Results.")
        case .unsafeFileName(let name): String(localized: "Unsafe file name: \(name)")
        case .commitFailed(let message): String(localized: "Could not move the finished result into the output folder: \(message)")
        }
    }
}
