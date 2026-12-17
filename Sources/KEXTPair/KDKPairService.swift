import Foundation
import KEXTPairCore

struct KDKReleaseOption: Identifiable, Hashable, Sendable {
    let id, version, build: String
    var downloadSizeBytes: Int64? = nil
    var isAvailableLocally = false, isBeta = false
    var catalogDate: String? = nil

    var familyName: String? { MacOSPlatform.familyName(for: version) }
    var platformFamily: String { MacOSPlatform.label(for: version) }
    var displayName: String {
        let name = MacOSPlatform.displayName(version: version, build: build)
        return isBeta ? String(localized: "\(name) · Beta") : name
    }
}

enum KEXTSymbolKind: String, Hashable, Sendable { case dwarfDSYM, machOSymbolsOnly, mixed }

struct KEXTSelectionOption: Identifiable, Hashable, Sendable { let id, displayName, relativeBundlePath: String, symbolKind: KEXTSymbolKind }

struct PreparedKDKPair: Identifiable, Hashable, Sendable {
    let id = UUID().uuidString
    let before, after: KDKReleaseOption
}

enum ServiceStage: String, Sendable { case preparing, verifying, indexing, extractingPair, extractingBefore, extractingAfter, completed }

struct ServiceProgress: Sendable {
    let stage: ServiceStage, fractionCompleted: Double, message: String
    init(stage: ServiceStage, fractionCompleted: Double, message: String) { (self.stage, self.fractionCompleted, self.message) = (stage, min(max(fractionCompleted, 0), 1), message) }
}

/// The boundary between the window and the KDK engine, so tests can substitute a scripted service.
protocol KDKPairServicing: Sendable {
    func fetchReleases(includeBetas: Bool, includeMirror: Bool) async throws -> [KDKReleaseOption]
    func importKDKDiskImages(_ urls: [URL], includeBetas: Bool) async throws -> [KDKReleaseOption]
    func preparePair(before: KDKReleaseOption, after: KDKReleaseOption,
                     progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> PreparedKDKPair
    func components(in pair: PreparedKDKPair) async throws -> [KEXTSelectionOption]
    /// Architectures present in both builds of every component.
    func architectures(for components: [KEXTSelectionOption], in pair: PreparedKDKPair) async throws -> [String]
    /// Writes one result per component; several components each get a numbered folder below `outputDirectory`.
    func extract(components: [KEXTSelectionOption], architecture: String, in pair: PreparedKDKPair, outputDirectory: URL,
                 overwrite: Bool, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> URL
}

/// Which slice to extract; resolved once the selected KEXTs are read from both payloads.
enum ArchitectureChoice: Hashable, Sendable {
    case automatic, specific(String)
    static let menu: [ArchitectureChoice] = [.automatic, .specific("arm64e"), .specific("x86_64")]

    func resolve(in shared: [String]) throws -> String {
        switch self {
        case .automatic:
            // Slices without a known name (shown as `cpu_0x…`) are offered only when chosen explicitly.
            guard let first = ArchitectureOrder.sorted(shared).first(where: { !$0.hasPrefix("cpu_") }) else { throw ArchitectureChoiceError.nothingShared }
            return first
        case .specific(let architecture):
            guard shared.contains(architecture) else { throw ArchitectureChoiceError.notShared(architecture, shared: ArchitectureOrder.sorted(shared)) }
            return architecture
        }
    }
}

enum ArchitectureChoiceError: LocalizedError, Equatable {
    case nothingShared, notShared(String, shared: [String])
    var errorDescription: String? {
        switch self {
        case .nothingShared: String(localized: "The selected KEXTs share no architecture across both builds.")
        case .notShared(let architecture, let shared) where shared.isEmpty:
            String(localized: "The selected KEXTs have no \(architecture) slice in both builds.")
        case .notShared(let architecture, let shared):
            String(localized: "The selected KEXTs have no \(architecture) slice in both builds. Both builds have \(shared.joined(separator: ", ")). Choose one of those, or Automatic.")
        }
    }
}

func componentDirectoryName(_ component: KEXTSelectionOption, index: Int) -> String {
    let safe = String(component.displayName.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "-" })
        .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
    return String(format: "%02d-%@", index + 1, safe.isEmpty ? "KEXT" : safe)
}

/// Opens both KDKs in place (local file or HTTP ranges), verifies them, and reads only the selected KEXTs.
actor KDKPairService: KDKPairServicing {
    private struct PairContext: Sendable {
        let id: String
        let before, after: KDKArchive
        var packaged: [String: (before: PackagedKEXT, after: PackagedKEXT)] = [:], extracted: [String: KEXTPair] = [:]
    }

    private let extractor = KDKExtractor(), downloaded = Tally()
    private var releases: [String: KDKRelease] = [:], imported: [String: KDKRelease] = [:], context: PairContext?

    func fetchReleases(includeBetas: Bool, includeMirror: Bool) async throws -> [KDKReleaseOption] {
        let values = includeMirror ? try await KDKCatalog.fetchReleases(includePrereleases: includeBetas) : []
        try Task.checkCancellation()
        imported = imported.filter { FileManager.default.isReadableFile(atPath: $0.value.url.path) }
        releases = Dictionary(values.map { ($0.id, $0) }) { first, _ in first }.merging(imported) { _, local in local }
        return options(includeBetas: includeBetas)
    }

    func importKDKDiskImages(_ urls: [URL], includeBetas: Bool) async throws -> [KDKReleaseOption] {
        for url in urls {
            try Task.checkCancellation()
            let release = try KDKRelease.importedDiskImage(at: url)
            (imported[release.id], releases[release.id]) = (release, release)
        }
        return options(includeBetas: includeBetas)
    }

    private func options(includeBetas: Bool) -> [KDKReleaseOption] {
        releases.values.filter { includeBetas || !$0.isPrerelease }.sorted(by: KDKCatalog.newestFirst).map {
            KDKReleaseOption(id: $0.id, version: $0.version, build: $0.build, downloadSizeBytes: $0.fileSize,
                             isAvailableLocally: $0.isLocalDiskImage, isBeta: $0.isPrerelease, catalogDate: $0.date)
        }
    }

    /// Both KDKs are opened, signature-checked and indexed at the same time; progress never moves backward.
    func preparePair(before: KDKReleaseOption, after: KDKReleaseOption,
                     progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> PreparedKDKPair {
        guard let beforeRelease = releases[before.id], let afterRelease = releases[after.id] else { throw PairServiceError.releaseNotFound }
        context = nil
        progress(ServiceProgress(stage: .preparing, fractionCompleted: 0.01,
                                 message: String(localized: "Reading only package metadata from both KDKs. Nothing is installed on your system.")))
        let merged = Tally(), start = downloaded.bytes(0)
        let report: @Sendable (PairSide, ServiceStage, Double, String) -> Void = { side, stage, fraction, message in
            merged.progress(side, fraction) { progress(ServiceProgress(stage: stage, fractionCompleted: 0.01 + $0 * 0.95, message: message)) }
        }
        async let opening = KDKArchive.open(beforeRelease, counter: { [downloaded] in downloaded.add($0) }) { report(.before, $0, $1, $2) }
        async let closing = KDKArchive.open(afterRelease, counter: { [downloaded] in downloaded.add($0) }) { report(.after, $0, $1, $2) }
        let (beforeArchive, afterArchive) = try await (opening, closing)
        try Task.checkCancellation()
        let pair = PreparedKDKPair(before: before, after: after)
        context = PairContext(id: pair.id, before: beforeArchive, after: afterArchive)
        let message = downloaded.since(start).map { String(localized: "Verified both KDKs after downloading \($0).") } ?? String(localized: "Verified both KDKs.")
        progress(ServiceProgress(stage: .indexing, fractionCompleted: 0.98, message: message))
        return pair
    }

    /// KEXTs at the same bundle path, with the same executable, in both builds.
    func components(in pair: PreparedKDKPair) async throws -> [KEXTSelectionOption] {
        guard var current = context, current.id == pair.id else { throw PairServiceError.pairNotPrepared }
        func byID(_ kexts: [PackagedKEXT]) -> [String: PackagedKEXT] {
            Dictionary(kexts.map { ($0.id, $0) }) { $0.binaryArchivePath.count <= $1.binaryArchivePath.count ? $0 : $1 }
        }
        let afterByID = byID(current.after.components)
        let options = byID(current.before.components).compactMap { id, before -> KEXTSelectionOption? in
            guard let after = afterByID[id], before.executableName == after.executableName else { return nil }
            current.packaged[id] = (before, after)
            let kind: KEXTSymbolKind = before.symbolAvailability != after.symbolAvailability ? .mixed
                : before.symbolAvailability == .dwarfCompanion ? .dwarfDSYM : .machOSymbolsOnly
            return KEXTSelectionOption(id: id, displayName: before.displayName, relativeBundlePath: before.bundlePath, symbolKind: kind)
        }.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.relativeBundlePath < $1.relativeBundlePath : order == .orderedAscending
        }
        if context?.id == pair.id { context?.packaged = current.packaged }
        return options
    }

    func architectures(for components: [KEXTSelectionOption], in pair: PreparedKDKPair) async throws -> [String] {
        var common: Set<String>?
        for kext in try await readKEXTs(components.map(\.id), pair: pair, progress: nil).values {
            let values = Set(try await extractor.commonArchitectures(for: kext))
            common = common.map { $0.intersection(values) } ?? values
        }
        return ArchitectureOrder.sorted(common ?? [])
    }

    func extract(components: [KEXTSelectionOption], architecture: String, in pair: PreparedKDKPair, outputDirectory: URL,
                 overwrite: Bool, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> URL {
        let kexts = try await readKEXTs(components.map(\.id), pair: pair, progress: progress), total = Double(components.count)
        for (index, component) in components.enumerated() {
            try Task.checkCancellation()
            guard let kext = kexts[component.id] else { throw PairServiceError.componentNotFound }
            let destination = total == 1 ? outputDirectory : outputDirectory.appendingPathComponent(componentDirectoryName(component, index: index), isDirectory: true)
            _ = try await extractor.extract(PairExtractionRequest(pair: kext, architecture: architecture, outputDirectory: destination, overwriteExisting: overwrite)) { event in
                let stage: ServiceStage = switch event.phase {
                case .preparing, .finishing, .verifying: .preparing
                case .extractingBefore: .extractingBefore
                case .extractingAfter: .extractingAfter
                case .completed: .completed
                }
                progress(ServiceProgress(stage: stage, fractionCompleted: (Double(index) + 0.3 + event.fractionCompleted * 0.7) / total,
                                         message: total == 1 ? event.message : "[\(index + 1)/\(components.count)] \(event.message)"))
            }
        }
        return outputDirectory
    }

    /// Reads the selected KEXTs from both payloads at once; each KEXT is read once per prepared pair.
    private func readKEXTs(_ ids: [String], pair: PreparedKDKPair, progress: (@Sendable (ServiceProgress) -> Void)?) async throws -> [String: KEXTPair] {
        try Task.checkCancellation()
        guard let current = context, current.id == pair.id else { throw PairServiceError.pairNotPrepared }
        let missing = try Set(ids).filter { current.extracted[$0] == nil }.map { id in
            guard let packaged = current.packaged[id] else { throw PairServiceError.componentNotFound }
            return (id: id, before: packaged.before, after: packaged.after)
        }
        var extracted = current.extracted
        if !missing.isEmpty {
            progress?(ServiceProgress(stage: .extractingPair, fractionCompleted: 0.02, message: String(localized: "Reading \(missing.count) KEXTs from both payloads at once…")))
            let start = downloaded.bytes(0)
            let beforePaths = Set(missing.flatMap { [$0.before.binaryArchivePath, $0.before.dwarfArchivePath].compactMap { $0 } })
            let afterPaths = Set(missing.flatMap { [$0.after.binaryArchivePath, $0.after.dwarfArchivePath].compactMap { $0 } })
            async let beforeRead = current.before.read(beforePaths)
            async let afterRead = current.after.read(afterPaths)
            let (beforeData, afterData) = try await (beforeRead, afterRead)
            for kext in missing {
                extracted[kext.id] = KEXTPair(id: kext.id, before: try Self.source(kext.before, beforeData, current.before.release),
                                              after: try Self.source(kext.after, afterData, current.after.release))
            }
            if context?.id == pair.id { context?.extracted = extracted }
            let message = downloaded.since(start).map { String(localized: "Read and checked \(missing.count) KEXTs after downloading \($0).") }
            progress?(ServiceProgress(stage: .extractingPair, fractionCompleted: 0.28, message: message ?? String(localized: "Read and checked \(missing.count) KEXTs.")))
        }
        return try ids.reduce(into: [:]) { result, id in
            guard let kext = extracted[id] else { throw PairServiceError.componentNotFound }
            result[id] = kext
        }
    }

    private static func source(_ kext: PackagedKEXT, _ files: [String: Data], _ release: KDKRelease) throws -> KEXTSource {
        guard let binary = files[kext.binaryArchivePath] else { throw PairServiceError.componentNotFound }
        return KEXTSource(version: release.version, build: release.build, origin: release.origin, bundlePath: kext.bundlePath,
                          displayName: kext.displayName, executableName: kext.executableName, binaryData: binary, dwarfData: kext.dwarfArchivePath.flatMap { files[$0] })
    }
}

/// Thread-safe counters: bytes downloaded over HTTP, and per-side progress merged so it never moves backward.
private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0, fractions: [PairSide: Double] = [:], published = 0.0

    func add(_ count: Int64) { _ = bytes(count) }
    func bytes(_ count: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        total += count
        return total
    }
    /// Bytes downloaded since `start`, or nil when nothing came over the network.
    func since(_ start: Int64) -> String? { bytes(0) > start ? ByteCountFormatter.string(fromByteCount: bytes(0) - start, countStyle: .file) : nil }

    /// Publishes under the lock, so an older update can never be delivered after a newer one.
    func progress(_ side: PairSide, _ fraction: Double, publish: (Double) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        fractions[side] = max(fractions[side] ?? 0, fraction)
        published = max(published, ((fractions[.before] ?? 0) + (fractions[.after] ?? 0)) / 2)
        publish(published)
    }
}

private enum PairServiceError: LocalizedError {
    case releaseNotFound, pairNotPrepared, componentNotFound
    var errorDescription: String? {
        switch self {
        case .releaseNotFound: String(localized: "The selected KDK is no longer in the catalog. Refresh the list and try again.")
        case .pairNotPrepared: String(localized: "The KDK pair is not prepared.")
        case .componentNotFound: String(localized: "The selected KEXT is not present in both KDKs.")
        }
    }
}
