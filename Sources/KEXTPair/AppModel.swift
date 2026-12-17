import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle, loadingCatalog, preparing, readingKEXTs, ready, extracting, cancelling, completed, failed

        var isBusy: Bool { [.loadingCatalog, .preparing, .readingKEXTs, .extracting, .cancelling].contains(self) }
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
    @Published var includeBetas = true
    /// Lists Dortania's KdkSupportPkg builds next to the person's own disk
    /// images. Off means only KDKs downloaded from Apple are used.
    @Published var usesCommunityMirror: Bool {
        didSet { defaults.set(usesCommunityMirror, forKey: Self.communityMirrorKey) }
    }

    @Published private(set) var components: [KEXTSelectionOption] = []
    @Published var componentSearch = ""
    @Published private(set) var selectedComponentIDs: Set<String> = []
    @Published var architectureChoice: ArchitectureChoice = .automatic

    @Published private(set) var outputDirectory: URL?
    @Published var overwriteExisting = false
    @Published private(set) var progress = 0.0
    @Published private(set) var currentStage: ServiceStage?
    @Published private(set) var statusText = String(localized: "Loading the list of Kernel Debug Kits…")
    @Published private(set) var logs: [LogEntry] = []
    @Published private(set) var resultDirectory: URL?
    @Published private(set) var errorMessage: String?

    private static let communityMirrorKey = "UsesCommunityMirror"
    private let service: any KDKPairServicing
    private let defaults: UserDefaults
    private var preparedPair: PreparedKDKPair?
    private var operationTask: Task<Void, Never>?
    private var activeOperationID = UUID()
    private var hasLoadedCatalog = false

    init(service: any KDKPairServicing, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
        usesCommunityMirror = defaults.object(forKey: Self.communityMirrorKey) as? Bool ?? true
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
        guard !query.isEmpty else { return components }
        return components.filter { $0.displayName.localizedCaseInsensitiveContains(query) || $0.relativeBundlePath.localizedCaseInsensitiveContains(query) }
    }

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
            let values = try await model.service.fetchReleases(includeBetas: model.includeBetas, includeMirror: model.usesCommunityMirror)
            try Task.checkCancellation()
            model.show(values, status: values.isEmpty ? String(localized: "Add two Kernel Debug Kits downloaded from Apple to begin.")
                                                      : String(localized: "Choose the two builds to compare, then prepare them."))
            model.appendLog(String(localized: "Found \(values.count) Kernel Debug Kits."))
        }
    }

    func chooseAndImportKDKDiskImages() {
        guard !phase.isBusy else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Add Kernel Debug Kits")
        panel.message = String(localized: "Choose KDK disk images downloaded from Apple. The file name must contain a macOS 12 or later version and build, such as Kernel_Debug_Kit_14.7.1_build_23H222.dmg.")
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
        start(.preparing, String(localized: "Preparing both Kernel Debug Kits…"), keepsPair: false) { model, progress in
            let pair = try await model.service.preparePair(before: before, after: after, progress: progress)
            let common = try await model.service.components(in: pair)
            try Task.checkCancellation()
            (model.preparedPair, model.components) = (pair, common)
            model.settle(.ready, progress: 1, status: common.isEmpty
                         ? String(localized: "The two builds have no KEXTs in common that can be extracted.")
                         : String(localized: "Found \(common.count) KEXTs in both builds. Select the ones to extract."))
            model.appendLog(model.statusText)
        }
    }

    // MARK: - KEXT selection

    func toggleComponent(_ component: KEXTSelectionOption) {
        guard preparedPair != nil, !phase.isBusy else { return }
        if selectedComponentIDs.remove(component.id) == nil { selectedComponentIDs.insert(component.id) }
        selectionDidChange()
    }

    func selectAllFilteredComponents() {
        guard preparedPair != nil, !phase.isBusy else { return }
        selectedComponentIDs.formUnion(filteredComponents.map(\.id))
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
        panel.message = String(localized: "Each extraction writes before, after and manifest.json into this folder. Several KEXTs each get a numbered subfolder.")
        panel.prompt = String(localized: "Choose")
        (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories) = (false, true, true)
        panel.directoryURL = outputDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setOutputDirectory(url)
    }

    func setOutputDirectory(_ url: URL) {
        outputDirectory = url.standardizedFileURL
        appendLog(String(localized: "Output folder: \(url.standardizedFileURL.path)"))
    }

    /// Reads the selected KEXTs from both payloads, resolves the architecture choice against what both builds
    /// share, then extracts. Whatever happens, the prepared pair and the selection stay, so more KEXTs can
    /// follow without preparing again.
    func extractSelectedComponents() {
        guard canExtract, let pair = preparedPair, let outputDirectory else { return }
        let (selection, choice, overwrite) = (selectedComponents, architectureChoice, overwriteExisting)
        start(.readingKEXTs, String(localized: "Reading \(selection.count) KEXTs from both builds…"), keepsPair: true) { model, progress in
            let architecture = try choice.resolve(in: try await model.service.architectures(for: selection, in: pair))
            try Task.checkCancellation()
            (model.phase, model.statusText) = (.extracting, String(localized: "Extracting \(selection.count) KEXTs…"))
            model.appendLog("\(model.statusText) [\(architecture)]")
            let result = try await model.service.extract(components: selection, architecture: architecture, in: pair,
                                                         outputDirectory: outputDirectory, overwrite: overwrite, progress: progress)
            model.resultDirectory = result
            model.settle(.completed, progress: 1, status: selection.count == 1
                         ? String(localized: "Extracted \(selection[0].displayName) (\(architecture)).")
                         : String(localized: "Extracted \(selection.count) KEXTs (\(architecture))."))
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
        (self.phase, progress, currentStage, statusText, errorMessage, resultDirectory) = (phase, 0, nil, status, nil, nil)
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

    private func show(_ values: [KDKReleaseOption], status: String) {
        (releases, hasLoadedCatalog) = (values, true)
        // Show every published build, but prefer stable builds for an initial pair. Explicit selections survive a refresh.
        let preferred = values.filter { !$0.isBeta } + values.filter(\.isBeta)
        if !values.contains(where: { $0.id == beforeReleaseID }) { beforeReleaseID = preferred.dropFirst().first?.id ?? preferred.first?.id ?? "" }
        if !values.contains(where: { $0.id == afterReleaseID }) { afterReleaseID = preferred.first?.id ?? "" }
        if beforeReleaseID == afterReleaseID, values.count > 1 { beforeReleaseID = preferred.first { $0.id != afterReleaseID }?.id ?? "" }
        settle(.idle, progress: 0, status: status)
    }

    private func releasePreparedPair() {
        preparedPair = nil
        (components, componentSearch, selectedComponentIDs, resultDirectory) = ([], "", [], nil)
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
