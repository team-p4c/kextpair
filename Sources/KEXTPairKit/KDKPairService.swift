import Foundation
import KEXTPairCore

package struct KDKReleaseOption: Identifiable, Hashable, Sendable {
    package let id, version, build: String
    package var downloadSizeBytes: Int64? = nil
    package var isAvailableLocally = false, isBeta = false
    package var catalogDate: String? = nil

    package var familyName: String? { MacOSPlatform.familyName(for: version) }
    package var platformFamily: String { MacOSPlatform.label(for: version) }
    package var train: BuildTrain { BuildTrain(build: build) }
    package var displayName: String {
        let name = MacOSPlatform.displayName(version: version, build: build)
        return isBeta ? String(localized: "\(name) · Beta") : name
    }
}

package enum ComponentKind: String, Codable, Hashable, Sendable { case kext, kernel }

/// How a component's binary differs between the two builds, from the size and CRC the signed BOMs record.
package enum ChangeStatus: String, Codable, Hashable, Sendable { case changed, identical, added, removed }

package enum KEXTSymbolKind: String, Codable, Hashable, Sendable { case dwarfDSYM, machOSymbolsOnly, mixed }

package struct KEXTSelectionOption: Identifiable, Hashable, Sendable {
    package let id, displayName, relativeBundlePath: String
    package let symbolKind: KEXTSymbolKind
    package var status: ChangeStatus = .changed
    package var kind: ComponentKind = .kext
    /// The folder name in the output; unique within the pair even on a case-insensitive volume.
    package var outputName: String? = nil
    /// The release kernel built for the SoC of this Mac.
    package var isHostKernel = false

    /// Only a component present in both builds can be extracted as a pair.
    package var isSelectable: Bool { status == .changed || status == .identical }
    package var folderName: String { outputName ?? safeFileName(displayName) }
}

package struct PreparedKDKPair: Identifiable, Hashable, Sendable {
    package let id = UUID().uuidString
    package let before, after: KDKReleaseOption
}

package enum ServiceStage: String, Sendable { case preparing, verifying, indexing, extractingPair, extractingBefore, extractingAfter, completed }

package struct ServiceProgress: Sendable {
    package let stage: ServiceStage, fractionCompleted: Double, message: String
    package init(stage: ServiceStage, fractionCompleted: Double, message: String) {
        (self.stage, self.fractionCompleted, self.message) = (stage, min(max(fractionCompleted, 0), 1), message)
    }
}

/// What one extraction wrote into the pair folder, and what it left out.
package struct ExtractionSummary: Equatable, Sendable {
    package let directory: URL
    package var extracted: [PairIndex.Item] = []
    package var skipped: [PairIndex.Skipped] = []
    package var downloadedBytes: Int64 = 0

    package init(directory: URL) { self.directory = directory }
}

/// The boundary between the window and the KDK engine, so tests can substitute a scripted service.
package protocol KDKPairServicing: Sendable {
    func fetchReleases(includeBetas: Bool, includeMirror: Bool) async throws -> [KDKReleaseOption]
    func importKDKDiskImages(_ urls: [URL], includeBetas: Bool) async throws -> [KDKReleaseOption]
    func preparePair(before: KDKReleaseOption, after: KDKReleaseOption,
                     progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> PreparedKDKPair
    /// Every KEXT and release kernel of either build, with how it changed.
    func components(in pair: PreparedKDKPair) async throws -> [KEXTSelectionOption]
    /// Extracts the components one at a time into `<outputDirectory>/<before>-<after>/<name>/`, choosing the
    /// slice per component. Components without the chosen slice are skipped and reported, not fatal.
    func extract(components: [KEXTSelectionOption], architecture: ArchitectureChoice, in pair: PreparedKDKPair, outputDirectory: URL,
                 overwrite: Bool, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> ExtractionSummary
}

/// Which slice to extract. Automatic is resolved for each component on its own.
package enum ArchitectureChoice: Hashable, Sendable {
    case automatic, specific(String)
    package static let menu: [ArchitectureChoice] = [.automatic, .specific("arm64e"), .specific("x86_64")]

    /// The slice to extract from a component whose builds share `shared`, or nil when there is none.
    package func resolve(in shared: [String]) -> String? {
        switch self {
        // Slices without a known name (shown as `cpu_0x…`) are offered only when chosen explicitly.
        case .automatic: ArchitectureOrder.sorted(shared).first { !$0.hasPrefix("cpu_") }
        case .specific(let architecture): shared.contains(architecture) ? architecture : nil
        }
    }

    package var requested: String? {
        if case .specific(let architecture) = self { return architecture }
        return nil
    }
}

/// Letters, digits, `.`, `_` and `-` only, so a name is always one safe path component.
package func safeFileName(_ name: String) -> String {
    let safe = String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" })
        .trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
    return safe.isEmpty ? "KEXT" : safe
}

/// Opens both KDKs in place (local file or HTTP ranges), verifies them, and reads only the selected components.
package actor KDKPairService: KDKPairServicing {
    private struct PairContext: Sendable {
        let id: String
        let before, after: KDKArchive
        var packaged: [String: (before: PackagedKEXT, after: PackagedKEXT)] = [:]
    }

    private let extractor = KDKExtractor(), downloaded = Tally(), hostKernel: String?
    private var releases: [String: KDKRelease] = [:], imported: [String: KDKRelease] = [:], context: PairContext?

    package init(hostKernel: String? = HostKernel.name) { self.hostKernel = hostKernel }

    package func fetchReleases(includeBetas: Bool, includeMirror: Bool) async throws -> [KDKReleaseOption] {
        let values = includeMirror ? try await KDKCatalog.fetchReleases(includePrereleases: includeBetas) : []
        try Task.checkCancellation()
        imported = imported.filter { FileManager.default.isReadableFile(atPath: $0.value.url.path) }
        releases = Dictionary(values.map { ($0.id, $0) }) { first, _ in first }.merging(imported) { _, local in local }
        return options(includeBetas: includeBetas)
    }

    package func importKDKDiskImages(_ urls: [URL], includeBetas: Bool) async throws -> [KDKReleaseOption] {
        for url in urls {
            try Task.checkCancellation()
            _ = try await importDiskImage(url)
        }
        return options(includeBetas: includeBetas)
    }

    /// Adds one local disk image and returns it as listed.
    package func importDiskImage(_ url: URL) async throws -> KDKReleaseOption {
        let release = try await KDKRelease.importedDiskImage(at: url)
        (imported[release.id], releases[release.id]) = (release, release)
        return Self.option(release)
    }

    private func options(includeBetas: Bool) -> [KDKReleaseOption] {
        releases.values.filter { includeBetas || !$0.isPrerelease }.sorted(by: KDKCatalog.newestFirst).map(Self.option)
    }

    private static func option(_ release: KDKRelease) -> KDKReleaseOption {
        KDKReleaseOption(id: release.id, version: release.version, build: release.build, downloadSizeBytes: release.fileSize,
                         isAvailableLocally: release.isLocalDiskImage, isBeta: release.isPrerelease, catalogDate: release.date)
    }

    /// Both KDKs are opened, signature-checked and indexed at the same time; progress never moves backward.
    package func preparePair(before: KDKReleaseOption, after: KDKReleaseOption,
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
        let pair = prepare(before: before, beforeArchive, after: after, afterArchive)
        let message = downloaded.since(start).map { String(localized: "Verified both KDKs after downloading \($0).") } ?? String(localized: "Verified both KDKs.")
        progress(ServiceProgress(stage: .indexing, fractionCompleted: 0.98, message: message))
        return pair
    }

    /// Makes two opened archives the prepared pair.
    func prepare(before: KDKReleaseOption, _ beforeArchive: KDKArchive, after: KDKReleaseOption, _ afterArchive: KDKArchive) -> PreparedKDKPair {
        let pair = PreparedKDKPair(before: before, after: after)
        context = PairContext(id: pair.id, before: beforeArchive, after: afterArchive)
        return pair
    }

    package func components(in pair: PreparedKDKPair) async throws -> [KEXTSelectionOption] {
        guard var current = context, current.id == pair.id else { throw PairServiceError.pairNotPrepared }
        func byID(_ kexts: [PackagedKEXT]) -> [String: PackagedKEXT] {
            Dictionary(kexts.map { ($0.id, $0) }) { $0.binaryArchivePath.count <= $1.binaryArchivePath.count ? $0 : $1 }
        }
        let beforeByID = byID(current.before.components), afterByID = byID(current.after.components)
        var options: [KEXTSelectionOption] = []
        for id in Set(beforeByID.keys).union(afterByID.keys) {
            let before = beforeByID[id], after = afterByID[id]
            guard let any = before ?? after else { continue }
            let status: ChangeStatus
            switch (before, after) {
            case let (before?, after?):
                // A KEXT whose executable was renamed cannot be paired.
                guard before.executableName == after.executableName else { continue }
                current.packaged[id] = (before, after)
                let old = current.before.fileInfo(before.binaryArchivePath), new = current.after.fileInfo(after.binaryArchivePath)
                status = old != nil && old?.size == new?.size && old?.checksum != nil && old?.checksum == new?.checksum ? .identical : .changed
            case (nil, _): status = .added
            case (_, nil): status = .removed
            }
            let kinds = Set([before, after].compactMap { $0?.symbolAvailability })
            let symbolKind: KEXTSymbolKind = kinds.count > 1 ? .mixed : kinds.first == .dwarfCompanion ? .dwarfDSYM : .machOSymbolsOnly
            options.append(KEXTSelectionOption(id: id, displayName: any.displayName, relativeBundlePath: any.bundlePath, symbolKind: symbolKind,
                                               status: status, kind: any.kind, isHostKernel: any.kind == .kernel && any.displayName == hostKernel))
        }
        // A name shared by several components, such as a plug-in and its parent, is replaced by the bundle path.
        let counts = Dictionary(options.map { (safeFileName($0.displayName).lowercased(), 1) }, uniquingKeysWith: +)
        options = options.map { option in
            var option = option
            let name = safeFileName(option.displayName)
            option.outputName = counts[name.lowercased()] == 1 ? name : safeFileName(option.relativeBundlePath.replacingOccurrences(of: "/", with: "_"))
            return option
        }.sorted {
            if $0.kind != $1.kind { return $0.kind == .kernel }
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.relativeBundlePath < $1.relativeBundlePath : order == .orderedAscending
        }
        if context?.id == pair.id { context?.packaged = current.packaged }
        return options
    }

    package func extract(components: [KEXTSelectionOption], architecture choice: ArchitectureChoice, in pair: PreparedKDKPair, outputDirectory: URL,
                         overwrite: Bool, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> ExtractionSummary {
        guard let current = context, current.id == pair.id else { throw PairServiceError.pairNotPrepared }
        let directory = outputDirectory.standardizedFileURL.appendingPathComponent(PairIndex.folderName(before: pair.before.build, after: pair.after.build), isDirectory: true)
        let start = downloaded.bytes(0), total = Double(max(components.count, 1))
        var summary = ExtractionSummary(directory: directory)
        let ordered = components.sorted {
            current.before.payloadOrder(current.packaged[$0.id]?.before.binaryArchivePath ?? "") < current.before.payloadOrder(current.packaged[$1.id]?.before.binaryArchivePath ?? "")
        }
        do {
            for (index, component) in ordered.enumerated() {
                try Task.checkCancellation()
                guard component.isSelectable, let packaged = current.packaged[component.id] else { throw PairServiceError.componentNotFound }
                let counter = "[\(index + 1)/\(components.count)] "
                let report: @Sendable (ServiceStage, Double, String) -> Void = { stage, fraction, message in
                    progress(ServiceProgress(stage: stage, fractionCompleted: (Double(index) + fraction) / total, message: counter + message))
                }
                report(.extractingPair, 0, String(localized: "Reading \(component.displayName) from both builds…"))
                let kext = try await read(packaged, from: current)
                let shared = try await extractor.commonArchitectures(for: kext)
                guard let architecture = choice.resolve(in: shared) else {
                    summary.skipped.append(PairIndex.Skipped(component, requested: choice.requested, available: shared))
                    report(.extractingPair, 1, summary.skipped[summary.skipped.count - 1].message)
                    continue
                }
                let result = try await extractor.extract(PairExtractionRequest(
                    pair: kext, architecture: architecture, outputDirectory: directory.appendingPathComponent(component.folderName, isDirectory: true),
                    overwriteExisting: overwrite)) { event in
                    let stage: ServiceStage = switch event.phase {
                    case .preparing, .finishing, .verifying: .extractingPair
                    case .extractingBefore: .extractingBefore
                    case .extractingAfter: .extractingAfter
                    case .completed: .completed
                    }
                    report(stage, 0.5 + event.fractionCompleted * 0.5, event.message)
                }
                summary.extracted.append(PairIndex.Item(component, manifest: result.manifest))
            }
        } catch {
            // What is already on disk stays listed, whatever stopped the run.
            summary.downloadedBytes = downloaded.bytes(0) - start
            if !summary.extracted.isEmpty || !summary.skipped.isEmpty { _ = try? PairIndex.record(summary, before: current.before.release, after: current.after.release) }
            throw error
        }
        summary.downloadedBytes = downloaded.bytes(0) - start
        try PairIndex.record(summary, before: current.before.release, after: current.after.release)
        return summary
    }

    /// Reads one component from both payloads at once; nothing is kept once it is written.
    private func read(_ packaged: (before: PackagedKEXT, after: PackagedKEXT), from current: PairContext) async throws -> KEXTPair {
        async let beforeRead = current.before.read(Set([packaged.before.binaryArchivePath, packaged.before.dwarfArchivePath].compactMap { $0 }))
        async let afterRead = current.after.read(Set([packaged.after.binaryArchivePath, packaged.after.dwarfArchivePath].compactMap { $0 }))
        let (beforeData, afterData) = try await (beforeRead, afterRead)
        return KEXTPair(id: packaged.before.id, before: try Self.source(packaged.before, beforeData, current.before.release),
                        after: try Self.source(packaged.after, afterData, current.after.release))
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

/// The release kernel in a KDK that matches this Mac.
package enum HostKernel {
    package static let name: String? = kernelName(fromVersion: sysctlString("kern.version"))

    /// `kernel.release.t8152` for a version string ending in `/RELEASE_ARM64_T8152`, `kernel` for an Intel Mac.
    package static func kernelName(fromVersion version: String?) -> String? {
        guard let tag = version?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/").last else { return nil }
        let parts = tag.split(separator: "_")
        if parts.count >= 3, parts[1] == "X86", parts[2] == "64" { return "kernel" }
        guard parts.count >= 3, parts[1] == "ARM64" else { return nil }
        let soc = parts[2...].joined(separator: "_").lowercased()
        return soc.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? "kernel.release." + soc : nil
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}
