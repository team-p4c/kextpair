import Foundation
import XCTest
@testable import KEXTPair

/// Drives the same model and service the window uses against the real mirror.
/// It reads parts of two Kernel Debug Kits over the network, so it only runs when asked:
///
///     KDK_E2E_PAIR=26B7124,26B7131 swift test --filter EndToEndTests
///
/// Only package metadata and the two selected KEXTs are downloaded, usually well under 200 MB.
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

        model.prepareSelectedPair()
        try await waitUntil(timeout: 600) { model.phase != .preparing }
        XCTAssertEqual(model.phase, .ready, model.errorMessage ?? "")
        XCTAssertFalse(model.components.isEmpty)

        let withDSYM = model.components.first { $0.symbolKind == .dwarfDSYM }
        let symbolsOnly = model.components.first { $0.symbolKind == .machOSymbolsOnly }
        for component in [withDSYM, symbolsOnly].compactMap({ $0 }) {
            model.toggleComponent(component)
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("KEXTPairE2E-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: output) }
        model.setOutputDirectory(output)
        model.extractSelectedComponents()
        try await waitUntil(timeout: 900) { model.phase != .readingKEXTs && model.phase != .extracting }
        XCTAssertEqual(model.phase, .completed, model.errorMessage ?? "")
        XCTAssertNil(model.errorMessage)

        let manifests = try FileManager.default.subpathsOfDirectory(atPath: output.path)
            .filter { $0.hasSuffix("manifest.json") }
        let selected = model.logs.map(\.text).joined(separator: "\n")
        XCTAssertGreaterThanOrEqual(manifests.count, 3, selected)
        print("E2E output:\n" + manifests.sorted().joined(separator: "\n"))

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
