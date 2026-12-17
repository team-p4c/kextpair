import AppKit
import Foundation
import KEXTPairKit
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle, loadingCatalog, preparing, ready, extracting, cancelling, completed, failed

        var isBusy: Bool { [.loadingCatalog, .preparing, .extracting, .cancelling].contains(self) }
    }

    struct LogEntry: Identifiable, Sendable {
        let id = UUID()
        let date: Date
        let text: String
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var releases: [KDKReleaseOption] = []
    @Published var beforeReleaseID = ""
    @Published var afterReleaseID = ""
    @Published var includeBetas: Bool {
        didSet { defaults.set(includeBetas, forKey: Keys.includeBetas) }
    }
    /// Lists Dortania's KdkSupportPkg builds next to the person's own disk
    /// images. Off means only KDKs downloaded from Apple are used.
    @Published var usesCommunityMirror: Bool {
        didSet { defaults.set(usesCommunityMirror, forKey: Keys.communityMirror) }
    }

    @Published private(set) var components: [KEXTSelectionOption] = []
    @Published var componentSearch = ""
    /// Hides components whose binary is identical in both builds. On by default when any KEXT changed.
    @Published var showsChangedOnly = false
    @Published private(set) var selectedComponentIDs: Set<String> = []
    @Published var architectureChoice: ArchitectureChoice = .automatic

    @Published private(set) var outputDirectory: URL?
    @Published var overwriteExisting = false
    @Published private(set) var progress = 0.0
    @Published private(set) var currentStage: ServiceStage?
    @Published private(set) var statusText = String(localized: "Loading the list of Kernel Debug Kits…")
    @Published private(set) var logs: [LogEntry] = []
    @Published private(set) var resultDirectory: URL?
    @Published private(set) var lastSummary: ExtractionSummary?
    @Published private(set) var errorMessage: String?

    private enum Keys {
        static let communityMirror = "UsesCommunityMirror", includeBetas = "IncludeBetas", outputDirectory = "OutputDirectory"
        static let lastBefore = "LastBeforeBuild", lastAfter = "LastAfterBuild", importedDiskImages = "ImportedDiskImages"
    }

    private let service: any KDKPairServicing
    private let defaults: UserDefaults
    private var preparedPair: PreparedKDKPair?
    private var operationTask: Task<Void, Never>?
    private var activeOperationID = UUID()
    private var hasLoadedCatalog = false, hasRestoredDiskImages = false

    init(service: any KDKPairServicing, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        usesCommunityMirror = defaults.object(forKey: Keys.communityMirror) as? Bool ?? true
        includeBetas = defaults.object(forKey: Keys.includeBetas) as? Bool ?? true
        var isDirectory: ObjCBool = false
        if let path = defaults.string(forKey: Keys.outputDirectory), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
            outputDirectory = URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    // MARK: - Derived state

    var selectedBeforeRelease: KDKReleaseOption? { releases.first { $0.id == beforeReleaseID } }
    var selectedAfterRelease: KDKReleaseOption? { releases.first { $0.id == afterReleaseID } }
    var selectedComponents: [KEXTSelectionOption] { components.filter { selectedComponentIDs.contains($0.id) } }
    var hasPreparedPair: Bool { preparedPair != nil }

    var comparisonWarnings: [String] {
        guard let from = selectedBeforeRelease, let to = selectedAfterRelease else { return [] }
        return ReleaseComparison.warnings(from: from, to: to)
    }

    var filteredComponents: [KEXTSelectionOption] {
        let query = componentSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return components.filter {
            (!showsChangedOnly || $0.status != .identical)
                && (query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) || $0.relativeBundlePath.localizedCaseInsensitiveContains(query))
        }
    }

    /// Counts of KEXTs by status. Kernels are listed on their own and are not counted.
    func kextCount(_ status: ChangeStatus) -> Int { components.filter { $0.kind == .kext && $0.status == status }.count }
    var kextTotal: Int { components.filter { $0.kind == .kext }.count }
    /// KEXTs whose binary changed, among those the search matches; kernels are only ever picked by hand.
    var changedKEXTs: [KEXTSelectionOption] { filteredComponents.filter { $0.kind == .kext && $0.status == .changed } }

    var canPrepare: Bool {
        guard !phase.isBusy, let before = selectedBeforeRelease, let after = selectedAfterRelease else { return false }
        return before.id != after.id
    }

    var canExtract: Bool { preparedPair != nil && !selectedComponentIDs.isEmpty && outputDirectory != nil && !phase.isBusy }

    /// Whether both selected builds are local disk images, or nil until two builds are selected.
    var selectedPairIsLocal: Bool? {
        guard let before = selectedBeforeRelease, let after = selectedAfterRelease else { return nil }
        return before.isAvailableLocally && after.isAvailableLocally
    }

    // MARK: - Catalog

    func loadCatalogIfNeeded() {
        if !hasLoadedCatalog { refreshCatalog() }
    }

    func refreshCatalog() {
        guard !phase.isBusy else { return }
        start(.loadingCatalog, String(localized: "Checking which Kernel Debug Kits are available…"), keepsPair: false) { model, _ in
            var values = try await model.service.fetchReleases(includeBetas: model.includeBetas, includeMirror: model.usesCommunityMirror)
            if !model.hasRestoredDiskImages { values = try await model.restoreDiskImages() ?? values }
            try Task.checkCancellation()
            model.show(values, status: values.isEmpty ? String(localized: "Add two Kernel Debug Kits downloaded from Apple to begin.")
                                                      : String(localized: "Choose the two builds to compare, then prepare them."))
            model.appendLog(String(localized: "Found \(values.count) Kernel Debug Kits."))
        }
    }

    /// Adds the disk images of earlier sessions again, checking each one; those that no longer open are forgotten.
    private func restoreDiskImages() async throws -> [KDKReleaseOption]? {
        hasRestoredDiskImages = true
        var kept: [String] = [], latest: [KDKReleaseOption]?
        for path in defaults.stringArray(forKey: Keys.importedDiskImages) ?? [] where FileManager.default.isReadableFile(atPath: path) {
            try Task.checkCancellation()
            guard let values = try? await service.importKDKDiskImages([URL(fileURLWithPath: path)], includeBetas: includeBetas) else { continue }
            (kept, latest) = (kept + [path], values)
        }
        defaults.set(kept, forKey: Keys.importedDiskImages)
        return latest
    }

    func chooseAndImportKDKDiskImages() {
        guard !phase.isBusy else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Add Kernel Debug Kits")
        panel.message = String(localized: "Choose KDK disk images downloaded from Apple. The version and build are read from the package, so any file name works.")
        panel.prompt = String(localized: "Add")
        panel.allowedContentTypes = UTType(filenameExtension: "dmg").map { [$0] } ?? []
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importKDKDiskImages(panel.urls)
    }

    func importKDKDiskImages(_ urls: [URL]) {
        guard !phase.isBusy, !urls.isEmpty else { return }
        start(.loadingCatalog, String(localized: "Adding local Kernel Debug Kits…"), keepsPair: false) { model, _ in
            let values = try await model.service.importKDKDiskImages(urls, includeBetas: model.includeBetas)
            try Task.checkCancellation()
            let paths = urls.map(\.standardizedFileURL.path), remembered = model.defaults.stringArray(forKey: Keys.importedDiskImages) ?? []
            model.defaults.set(remembered + paths.filter { !remembered.contains($0) }, forKey: Keys.importedDiskImages)
            model.show(values, status: String(localized: "Added \(urls.count) local Kernel Debug Kits."))
            model.appendLog(model.statusText)
        }
    }

    func versionSelectionDidChange() {
        guard !phase.isBusy else { return }
        activeOperationID = UUID()
        releasePreparedPair()
        settle(.idle, progress: 0, status: beforeReleaseID == afterReleaseID && !beforeReleaseID.isEmpty
               ? String(localized: "Choose two different builds.") : String(localized: "Choose the two builds to compare, then prepare them."))
    }

    // MARK: - Pair preparation

    func prepareSelectedPair() {
        guard canPrepare, let before = selectedBeforeRelease, let after = selectedAfterRelease else { return }
        appendLog("\(before.displayName) → \(after.displayName)")
        defaults.set(before.id, forKey: Keys.lastBefore)
        defaults.set(after.id, forKey: Keys.lastAfter)
        start(.preparing, String(localized: "Preparing both Kernel Debug Kits…"), keepsPair: false) { model, progress in
            let pair = try await model.service.preparePair(before: before, after: after, progress: progress)
            let all = try await model.service.components(in: pair)
            try Task.checkCancellation()
            (model.preparedPair, model.components) = (pair, all)
            model.showsChangedOnly = all.contains { $0.kind == .kext && $0.status == .changed }
            model.settle(.ready, progress: 1, status: model.pairSummary)
            model.appendLog(model.statusText)
        }
    }

    /// What the two builds have in common, and how much of it changed.
    private var pairSummary: String {
        let total = kextTotal, changed = kextCount(.changed), added = kextCount(.added), removed = kextCount(.removed)
        guard components.contains(where: \.isSelectable) else { return String(localized: "The two builds have no KEXTs in common that can be extracted.") }
        var parts = [changed == 0 && added == 0 && removed == 0
                     ? String(localized: "The two builds have identical KEXTs. None of the \(total) KEXTs changed.")
                     : String(localized: "\(changed) of \(total) KEXTs changed.")]
        if added > 0 { parts.append(String(localized: "\(added) KEXTs are only in the patched build.")) }
        if removed > 0 { parts.append(String(localized: "\(removed) KEXTs are only in the vulnerable build.")) }
        return parts.joined(separator: " ")
    }

    // MARK: - KEXT selection

    func toggleComponent(_ component: KEXTSelectionOption) {
        guard preparedPair != nil, !phase.isBusy, component.isSelectable else { return }
        if selectedComponentIDs.remove(component.id) == nil { selectedComponentIDs.insert(component.id) }
        selectionDidChange()
    }

    func selectAllFilteredComponents() {
        guard preparedPair != nil, !phase.isBusy else { return }
        selectedComponentIDs.formUnion(filteredComponents.filter(\.isSelectable).map(\.id))
        selectionDidChange()
    }

    func selectAllChangedComponents() {
        guard preparedPair != nil, !phase.isBusy else { return }
        selectedComponentIDs.formUnion(changedKEXTs.map(\.id))
        selectionDidChange()
    }

    func clearComponentSelection() {
        guard !phase.isBusy else { return }
        selectedComponentIDs = []
        selectionDidChange()
    }

    private func selectionDidChange() {
        (errorMessage, resultDirectory) = (nil, nil)
        settle(.ready, progress: 1, status: selectedComponentIDs.isEmpty
               ? String(localized: "Select the KEXTs to extract.") : String(localized: "\(selectedComponentIDs.count) KEXTs selected."))
    }

    // MARK: - Extraction

    func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Output Folder")
        panel.message = String(localized: "Each extraction writes into a folder named after the two builds, with one subfolder per KEXT and an index.json.")
        panel.prompt = String(localized: "Choose")
        (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories) = (false, true, true)
        panel.directoryURL = outputDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setOutputDirectory(url)
    }

    func setOutputDirectory(_ url: URL) {
        outputDirectory = url.standardizedFileURL
        defaults.set(url.standardizedFileURL.path, forKey: Keys.outputDirectory)
        appendLog(String(localized: "Output folder: \(url.standardizedFileURL.path)"))
    }

    /// Extracts the selected components one at a time, choosing the slice for each. Whatever happens,
    /// the prepared pair and the selection stay, so more KEXTs can follow without preparing again.
    func extractSelectedComponents() {
        guard canExtract, let pair = preparedPair, let outputDirectory else { return }
        let (selection, choice, overwrite) = (selectedComponents, architectureChoice, overwriteExisting)
        start(.extracting, String(localized: "Extracting \(selection.count) KEXTs…"), keepsPair: true) { model, progress in
            let summary = try await model.service.extract(components: selection, architecture: choice, in: pair,
                                                          outputDirectory: outputDirectory, overwrite: overwrite, progress: progress)
            (model.resultDirectory, model.lastSummary) = (summary.directory, summary)
            summary.skipped.forEach { model.appendLog($0.message) }
            guard !summary.extracted.isEmpty || summary.skipped.isEmpty else {
                model.settle(.failed, progress: 0, status: String(localized: "Nothing was extracted."))
                model.errorMessage = summary.skipped.map(\.message).joined(separator: "\n")
                return
            }
            var status = summary.extracted.count == 1
                ? String(localized: "Extracted \(summary.extracted[0].displayName) (\(summary.extracted[0].architecture)).")
                : String(localized: "Extracted \(summary.extracted.count) KEXTs.")
            if !summary.skipped.isEmpty { status += " " + String(localized: "Skipped \(summary.skipped.count) without that architecture.") }
            if summary.downloadedBytes > 0 {
                status += " " + String(localized: "Downloaded \(ByteCountFormatter.string(fromByteCount: summary.downloadedBytes, countStyle: .file)).")
            }
            model.settle(.completed, progress: 1, status: status)
            model.currentStage = .completed
            model.appendLog(model.statusText)
        }
    }

    func cancelCurrentOperation() {
        guard phase.isBusy, phase != .cancelling else { return }
        phase = .cancelling
        statusText = String(localized: "Cancelling…")
        appendLog(statusText)
        operationTask?.cancel()
    }

    func revealResult() {
        if let resultDirectory { NSWorkspace.shared.activateFileViewerSelecting([resultDirectory]) }
    }

    func dismissError() { errorMessage = nil }

    // MARK: - Internals

    /// Runs one operation at a time. Progress that arrives after a newer operation started is ignored.
    /// `keepsPair` keeps the prepared pair and the selection when the operation is cancelled or fails.
    private func start(_ phase: Phase, _ status: String, keepsPair: Bool,
                       _ body: @escaping (AppModel, @escaping @Sendable (ServiceProgress) -> Void) async throws -> Void) {
        if !keepsPair { releasePreparedPair() }
        let id = UUID()
        activeOperationID = id
        (self.phase, progress, currentStage, statusText, errorMessage, resultDirectory, lastSummary) = (phase, 0, nil, status, nil, nil, nil)
        appendLog(status)
        let report: @Sendable (ServiceProgress) -> Void = { [weak self] update in
            Task { @MainActor in if self?.activeOperationID == id { self?.receive(update) } }
        }
        operationTask = Task { [weak self] in
            guard let self else { return }
            defer { if activeOperationID == id { (activeOperationID, operationTask) = (UUID(), nil) } }
            do {
                try await body(self, report)
            } catch {
                guard activeOperationID == id else { return }
                if !keepsPair { releasePreparedPair() }
                if error is CancellationError {
                    settle(keepsPair ? .ready : .idle, progress: keepsPair ? 1 : 0, status: keepsPair
                           ? String(localized: "Cancelled. The prepared pair and your KEXT selection are unchanged.") : String(localized: "Cancelled."))
                } else {
                    settle(.failed, progress: 0, status: String(localized: "The operation could not be completed."))
                    errorMessage = error.localizedDescription
                    appendLog(String(localized: "Error: \(error.localizedDescription)"))
                    return
                }
                appendLog(statusText)
            }
        }
    }

    private func settle(_ phase: Phase, progress: Double, status: String) {
        (self.phase, self.progress, currentStage, statusText) = (phase, progress, nil, status)
    }

    /// Keeps an explicit selection across a refresh. With no selection, restores the last prepared pair;
    /// otherwise fills in the two newest stable builds of one train, preferring the main train.
    private func show(_ values: [KDKReleaseOption], status: String) {
        (releases, hasLoadedCatalog) = (values, true)
        let ids = Set(values.map(\.id))
        if !ids.contains(beforeReleaseID), !ids.contains(afterReleaseID),
           let before = defaults.string(forKey: Keys.lastBefore), let after = defaults.string(forKey: Keys.lastAfter),
           before != after, ids.contains(before), ids.contains(after) {
            (beforeReleaseID, afterReleaseID) = (before, after)
        } else if let (before, after) = Self.defaultPair(in: values) {
            if !ids.contains(afterReleaseID) { afterReleaseID = after.id }
            if !ids.contains(beforeReleaseID) { beforeReleaseID = before.id }
        }
        if beforeReleaseID == afterReleaseID, values.count > 1, let after = selectedAfterRelease {
            let others = values.filter { $0.id != after.id }
            beforeReleaseID = (others.first { $0.train == after.train && !$0.isBeta } ?? others.first { !$0.isBeta } ?? others.first)?.id ?? ""
        }
        settle(.idle, progress: 0, status: status)
    }

    /// The two newest builds of the first group with two members: stable main train, stable device-specific
    /// trains, then the same with betas, then anything. `values` is newest first.
    nonisolated static func defaultPair(in values: [KDKReleaseOption]) -> (before: KDKReleaseOption, after: KDKReleaseOption)? {
        let trains = values.map(\.train).reduce(into: [BuildTrain]()) { if !$0.contains($1) { $0.append($1) } }.sorted { $0.isMain && !$1.isMain }
        let groups = [false, true].flatMap { betas in trains.map { train in values.filter { $0.train == train && (betas || !$0.isBeta) } } } + [values]
        guard let group = groups.first(where: { $0.count >= 2 }) else { return nil }
        return (group[1], group[0])
    }

    private func releasePreparedPair() {
        preparedPair = nil
        (components, componentSearch, selectedComponentIDs, resultDirectory, showsChangedOnly) = ([], "", [], nil, false)
    }

    private func receive(_ update: ServiceProgress) {
        let changed = currentStage != update.stage || statusText != update.message
        (currentStage, progress, statusText) = (update.stage, update.fractionCompleted, update.message)
        if changed { appendLog(update.message) }
    }

    private func appendLog(_ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        logs.append(LogEntry(date: .now, text: text))
        if logs.count > 1_000 { logs.removeFirst(logs.count - 1_000) }
    }
}
