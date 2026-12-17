import Foundation
import KEXTPairCore
import XCTest
@testable import KEXTPair
@testable import KEXTPairKit

/// Drives the same model and service the window uses against the real mirror.
/// It reads parts of two Kernel Debug Kits over the network, so it only runs when asked:
///
///     KDK_E2E_PAIR=26B123,26B131 swift test --filter EndToEndTests
///
/// It extracts every changed KEXT, one KEXT that is the same in both builds, and the release
/// kernel of this Mac when the KDKs have it. Set KDK_E2E_CHANGED to the expected number of
/// changed KEXTs to check it, such as 15 for 26B123 and 26B131.
final class EndToEndTests: XCTestCase {
    @MainActor
    func testPrepareAndExtractARealPair() async throws {
        guard let pair = ProcessInfo.processInfo.environment["KDK_E2E_PAIR"] else {
            throw XCTSkip("Set KDK_E2E_PAIR=<vulnerable build>,<patched build> to run against the mirror")
        }
        let builds = pair.split(separator: ",").map(String.init)
        XCTAssertEqual(builds.count, 2)

        let suite = "KEXTPairE2E.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(service: KDKPairService(), defaults: defaults)

        model.refreshCatalog()
        try await waitUntil(timeout: 120) { model.phase == .idle && !model.releases.isEmpty }
        model.beforeReleaseID = builds[0]
        model.afterReleaseID = builds[1]
        model.versionSelectionDidChange()
        XCTAssertTrue(model.canPrepare)

        let started = Date()
        model.prepareSelectedPair()
        try await waitUntil(timeout: 600) { model.phase != .preparing }
        XCTAssertEqual(model.phase, .ready, model.errorMessage ?? "")
        let prepared = Date().timeIntervalSince(started)
        let changed = model.kextCount(.changed)
        print("E2E prepared in \(String(format: "%.1f", prepared)) s: \(changed) of \(model.kextTotal) KEXTs changed, "
              + "\(model.kextCount(.added)) added, \(model.kextCount(.removed)) removed, \(model.components.filter { $0.kind == .kernel }.count) kernels. \(model.statusText)")
        if let expected = ProcessInfo.processInfo.environment["KDK_E2E_CHANGED"].flatMap(Int.init) { XCTAssertEqual(changed, expected) }
        XCTAssertEqual(model.showsChangedOnly, changed > 0)

        model.selectAllChangedComponents()
        XCTAssertEqual(model.selectedComponentIDs.count, changed)
        model.showsChangedOnly = false
        let identical = model.filteredComponents.first { $0.kind == .kext && $0.status == .identical && $0.symbolKind == .machOSymbolsOnly }
        let kernel = model.components.first(where: \.isHostKernel) ?? model.components.first { $0.kind == .kernel && $0.isSelectable }
        for component in [identical, kernel].compactMap({ $0 }) { model.toggleComponent(component) }
        let selection = model.selectedComponents

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairE2E-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: output) }
        model.setOutputDirectory(output)
        let extracting = Date()
        model.extractSelectedComponents()
        try await waitUntil(timeout: 1800) { model.phase != .extracting }
        XCTAssertEqual(model.phase, .completed, model.errorMessage ?? "")
        XCTAssertNil(model.errorMessage)
        let summary = try XCTUnwrap(model.lastSummary)
        print("E2E extracted \(summary.extracted.count) of \(selection.count) in \(String(format: "%.1f", Date().timeIntervalSince(extracting))) s, "
              + "downloading \(ByteCountFormatter.string(fromByteCount: summary.downloadedBytes, countStyle: .file)) (\(summary.downloadedBytes) bytes); "
              + "skipped \(summary.skipped.count). Total \(String(format: "%.1f", Date().timeIntervalSince(started))) s.")

        // Every item is laid out for debuggers, and index.json lists it with its UUIDs.
        let root = output.appendingPathComponent("\(builds[0])-\(builds[1])", isDirectory: true)
        let index = try PairIndex.decoder.decode(PairIndex.self, from: Data(contentsOf: root.appendingPathComponent("index.json")))
        XCTAssertEqual(index.items.count + index.skipped.count, selection.count)
        for item in index.items {
            for side in [item.before, item.after] {
                let binary = try MachOContainer.inspect(Data(contentsOf: root.appendingPathComponent(side.binary)))
                XCTAssertEqual(binary.map(\.architecture), [item.architecture], item.name)
                XCTAssertEqual(binary.first?.uuid, side.uuid, item.name)
                XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(side.symbols).path), side.symbols)
                if side.symbols.contains(".dSYM/") {
                    XCTAssertEqual(try MachOContainer.inspect(Data(contentsOf: root.appendingPathComponent(side.symbols))).first?.uuid, side.uuid, item.name)
                }
            }
            XCTAssertEqual(item.status, selection.first { $0.folderName == item.name }?.status, item.name)
        }
        if let kernel { XCTAssertTrue(index.items.contains { $0.name == kernel.folderName && $0.kind == .kernel }) }
        print("E2E index:\n" + index.items.map { "\($0.status.rawValue) \($0.name) \($0.architecture)" }.joined(separator: "\n"))

        // The prepared pair stays ready, so a second KEXT needs no preparation.
        XCTAssertTrue(model.hasPreparedPair)
        XCTAssertTrue(model.canExtract)
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
