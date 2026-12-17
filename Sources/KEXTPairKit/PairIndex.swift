import Foundation
import KEXTPairCore

/// `<output>/<before>-<after>/index.json`: every component extracted into the pair folder, and every one skipped,
/// across all runs. A later run replaces the entries of the components it extracted or skipped again.
package struct PairIndex: Codable, Equatable, Sendable {
    package static let fileName = "index.json"

    package struct Build: Codable, Equatable, Sendable {
        package let version, build, source: String
        package let platformFamily: String?
    }

    /// Paths are relative to the pair folder.
    package struct Side: Codable, Equatable, Sendable {
        package let uuid, binary, symbols: String
    }

    package struct Item: Codable, Equatable, Sendable {
        package let name, displayName: String
        package let kind: ComponentKind
        package let status: ChangeStatus
        package let bundlePath, architecture: String
        package let before, after: Side
    }

    package struct Skipped: Codable, Equatable, Sendable {
        package let name, displayName: String
        package let kind: ComponentKind
        package let status: ChangeStatus
        /// `noSharedArchitecture` for Automatic, `architectureUnavailable` for an explicit choice.
        package let reason: String
        package let requestedArchitecture: String?
        package let availableArchitectures: [String]

        package init(_ component: KEXTSelectionOption, requested: String?, available: [String]) {
            (name, displayName, kind, status) = (component.folderName, component.displayName, component.kind, component.status)
            (reason, requestedArchitecture, availableArchitectures) = (requested == nil ? "noSharedArchitecture" : "architectureUnavailable", requested, available)
        }

        package var message: String {
            guard let requestedArchitecture else { return String(localized: "Skipped \(displayName): its two builds share no architecture.") }
            return availableArchitectures.isEmpty
                ? String(localized: "Skipped \(displayName): it has no \(requestedArchitecture) slice in both builds.")
                : String(localized: "Skipped \(displayName): it has no \(requestedArchitecture) slice in both builds, only \(availableArchitectures.joined(separator: ", ")).")
        }
    }

    package let formatVersion: Int
    package let generatedAt: Date
    package let before, after: Build
    package let items: [Item]
    package let skipped: [Skipped]

    package static func folderName(before: String, after: String) -> String { safeFileName("\(before)-\(after)") }

    /// Merges one run into the pair folder's index.json.
    @discardableResult
    package static func record(_ summary: ExtractionSummary, before: KDKRelease, after: KDKRelease) throws -> PairIndex {
        let url = summary.directory.appendingPathComponent(fileName, isDirectory: false)
        func build(_ release: KDKRelease) -> Build {
            Build(version: release.version, build: release.build, source: release.origin, platformFamily: MacOSPlatform.familyName(for: release.version))
        }
        let previous = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(PairIndex.self, from: $0) }
            .flatMap { $0.before.build == before.build && $0.after.build == after.build ? $0 : nil }
        // An earlier result stays listed when this run skips the same component, because its files stay on disk.
        let extracted = Set(summary.extracted.map(\.name)), touched = extracted.union(summary.skipped.map(\.name))
        func order(_ a: (ComponentKind, String), _ b: (ComponentKind, String)) -> Bool {
            a.0 != b.0 ? a.0 == .kernel : a.1.localizedStandardCompare(b.1) == .orderedAscending
        }
        let index = PairIndex(
            formatVersion: PairExtractionManifest.currentFormatVersion, generatedAt: Date(), before: build(before), after: build(after),
            items: ((previous?.items ?? []).filter { !extracted.contains($0.name) } + summary.extracted).sorted { order(($0.kind, $0.name), ($1.kind, $1.name)) },
            skipped: ((previous?.skipped ?? []).filter { !touched.contains($0.name) } + summary.skipped).sorted { order(($0.kind, $0.name), ($1.kind, $1.name)) })
        try FileManager.default.createDirectory(at: summary.directory, withIntermediateDirectories: true)
        try encoder.encode(index).write(to: url, options: .atomic)
        return index
    }

    package static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        (encoder.outputFormatting, encoder.dateEncodingStrategy) = ([.prettyPrinted, .sortedKeys, .withoutEscapingSlashes], .iso8601)
        return encoder
    }

    package static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension PairIndex.Item {
    package init(_ component: KEXTSelectionOption, manifest: PairExtractionManifest) {
        func side(_ value: SideExtractionManifest) -> PairIndex.Side {
            let folder = "\(component.folderName)/\(value.side.rawValue)/"
            return PairIndex.Side(uuid: value.uuid, binary: folder + value.binaryFile, symbols: folder + value.symbolFile)
        }
        (name, displayName, kind, status) = (component.folderName, component.displayName, component.kind, component.status)
        (bundlePath, architecture, before, after) = (component.relativeBundlePath, manifest.architecture, side(manifest.before), side(manifest.after))
    }
}
