import Foundation
import KEXTPairCore
import XCTest
@testable import KEXTPairKit

final class PairServiceTests: XCTestCase {
    private let ext = "./System/Library/Extensions/", kernels = "./System/Library/Kernels/"

    func testComponentsReportHowEachChangedWithKernelsFirstAndUniqueFolderNames() async throws {
        let (service, pair, _) = try await preparedPair()
        let all = try await service.components(in: pair)
        let byName = Dictionary(all.map { ($0.relativeBundlePath, $0) }, uniquingKeysWith: { first, _ in first })

        XCTAssertEqual(all.prefix(2).map(\.displayName), ["kernel.release.t6000", "kernel.release.t8152"])
        XCTAssertEqual(all.prefix(2).map(\.kind), [.kernel, .kernel])
        XCTAssertEqual(all.filter(\.isHostKernel).map(\.displayName), ["kernel.release.t8152"])
        XCTAssertEqual(byName["System/Library/Kernels/kernel.release.t6000"]?.status, .identical)
        XCTAssertEqual(byName["System/Library/Kernels/kernel.release.t8152"]?.status, .changed)
        XCTAssertEqual(byName["Universal.kext"]?.status, .changed)
        XCTAssertEqual(byName["IntelOnly.kext"]?.status, .changed)
        XCTAssertEqual(byName["Same.kext"]?.status, .identical)
        XCTAssertEqual(byName["Gone.kext"]?.status, .removed)
        XCTAssertEqual(byName["New.kext"]?.status, .added)
        XCTAssertFalse(byName["New.kext"]?.isSelectable ?? true)
        XCTAssertFalse(byName["Gone.kext"]?.isSelectable ?? true)
        XCTAssertEqual(byName["Universal.kext"]?.symbolKind, .dwarfDSYM)
        XCTAssertEqual(byName["IntelOnly.kext"]?.symbolKind, .machOSymbolsOnly)
        // Two KEXTs share a name, so both folders are named after their bundle paths instead.
        XCTAssertEqual(Set(all.filter { $0.displayName == "Dup" }.map(\.folderName)), ["Dup.kext", "Parent.kext_Contents_PlugIns_Dup.kext"])
        XCTAssertEqual(Set(all.map { $0.folderName.lowercased() }).count, all.count)
    }

    /// 1.0.0 intersected the slices of every selected KEXT and used one architecture for all of them,
    /// so selecting an Intel-only KEXT silently turned every other KEXT into its x86_64 slice.
    func testAutomaticArchitectureIsChosenForEachKEXT() async throws {
        let (service, pair, output) = try await preparedPair()
        let all = try await service.components(in: pair)
        let selection = all.filter { ["Universal", "IntelOnly"].contains($0.displayName) }
        let summary = try await service.extract(components: selection, architecture: .automatic, in: pair, outputDirectory: output,
                                                overwrite: false) { _ in }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: summary.extracted.map { ($0.name, $0.architecture) }), ["Universal": "arm64e", "IntelOnly": "x86_64"])
        XCTAssertTrue(summary.skipped.isEmpty)
        let manifest = try JSONDecoder.iso.decode(PairExtractionManifest.self, from: Data(contentsOf: summary.directory.appendingPathComponent("Universal/manifest.json")))
        XCTAssertEqual(manifest.architecture, "arm64e")
        XCTAssertEqual(manifest.formatVersion, 3)
    }

    func testExplicitArchitectureSkipsKEXTsThatLackItAndRecordsWhy() async throws {
        let (service, pair, output) = try await preparedPair()
        let all = try await service.components(in: pair)
        let selection = all.filter { ["Universal", "IntelOnly"].contains($0.displayName) }
        let summary = try await service.extract(components: selection, architecture: .specific("arm64e"), in: pair, outputDirectory: output,
                                                overwrite: false) { _ in }
        XCTAssertEqual(summary.extracted.map(\.name), ["Universal"])
        XCTAssertEqual(summary.skipped.map(\.name), ["IntelOnly"])
        XCTAssertEqual(summary.skipped.first?.reason, "architectureUnavailable")
        XCTAssertEqual(summary.skipped.first?.availableArchitectures, ["x86_64"])
        XCTAssertEqual(summary.skipped.first?.message, "Skipped IntelOnly: it has no arm64e slice in both builds, only x86_64.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: summary.directory.appendingPathComponent("IntelOnly").path))

        let index = try PairIndex.decoder.decode(PairIndex.self, from: Data(contentsOf: summary.directory.appendingPathComponent("index.json")))
        XCTAssertEqual(index.skipped.map(\.name), ["IntelOnly"])
        XCTAssertEqual(index.items.map(\.name), ["Universal"])
    }

    func testOutputLayoutHasThinBinariesNextToRealDSYMBundles() async throws {
        let (service, pair, output) = try await preparedPair()
        let all = try await service.components(in: pair)
        let selection = all.filter { ["Universal", "IntelOnly", "kernel.release.t8152"].contains($0.displayName) }
        let summary = try await service.extract(components: selection, architecture: .automatic, in: pair, outputDirectory: output,
                                                overwrite: false) { _ in }
        let root = output.appendingPathComponent("26B123-26B131", isDirectory: true)
        XCTAssertEqual(summary.directory, root.standardizedFileURL)
        let files = Set(try FileManager.default.subpathsOfDirectory(atPath: root.path).filter {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path, isDirectory: &directory) && !directory.boolValue
        })
        var expected: Set<String> = ["index.json"]
        for side in ["before", "after"] {
            expected.formUnion([
                "Universal/manifest.json", "Universal/\(side)/manifest.json", "Universal/\(side)/Universal",
                "Universal/\(side)/Universal.dSYM/Contents/Info.plist", "Universal/\(side)/Universal.dSYM/Contents/Resources/DWARF/Universal",
                "IntelOnly/manifest.json", "IntelOnly/\(side)/manifest.json", "IntelOnly/\(side)/IntelOnly", "IntelOnly/\(side)/IntelOnly.symbols.txt",
                "kernel.release.t8152/manifest.json", "kernel.release.t8152/\(side)/manifest.json", "kernel.release.t8152/\(side)/kernel.release.t8152",
                "kernel.release.t8152/\(side)/kernel.release.t8152.dSYM/Contents/Info.plist",
                "kernel.release.t8152/\(side)/kernel.release.t8152.dSYM/Contents/Resources/DWARF/kernel.release.t8152",
            ])
        }
        XCTAssertEqual(files, expected)
        // Thin slices: the binary and its DWARF share the UUID of the chosen slice.
        let binary = try MachOContainer.inspect(Data(contentsOf: root.appendingPathComponent("Universal/after/Universal")))
        let dwarf = try MachOContainer.inspect(Data(contentsOf: root.appendingPathComponent("Universal/after/Universal.dSYM/Contents/Resources/DWARF/Universal")))
        XCTAssertEqual(binary.map(\.architecture), ["arm64e"])
        XCTAssertEqual(binary.map(\.uuid), dwarf.map(\.uuid))
        let info = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Universal/after/Universal.dSYM/Contents/Info.plist")))
        XCTAssertEqual(info["CFBundlePackageType"] as? String, "dSYM")

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("index.json"))) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["formatVersion", "generatedAt", "before", "after", "items", "skipped"])
        XCTAssertEqual(json["formatVersion"] as? Int, 3)
        let items = try XCTUnwrap(json["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["name"] as? String }, ["kernel.release.t8152", "IntelOnly", "Universal"])
        let universal = try XCTUnwrap(items.last)
        XCTAssertEqual(Set(universal.keys), ["name", "displayName", "kind", "status", "bundlePath", "architecture", "before", "after"])
        XCTAssertEqual((universal["after"] as? [String: String])?["binary"], "Universal/after/Universal")
        XCTAssertEqual((universal["after"] as? [String: String])?["symbols"], "Universal/after/Universal.dSYM/Contents/Resources/DWARF/Universal")
        XCTAssertEqual((universal["after"] as? [String: String])?["uuid"], "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")
        XCTAssertEqual(universal["status"] as? String, "changed")
        XCTAssertEqual((json["before"] as? [String: Any])?["build"] as? String, "26B123")
    }

    func testLaterRunsMergeIntoTheIndexAndExistingResultsNeedReplace() async throws {
        let (service, pair, output) = try await preparedPair()
        let all = try await service.components(in: pair)
        let universal = try XCTUnwrap(all.first { $0.displayName == "Universal" }), same = try XCTUnwrap(all.first { $0.displayName == "Same" })
        _ = try await service.extract(components: [universal], architecture: .automatic, in: pair, outputDirectory: output, overwrite: false) { _ in }
        let second = try await service.extract(components: [same], architecture: .automatic, in: pair, outputDirectory: output, overwrite: false) { _ in }
        func index() throws -> PairIndex { try PairIndex.decoder.decode(PairIndex.self, from: Data(contentsOf: second.directory.appendingPathComponent("index.json"))) }
        XCTAssertEqual(try index().items.map(\.name), ["Same", "Universal"])
        XCTAssertEqual(try index().items.first?.status, .identical)

        do {
            _ = try await service.extract(components: [universal], architecture: .specific("x86_64"), in: pair, outputDirectory: output, overwrite: false) { _ in }
            XCTFail("An existing result was replaced without Replace")
        } catch KDKExtractorError.outputAlreadyExists {}
        XCTAssertEqual(try index().items.first { $0.name == "Universal" }?.architecture, "arm64e")

        _ = try await service.extract(components: [universal], architecture: .specific("x86_64"), in: pair, outputDirectory: output, overwrite: true) { _ in }
        XCTAssertEqual(try index().items.map(\.name), ["Same", "Universal"])
        XCTAssertEqual(try index().items.first { $0.name == "Universal" }?.architecture, "x86_64")

        // Skipping a component later keeps its earlier result listed, because its files are still there.
        _ = try await service.extract(components: [universal], architecture: .specific("arm64"), in: pair, outputDirectory: output, overwrite: true) { _ in }
        XCTAssertEqual(try index().items.map(\.name), ["Same", "Universal"])
        XCTAssertEqual(try index().skipped.map(\.name), ["Universal"])
        _ = try await service.extract(components: [universal], architecture: .automatic, in: pair, outputDirectory: output, overwrite: true) { _ in }
        XCTAssertEqual(try index().skipped, [])
    }

    func testProgressCountsComponentsAndNeverMovesBackward() async throws {
        let (service, pair, output) = try await preparedPair()
        let all = try await service.components(in: pair)
        let selection = all.filter { ["Universal", "IntelOnly", "Same"].contains($0.displayName) }
        let updates = Updates()
        _ = try await service.extract(components: selection, architecture: .automatic, in: pair, outputDirectory: output, overwrite: false) { updates.append($0) }
        let values = updates.values
        XCTAssertTrue(values.contains { $0.message.hasPrefix("[1/3] ") })
        XCTAssertTrue(values.contains { $0.message.hasPrefix("[3/3] ") })
        XCTAssertEqual(values.map(\.fractionCompleted), values.map(\.fractionCompleted).sorted())
        XCTAssertEqual(values.last?.fractionCompleted ?? 0, 1, accuracy: 0.001)
    }

    // MARK: - Fixture

    /// 26B123 → 26B131: a universal KEXT and an Intel-only KEXT that changed, one identical, one removed,
    /// one added, two KEXTs with the same name, and two release kernels of which one changed.
    private func preparedPair() async throws -> (KDKPairService, PreparedKDKPair, URL) {
        func universal(_ uuid: UInt8) -> Data { MachO.fat([(MachO.x86_64, MachO.thin(MachO.x86_64, uuid: uuid &+ 1)), (MachO.arm64e, MachO.thin(MachO.arm64e, uuid: uuid))]) }
        func build(_ generation: UInt8, removed: Bool, added: Bool) -> [(String, Data)] {
            var files: [(String, Data)] = [
                (kernels + "kernel.release.t6000", MachO.thin(MachO.arm64e, uuid: 0x60)),
                (kernels + "kernel.release.t8152", MachO.thin(MachO.arm64e, uuid: generation)),
                (kernels + "kernel.release.t8152.dSYM/Contents/Resources/DWARF/kernel.release.t8152", MachO.thin(MachO.arm64e, uuid: generation)),
                (ext + "Universal.kext/Contents/MacOS/Universal", universal(generation)),
                (ext + "Universal.kext.dSYM/Contents/Resources/DWARF/Universal", universal(generation)),
                (ext + "IntelOnly.kext/Contents/MacOS/IntelOnly", MachO.thin(MachO.x86_64, uuid: generation &+ 2)),
                (ext + "Same.kext/Same", universal(0x50)),
                (ext + "Dup.kext/Dup", universal(0x70)),
                (ext + "Parent.kext/Contents/PlugIns/Dup.kext/Contents/MacOS/Dup", universal(0x71)),
            ]
            if removed { files.append((ext + "Gone.kext/Gone", universal(0x80))) }
            if added { files.append((ext + "New.kext/New", universal(0x90))) }
            return files
        }
        let (before, beforeOption) = try FixtureKDK.archive(build: "26B123", files: build(0xAA, removed: true, added: false))
        let (after, afterOption) = try FixtureKDK.archive(build: "26B131", version: "27.2.1", files: build(0xBB, removed: false, added: true))
        let service = KDKPairService(hostKernel: "kernel.release.t8152")
        let pair = await service.prepare(before: beforeOption, before, after: afterOption, after)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairServiceTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: output) }
        return (service, pair, output)
    }
}

private final class Updates: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ServiceProgress] = []
    var values: [ServiceProgress] { lock.lock(); defer { lock.unlock() }; return stored }
    func append(_ update: ServiceProgress) { lock.lock(); stored.append(update); lock.unlock() }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
