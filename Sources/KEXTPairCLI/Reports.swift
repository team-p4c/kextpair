import Foundation
import KEXTPairCore
import KEXTPairKit

/// The JSON `kextpair` prints with `--json`. Field names are stable; new fields may be added.
struct ReleaseInfo: Codable, Equatable {
    let build, version: String
    let platformFamily: String?
    /// The device-specific train prefix, such as `26B7`, or nil for the main train.
    let train: String?
    let beta, local: Bool
    let sizeBytes: Int64?
    let listed: String?

    init(_ option: KDKReleaseOption) {
        (build, version, platformFamily, train) = (option.build, option.version, option.familyName, option.train.prefix)
        (beta, local, sizeBytes, listed) = (option.isBeta, option.isAvailableLocally, option.downloadSizeBytes, ReleaseComparison.catalogDay(option.catalogDate))
    }
}

struct ComponentInfo: Codable, Equatable {
    let name, displayName, bundlePath: String
    let kind: ComponentKind
    let status: ChangeStatus
    let symbols: KEXTSymbolKind
    let hostKernel: Bool

    init(_ option: KEXTSelectionOption) {
        (name, displayName, bundlePath, kind) = (option.folderName, option.displayName, option.relativeBundlePath, option.kind)
        (status, symbols, hostKernel) = (option.status, option.symbolKind, option.isHostKernel)
    }
}

struct StatusCounts: Codable, Equatable {
    var total = 0, changed = 0, identical = 0, added = 0, removed = 0

    init(_ components: [KEXTSelectionOption]) {
        total = components.count
        for component in components {
            switch component.status {
            case .changed: changed += 1
            case .identical: identical += 1
            case .added: added += 1
            case .removed: removed += 1
            }
        }
    }
}

struct ChangedReport: Codable, Equatable {
    let before, after: ReleaseInfo
    let kexts, kernels: StatusCounts
    let warnings: [String]
    /// Every KEXT and kernel of either build, kernels first.
    let components: [ComponentInfo]

    init(before: KDKReleaseOption, after: KDKReleaseOption, components: [KEXTSelectionOption]) {
        (self.before, self.after) = (ReleaseInfo(before), ReleaseInfo(after))
        (kexts, kernels) = (StatusCounts(components.filter { $0.kind == .kext }), StatusCounts(components.filter { $0.kind == .kernel }))
        warnings = ReleaseComparison.warnings(from: before, to: after)
        self.components = components.map(ComponentInfo.init)
    }

    var text: String {
        var lines = ["\(before.build) -> \(after.build)"]
        lines += warnings.map { "warning: \($0)" }
        lines.append(kexts.changed + kexts.added + kexts.removed == 0
                     ? "The two builds have identical KEXTs (\(kexts.total))."
                     : "\(kexts.changed) of \(kexts.total) KEXTs changed, \(kexts.added) added, \(kexts.removed) removed.")
        if kernels.total > 0 { lines.append("\(kernels.changed) of \(kernels.total) release kernels changed.") }
        let width = components.map(\.displayName.count).max() ?? 0
        for component in components where component.status != .identical {
            let host = component.hostKernel ? "  (this Mac)" : ""
            lines.append("\(component.status.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0))"
                         + "\(component.displayName.padding(toLength: width + 2, withPad: " ", startingAt: 0))\(component.bundlePath)\(host)")
        }
        return lines.joined(separator: "\n")
    }
}

struct ExtractReport: Codable, Equatable {
    let directory: String
    let extracted: [PairIndex.Item]
    let skipped: [PairIndex.Skipped]
    let downloadedBytes: Int64

    init(_ summary: ExtractionSummary) {
        (directory, extracted, skipped, downloadedBytes) = (summary.directory.path, summary.extracted, summary.skipped, summary.downloadedBytes)
    }

    var text: String {
        var lines = ["Extracted \(extracted.count) into \(directory)"]
        lines += extracted.map { "  \($0.name) (\($0.architecture), \($0.status.rawValue))" }
        lines += skipped.map { "  \($0.message)" }
        if downloadedBytes > 0 { lines.append("Downloaded \(ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)).") }
        return lines.joined(separator: "\n")
    }
}

enum ReleaseList {
    static func text(_ releases: [KDKReleaseOption]) -> String {
        let rows = releases.map { release -> [String] in
            let size = release.downloadSizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
            let notes = [release.isBeta ? "beta" : nil, release.isAvailableLocally ? "local" : nil].compactMap { $0 }.joined(separator: ", ")
            return [release.build, release.version, release.train.prefix.map { "\($0)xxx" } ?? "main", size, notes]
        }
        let header = ["BUILD", "VERSION", "TRAIN", "SIZE", "NOTES"]
        let widths = (0..<header.count).map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
        return ([header] + rows).map { row in
            zip(row, widths).map { $0.padding(toLength: $1 + 2, withPad: " ", startingAt: 0) }.joined().trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }
}

enum JSONOutput {
    static func encode(_ value: some Encodable) throws -> String {
        let encoder = PairIndex.encoder
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
