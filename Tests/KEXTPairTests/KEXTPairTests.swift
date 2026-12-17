import Foundation
import KEXTPairCore
import XCTest
@testable import KEXTPair
@testable import KEXTPairKit

final class KEXTPairTests: XCTestCase {
    // MARK: - Model flow

    @MainActor
    func testCancellingWhileExtractingKeepsPairAndSelection() async throws {
        let service = ScriptedKDKPairService()
        let model = try await preparedModel(service: service)
        let slow = try XCTUnwrap(model.components.first { $0.id == "b" })
        model.toggleComponent(slow)
        model.extractSelectedComponents()
        XCTAssertEqual(model.phase, .extracting)
        try await waitUntil { service.didStartSlowExtraction }

        model.cancelCurrentOperation()
        try await waitUntil { model.phase == .ready }
        XCTAssertTrue(model.hasPreparedPair)
        XCTAssertEqual(model.selectedComponentIDs, ["b"])
        XCTAssertEqual(service.extractedComponentIDs, [])
    }

    @MainActor
    func testArchitectureNoSelectedKEXTHasFailsAndKeepsThePair() async throws {
        let service = ScriptedKDKPairService()
        let model = try await preparedModel(service: service)
        model.selectAllChangedComponents()
        model.architectureChoice = .specific("arm64")

        model.extractSelectedComponents()
        try await waitUntil { model.phase == .failed }
        XCTAssertEqual(model.errorMessage, "Skipped FirstKEXT: it has no arm64 slice in both builds.\nSkipped SlowKEXT: it has no arm64 slice in both builds.")
        XCTAssertTrue(model.hasPreparedPair)

        model.architectureChoice = .specific("x86_64")
        model.extractSelectedComponents()
        try await waitUntil { model.phase == .completed }
        XCTAssertEqual(service.extractedChoice, .specific("x86_64"))
        XCTAssertEqual(model.statusText, "Extracted 2 KEXTs.")
    }

    @MainActor
    func testPartlySkippedExtractionCompletesAndSaysWhatWasSkipped() async throws {
        let service = ScriptedKDKPairService()
        let model = try await preparedModel(service: service)
        model.selectAllChangedComponents()
        model.architectureChoice = .specific("arm64e")
        model.extractSelectedComponents()
        try await waitUntil { model.phase == .completed }
        XCTAssertEqual(model.statusText, "Extracted FirstKEXT (arm64e). Skipped 1 without that architecture.")
        XCTAssertTrue(model.logs.contains { $0.text == "Skipped SlowKEXT: it has no arm64e slice in both builds." })
    }

    @MainActor
    func testTurningOffTheMirrorListsOnlyLocalDiskImages() async throws {
        let service = ScriptedKDKPairService()
        let model = makeModel(service: service)
        XCTAssertTrue(model.usesCommunityMirror)

        model.usesCommunityMirror = false
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle }
        XCTAssertEqual(service.lastIncludeMirror, false)
        XCTAssertTrue(model.releases.isEmpty)
        XCTAssertFalse(model.canPrepare)
    }

    @MainActor
    func testExtractionCompletesAndKeepsThePreparedPair() async throws {
        let service = ScriptedKDKPairService()
        let model = makeModel(service: service)
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle && model.releases.count == 2 }
        model.prepareSelectedPair()
        try await waitUntil { model.phase == .ready }
        model.showsChangedOnly = false
        model.selectAllFilteredComponents()
        // The KEXT only the patched build has cannot be selected.
        XCTAssertEqual(model.selectedComponentIDs, ["a", "b", "c", "k"])
        XCTAssertFalse(model.canExtract)

        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.setOutputDirectory(output)
        XCTAssertTrue(model.canExtract)

        model.extractSelectedComponents()
        try await waitUntil { model.phase == .completed }
        XCTAssertEqual(model.resultDirectory, output.standardizedFileURL.appendingPathComponent("1A1-1A2"))
        XCTAssertEqual(service.extractedComponentIDs, ["k", "a", "c", "b"])
        XCTAssertEqual(service.extractedChoice, .automatic)
        XCTAssertTrue(model.hasPreparedPair)
        XCTAssertEqual(model.components.count, 5)
        XCTAssertTrue(model.canExtract)
        XCTAssertEqual(service.prepareCount, 1)
    }

    // MARK: - Changed KEXTs

    @MainActor
    func testChangedOnlyIsOnWhenAKEXTChangedAndSelectAllChangedSkipsKernels() async throws {
        let model = try await preparedModel(service: ScriptedKDKPairService())
        XCTAssertTrue(model.showsChangedOnly)
        XCTAssertEqual(model.statusText, "2 of 4 KEXTs changed. 1 KEXTs are only in the patched build.")
        // Identical KEXTs are hidden; a KEXT only one build has is listed but cannot be selected.
        XCTAssertEqual(model.filteredComponents.map(\.id), ["k", "a", "d", "b"])
        let added = try XCTUnwrap(model.components.first { $0.id == "d" })
        model.toggleComponent(added)
        XCTAssertTrue(model.selectedComponentIDs.isEmpty)

        model.selectAllChangedComponents()
        XCTAssertEqual(model.selectedComponentIDs, ["a", "b"])
        model.componentSearch = "slow"
        model.clearComponentSelection()
        model.selectAllChangedComponents()
        XCTAssertEqual(model.selectedComponentIDs, ["b"])

        model.componentSearch = ""
        model.showsChangedOnly = false
        XCTAssertEqual(model.filteredComponents.count, 5)
    }

    @MainActor
    func testBuildsWithIdenticalKEXTsSaySo() async throws {
        let identical = ScriptedKDKPairService.defaultOptions.map { option -> KEXTSelectionOption in
            var option = option
            if option.isSelectable { option.status = .identical }
            return option
        }.filter { $0.status != .added }
        let model = try await preparedModel(service: ScriptedKDKPairService(options: identical))
        XCTAssertFalse(model.showsChangedOnly)
        XCTAssertEqual(model.statusText, "The two builds have identical KEXTs. None of the 3 KEXTs changed.")
        XCTAssertEqual(model.filteredComponents.count, 4)
        model.selectAllChangedComponents()
        XCTAssertTrue(model.selectedComponentIDs.isEmpty)
    }

    // MARK: - Default pair and remembered state

    func testDefaultPairIsTheTwoNewestBuildsOfOneTrainPreferringTheMainTrain() {
        func options(_ builds: [String]) -> [KDKReleaseOption] {
            builds.map { KDKReleaseOption(id: $0, version: "27.2", build: $0, isBeta: $0.last?.isLowercase ?? false) }
        }
        let mirror = options(["26C5056a", "26B8132", "26B7131", "26B131", "26B8125", "26B7124", "26B123"])
        XCTAssertEqual(AppModel.defaultPair(in: mirror).map { [$0.before.build, $0.after.build] }, ["26B123", "26B131"])
        XCTAssertEqual(AppModel.defaultPair(in: options(["26B8132", "26B7131", "26B131", "26B7124"])).map { [$0.before.build, $0.after.build] },
                       ["26B7124", "26B7131"])
        XCTAssertEqual(AppModel.defaultPair(in: options(["26C5056a", "26B131"])).map { [$0.before.build, $0.after.build] },
                       ["26B131", "26C5056a"])
        XCTAssertNil(AppModel.defaultPair(in: options(["26B131"])))
    }

    @MainActor
    func testBetaOnlyVersionIsVisibleByDefaultWithoutReplacingStableDefaults() async throws {
        // The mirror has 26.1 beta KDKs but no stable 26.1 KDK.
        let manifest = """
        [
          {"version":"26.2","build":"25C56","url":"https://example.invalid/25C56.dmg","fileSize":100},
          {"version":"26.1","build":"25B5062e","url":"https://example.invalid/25B5062e.dmg","fileSize":100},
          {"version":"26.1","build":"25B5057f","url":"https://example.invalid/25B5057f.dmg","fileSize":100},
          {"version":"15.7","build":"24G222","url":"https://example.invalid/24G222.dmg","fileSize":100}
        ]
        """
        let catalog = try KDKCatalog.decode(Data(manifest.utf8), includePrereleases: true).map {
            KDKReleaseOption(id: $0.id, version: $0.version, build: $0.build, isBeta: $0.isPrerelease)
        }
        let model = makeModel(service: ScriptedKDKPairService(releases: catalog))
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle && !model.releases.isEmpty }

        XCTAssertTrue(model.includeBetas)
        XCTAssertEqual(model.releases.filter { $0.version == "26.1" }.map(\.build), ["25B5062e", "25B5057f"])
        XCTAssertTrue(model.releases.first { $0.build == "25B5062e" }!.displayName.hasSuffix("Beta"))
        XCTAssertEqual(model.selectedAfterRelease?.build, "25C56")
        XCTAssertEqual(model.selectedBeforeRelease?.build, "24G222")

        model.beforeReleaseID = "25B5062e"
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle }
        XCTAssertEqual(model.selectedBeforeRelease?.build, "25B5062e")

        model.includeBetas = false
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle }
        XCTAssertFalse(model.releases.contains { $0.version == "26.1" })
        XCTAssertEqual(model.selectedBeforeRelease?.build, "24G222")
        XCTAssertNotEqual(model.beforeReleaseID, model.afterReleaseID)
    }

    @MainActor
    func testRemembersOutputFolderBetasLastPairAndDiskImages() async throws {
        let suite = "KEXTPairTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairState-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("anything.dmg"), gone = folder.appendingPathComponent("gone.dmg")
        try Data("dmg".utf8).write(to: image)
        try Data("dmg".utf8).write(to: gone)

        let releases = ["3A1", "2A1", "1A1"].map { KDKReleaseOption(id: $0, version: "27.\($0.prefix(1))", build: $0) }
        let first = AppModel(service: ScriptedKDKPairService(releases: releases), defaults: defaults)
        first.refreshCatalog()
        try await waitUntil { first.phase == .idle && !first.releases.isEmpty }
        XCTAssertEqual([first.beforeReleaseID, first.afterReleaseID], ["2A1", "3A1"])
        first.setOutputDirectory(folder)
        first.includeBetas = false
        (first.beforeReleaseID, first.afterReleaseID) = ("1A1", "2A1")
        first.prepareSelectedPair()
        try await waitUntil { first.phase == .ready }
        first.importKDKDiskImages([image, gone])
        try await waitUntil { first.phase == .idle }
        try FileManager.default.removeItem(at: gone)

        let service = ScriptedKDKPairService(releases: releases)
        let second = AppModel(service: service, defaults: defaults)
        XCTAssertEqual(second.outputDirectory?.path, folder.standardizedFileURL.path)
        XCTAssertFalse(second.includeBetas)
        second.loadCatalogIfNeeded()
        try await waitUntil { second.phase == .idle && !second.releases.isEmpty }
        XCTAssertEqual([second.beforeReleaseID, second.afterReleaseID], ["1A1", "2A1"])
        // Disk images are added again on launch; one that no longer exists is forgotten.
        XCTAssertEqual(service.importedURLs.map(\.lastPathComponent), ["anything.dmg"])
        XCTAssertEqual(defaults.stringArray(forKey: "ImportedDiskImages"), [image.standardizedFileURL.path])
    }

    // MARK: - Helpers

    @MainActor
    private func preparedModel(service: ScriptedKDKPairService) async throws -> AppModel {
        let model = makeModel(service: service)
        model.refreshCatalog()
        try await waitUntil { model.releases.count == 2 && model.phase == .idle }
        model.prepareSelectedPair()
        try await waitUntil { model.phase == .ready && !model.components.isEmpty }
        model.setOutputDirectory(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        return model
    }

    @MainActor
    private func makeModel(service: ScriptedKDKPairService) -> AppModel {
        let suite = "KEXTPairTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppModel(service: service, defaults: defaults)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// Answers immediately, except that extracting KEXT "b" alone takes ten seconds,
/// so a test can cancel while KEXTs are being extracted.
private final class ScriptedKDKPairService: KDKPairServicing, @unchecked Sendable {
    static let defaultOptions = [
        KEXTSelectionOption(id: "k", displayName: "kernel.release.t8152", relativeBundlePath: "System/Library/Kernels/kernel.release.t8152",
                            symbolKind: .dwarfDSYM, status: .changed, kind: .kernel, isHostKernel: true),
        KEXTSelectionOption(id: "a", displayName: "FirstKEXT", relativeBundlePath: "FirstKEXT.kext", symbolKind: .dwarfDSYM, status: .changed),
        KEXTSelectionOption(id: "c", displayName: "SameKEXT", relativeBundlePath: "SameKEXT.kext", symbolKind: .dwarfDSYM, status: .identical),
        KEXTSelectionOption(id: "d", displayName: "NewKEXT", relativeBundlePath: "NewKEXT.kext", symbolKind: .dwarfDSYM, status: .added),
        KEXTSelectionOption(id: "b", displayName: "SlowKEXT", relativeBundlePath: "SlowKEXT.kext", symbolKind: .machOSymbolsOnly, status: .changed),
    ]
    private let lock = NSLock()
    private let releases: [KDKReleaseOption], options: [KEXTSelectionOption]
    private var state = State()

    private struct State {
        var slowExtractionStarted = false, includeMirror: Bool?, extracted: [String] = [], choice: ArchitectureChoice?, prepareCount = 0, imported: [URL] = []
    }

    init(releases: [KDKReleaseOption] = [KDKReleaseOption(id: "p", version: "1.1", build: "1A2"), KDKReleaseOption(id: "v", version: "1.0", build: "1A1")],
         options: [KEXTSelectionOption] = defaultOptions) {
        (self.releases, self.options) = (releases, options)
    }

    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    var didStartSlowExtraction: Bool { withState { $0.slowExtractionStarted } }
    var lastIncludeMirror: Bool? { withState { $0.includeMirror } }
    var extractedComponentIDs: [String] { withState { $0.extracted } }
    var extractedChoice: ArchitectureChoice? { withState { $0.choice } }
    var prepareCount: Int { withState { $0.prepareCount } }
    var importedURLs: [URL] { withState { $0.imported } }

    func fetchReleases(includeBetas: Bool, includeMirror: Bool) async throws -> [KDKReleaseOption] {
        withState { $0.includeMirror = includeMirror }
        return includeMirror ? releases.filter { includeBetas || !$0.isBeta } : []
    }

    func importKDKDiskImages(_ urls: [URL], includeBetas: Bool) async throws -> [KDKReleaseOption] {
        withState { $0.imported += urls }
        return releases
    }

    func preparePair(before: KDKReleaseOption, after: KDKReleaseOption, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> PreparedKDKPair {
        withState { $0.prepareCount += 1 }
        return PreparedKDKPair(before: before, after: after)
    }

    func components(in pair: PreparedKDKPair) async throws -> [KEXTSelectionOption] { options }

    /// FirstKEXT has arm64e and x86_64; SlowKEXT has only x86_64; nothing has arm64.
    func extract(components: [KEXTSelectionOption], architecture: ArchitectureChoice, in pair: PreparedKDKPair, outputDirectory: URL,
                 overwrite: Bool, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> ExtractionSummary {
        if components.map(\.id) == ["b"] {
            withState { $0.slowExtractionStarted = true }
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        try Task.checkCancellation()
        withState { ($0.extracted, $0.choice) = (components.map(\.id), architecture) }
        progress(ServiceProgress(stage: .extractingBefore, fractionCompleted: 0.5, message: "extracting"))
        var summary = ExtractionSummary(directory: outputDirectory.appendingPathComponent("\(pair.before.build)-\(pair.after.build)"))
        for component in components {
            let shared = component.id == "b" ? ["x86_64"] : ["arm64e", "x86_64"]
            guard let architecture = architecture.resolve(in: shared) else {
                summary.skipped.append(PairIndex.Skipped(component, requested: architecture.requested, available: []))
                continue
            }
            let side = PairIndex.Side(uuid: "", binary: "", symbols: "")
            summary.extracted.append(PairIndex.Item(name: component.folderName, displayName: component.displayName, kind: component.kind,
                                                    status: component.status, bundlePath: component.relativeBundlePath,
                                                    architecture: architecture, before: side, after: side))
        }
        return summary
    }
}
