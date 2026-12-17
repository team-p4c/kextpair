import AppKit
import KEXTPairCore
import KEXTPairKit
import SwiftUI
import UniformTypeIdentifiers

/// One window, three steps from top to bottom: choose a pair of builds,
/// pick KEXTs from what both builds contain, then extract.
struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PairSection(model: model)
            StatusCard(model: model)
            KEXTSection(model: model)
            ExtractSection(model: model)
        }
        .padding(20)
        .frame(minWidth: 860, idealWidth: 980, minHeight: 700, idealHeight: 820)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .overlay { Label("Drop KDK disk images to add them", systemImage: "externaldrive.badge.plus").font(.title3.weight(.semibold)) }
                    .padding(6).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: importDroppedDiskImages)
        .navigationTitle(model.selectedBeforeRelease.flatMap { from in model.selectedAfterRelease.map { "\(from.build) → \($0.build)" } } ?? "KEXTPair")
        .navigationSubtitle(windowSubtitle)
        .toolbar {
            Button { model.chooseAndImportKDKDiskImages() } label: { Label("Add Kernel Debug Kit…", systemImage: "plus") }
                .help("Add KDK disk images downloaded from Apple").disabled(model.phase.isBusy)
            Button { model.refreshCatalog() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Reload the list of Kernel Debug Kits").disabled(model.phase.isBusy)
        }
        .task { model.loadCatalogIfNeeded() }
        .onChange(of: model.beforeReleaseID) { _ in model.versionSelectionDidChange() }
        .onChange(of: model.afterReleaseID) { _ in model.versionSelectionDidChange() }
        .onChange(of: model.includeBetas) { _ in model.refreshCatalog() }
        .onChange(of: model.usesCommunityMirror) { _ in model.refreshCatalog() }
        .onChange(of: model.progress) { _ in updateDockTile() }
        .onChange(of: model.phase) { phase in
            updateDockTile()
            if phase == .completed || phase == .failed, !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    private var windowSubtitle: String {
        guard let from = model.selectedBeforeRelease, let to = model.selectedAfterRelease else { return "" }
        return from.platformFamily == to.platformFamily ? "\(from.platformFamily) \(from.version) → \(to.version)"
            : "\(from.platformFamily) \(from.version) → \(to.platformFamily) \(to.version)"
    }

    private func updateDockTile() {
        let busy = model.phase == .preparing || model.phase == .extracting
        NSApp.dockTile.badgeLabel = busy && model.progress > 0 ? model.progress.formatted(.percent.precision(.fractionLength(0))) : nil
    }

    private func importDroppedDiskImages(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !files.isEmpty, !model.phase.isBusy else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in files {
                let url = await withCheckedContinuation { done in _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) } }
                if let url, url.pathExtension.lowercased() == "dmg" { urls.append(url) }
            }
            model.importKDKDiskImages(urls)
        }
        return true
    }
}

/// Each side keeps one color through the whole window: orange for the build with the bug, teal for the build with the fix.
extension PairSide {
    var title: LocalizedStringKey { self == .before ? "Vulnerable" : "Patched" }
    var buildLabel: LocalizedStringKey { self == .before ? "Vulnerable build" : "Patched build" }
    var tint: Color { self == .before ? .orange : .teal }
}

// MARK: - Step 1: the pair

private struct PairSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            StepHeader(number: 1, title: "Choose two builds") {
                Toggle("Show betas", isOn: $model.includeBetas).toggleStyle(.switch).controlSize(.mini).disabled(model.phase.isBusy)
            }
            HStack(spacing: 12) {
                ReleaseCard(side: .before, releases: model.releases, selection: $model.beforeReleaseID, isDisabled: model.phase.isBusy)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary).accessibilityHidden(true)
                ReleaseCard(side: .after, releases: model.releases, selection: $model.afterReleaseID, isDisabled: model.phase.isBusy)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    summary
                    ForEach(model.comparisonWarnings, id: \.self) { warning in
                        Label { Text(warning) } icon: { Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor) }
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                Button { model.prepareSelectedPair() } label: { Label(model.hasPreparedPair ? "Prepare Again" : "Prepare Pair", systemImage: "shippingbox") }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canPrepare)
                    .help("Verify both Kernel Debug Kits and list the KEXTs they share")
            }
        }
    }

    @ViewBuilder private var summary: some View {
        if let isLocal = model.selectedPairIsLocal {
            Label(isLocal ? "Both builds are on this Mac. Nothing to download."
                          : "Only package metadata and the KEXTs you select are downloaded. Nothing is installed on your Mac.",
                  systemImage: isLocal ? "internaldrive" : "arrow.down.circle")
                .font(.callout).foregroundStyle(.secondary)
        } else if model.releases.count < 2 && !model.phase.isBusy {
            HStack(spacing: 10) {
                Label(model.usesCommunityMirror ? "Add two KDK disk images downloaded from Apple."
                                                : "The community mirror is off. Add two KDK disk images downloaded from Apple.",
                      systemImage: "info.circle").foregroundStyle(.secondary)
                Link("Get KDKs from Apple", destination: KDKRelease.appleDownloadsURL)
                Button("Add Kernel Debug Kit…") { model.chooseAndImportKDKDiskImages() }.controlSize(.small)
            }
            .font(.callout)
        }
    }
}

private struct ReleaseCard: View {
    let side: PairSide
    let releases: [KDKReleaseOption]
    @Binding var selection: String
    let isDisabled: Bool

    private var release: KDKReleaseOption? { releases.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            title
            picker
            Text(provenance).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(tint: side.tint.opacity(0.06))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(side.title))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Circle().fill(side.tint).frame(width: 7, height: 7)
            Text(side.title).font(.caption.weight(.semibold)).textCase(.uppercase).foregroundStyle(side.tint)
            Spacer()
            if release?.isBeta == true { Badge(text: "Beta", systemImage: "testtube.2") }
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(familyTitle)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(release == nil ? .secondary : .primary)
                .lineLimit(1).minimumScaleFactor(0.7)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(release?.version ?? "—").font(.system(.title3, design: .rounded).weight(.medium)).monospacedDigit()
                if let release {
                    Text(release.build).font(.system(.callout, design: .monospaced)).padding(.horizontal, 6)
                        .background(side.tint.opacity(0.14), in: Capsule()).textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var picker: some View {
        Picker(side.buildLabel, selection: $selection) {
            if !releases.contains(where: { $0.id == selection }) { Text("Choose a build").tag(selection) }
            ForEach(families, id: \.title) { family in
                Section(family.title) {
                    ForEach(family.releases) { release in
                        Text(menuTitle(release)).tag(release.id)
                    }
                }
            }
        }
        .labelsHidden()
        .disabled(isDisabled || releases.isEmpty)
    }

    private var familyTitle: String {
        guard let release else { return String(localized: "No build selected") }
        return release.familyName ?? release.platformFamily
    }

    private func menuTitle(_ release: KDKReleaseOption) -> String {
        var parts = ["\(release.version) (\(release.build))"]
        if !release.train.isMain { parts.append(release.train.label) }
        if release.isBeta { parts.append(String(localized: "Beta")) }
        if release.isAvailableLocally { parts.append(String(localized: "Local")) }
        return parts.joined(separator: " · ")
    }

    /// Groups the menu by macOS family, so a catalog of a hundred builds stays scannable.
    private var families: [(title: String, releases: [KDKReleaseOption])] {
        var order: [String] = [], grouped: [String: [KDKReleaseOption]] = [:]
        for release in releases {
            if grouped[release.platformFamily] == nil { order.append(release.platformFamily) }
            grouped[release.platformFamily, default: []].append(release)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    private var provenance: String {
        guard let release else { return " " }
        if release.isAvailableLocally { return String(localized: "Local disk image") }
        let size = release.downloadSizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch (size, ReleaseComparison.catalogDay(release.catalogDate)) {
        case let (size?, date?): return String(localized: "Dortania mirror · \(size) · listed \(date)")
        case let (size?, nil): return String(localized: "Dortania mirror · \(size)")
        default: return String(localized: "Dortania mirror")
        }
    }
}

// MARK: - Status

/// The one place where progress, results and errors appear.
private struct StatusCard: View {
    @ObservedObject var model: AppModel
    @State private var showsLog = false
    @State private var showsErrorDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Group {
                    if model.phase.isBusy { ProgressView().controlSize(.small) } else {
                        Image(systemName: symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(tint)
                    }
                }
                .frame(width: 26, height: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                    Text(message).font(.callout).lineLimit(2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 12)
                if model.phase.isBusy, model.progress > 0 {
                    Text(model.progress, format: .percent.precision(.fractionLength(0))).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                actions
            }
            if [.preparing, .extracting, .cancelling].contains(model.phase) {
                ProgressView(value: model.progress).progressViewStyle(.linear).tint(tint).accessibilityLabel(Text(title))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(minHeight: 62)
        .card(tint: tint.opacity(model.phase == .idle || model.phase == .ready ? 0 : 0.08))
    }

    @ViewBuilder private var actions: some View {
        if model.phase.isBusy {
            Button("Cancel") { model.cancelCurrentOperation() }.disabled(model.phase == .cancelling).keyboardShortcut(.cancelAction)
        }
        if let error = model.errorMessage {
            Button("Details…") { showsErrorDetails = true }
                .popover(isPresented: $showsErrorDetails, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Error Details").font(.headline)
                        ScrollView { Text(error).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 220)
                        HStack {
                            Button("Copy") { copy(error) }
                            Spacer()
                            Button("Dismiss") { showsErrorDetails = false; model.dismissError() }.keyboardShortcut(.defaultAction)
                        }
                    }
                    .padding(16).frame(width: 460)
                }
        }
        if model.resultDirectory != nil {
            Button { model.revealResult() } label: { Label("Show in Finder", systemImage: "folder") }.buttonStyle(.borderedProminent)
        }
        Button { showsLog.toggle() } label: { Label("Activity Log", systemImage: "text.alignleft").labelStyle(.iconOnly) }
            .buttonStyle(.borderless).help("Show the activity log")
            .popover(isPresented: $showsLog, arrowEdge: .bottom) { ActivityLog(entries: model.logs) }
    }

    private var message: String {
        guard model.phase == .failed || !model.phase.isBusy, let error = model.errorMessage else { return model.statusText }
        return error.split(whereSeparator: \.isNewline).first.map(String.init) ?? model.statusText
    }

    private var symbol: String {
        switch model.phase {
        case .completed: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .ready: "checkmark.circle"
        default: "info.circle"
        }
    }

    private var tint: Color {
        switch model.phase {
        case .completed: model.errorMessage == nil ? .green : .orange
        case .failed: .red
        case .cancelling: .orange
        case .idle, .ready: model.errorMessage == nil ? .secondary : .orange
        default: .accentColor
        }
    }

    private var title: String {
        if let stage = model.currentStage, model.phase.isBusy {
            return switch stage {
            case .preparing: String(localized: "Preparing Pair")
            case .verifying: String(localized: "Verifying Apple Signatures")
            case .indexing: String(localized: "Indexing KEXTs")
            case .extractingPair: String(localized: "Reading KEXTs from Both Builds")
            case .extractingBefore: String(localized: "Extracting Vulnerable Build")
            case .extractingAfter: String(localized: "Extracting Patched Build")
            case .completed: String(localized: "Done")
            }
        }
        return switch model.phase {
        case .idle: String(localized: "Ready")
        case .loadingCatalog: String(localized: "Loading Catalog")
        case .preparing: String(localized: "Preparing Pair")
        case .ready: String(localized: "Pair Ready")
        case .extracting: String(localized: "Extracting")
        case .cancelling: String(localized: "Cancelling")
        case .completed: String(localized: "Done")
        case .failed: String(localized: "Something Went Wrong")
        }
    }
}

private struct ActivityLog: View {
    let entries: [AppModel.LogEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Activity Log").font(.headline)
                Spacer()
                Button("Copy All") {
                    copy(entries.map { "[\($0.date.formatted(date: .omitted, time: .standard))] \($0.text)" }.joined(separator: "\n"))
                }
                .disabled(entries.isEmpty)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if entries.isEmpty { Text("Nothing has happened yet.").foregroundStyle(.secondary) }
                        ForEach(entries) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(entry.date, style: .time).foregroundStyle(.secondary)
                                Text(entry.text).textSelection(.enabled)
                            }
                            .id(entry.id)
                        }
                    }
                    .font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                }
                .onAppear { if let last = entries.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: entries.last?.id) { id in if let id { proxy.scrollTo(id, anchor: .bottom) } }
            }
        }
        .padding(16).frame(width: 560, height: 320)
    }
}

// MARK: - Step 2: KEXTs

extension Notification.Name {
    /// Posted by Edit › Find KEXTs (⌘F) to move focus into the KEXT search field.
    static let focusKEXTSearch = Notification.Name("FocusKEXTSearch")
}

private struct KEXTSection: View {
    @ObservedObject var model: AppModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            StepHeader(number: 2, title: "Select KEXTs") {
                if !model.components.isEmpty {
                    Text("\(model.selectedComponentIDs.count) of \(model.components.filter(\.isSelectable).count) selected")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Button(model.componentSearch.trimmingCharacters(in: .whitespaces).isEmpty
                           ? String(localized: "Select All") : String(localized: "Select \(model.filteredComponents.filter(\.isSelectable).count) Matches")) {
                        model.selectAllFilteredComponents()
                    }
                    .disabled(model.phase.isBusy || !model.filteredComponents.contains(where: \.isSelectable))
                    Button("Clear") { model.clearComponentSelection() }.disabled(model.phase.isBusy || model.selectedComponentIDs.isEmpty)
                }
                TextField("Search KEXTs", text: $model.componentSearch).textFieldStyle(.roundedBorder).frame(width: 240)
                    .focused($searchFocused).onExitCommand { model.componentSearch = "" }.disabled(model.components.isEmpty)
                    .onReceive(NotificationCenter.default.publisher(for: .focusKEXTSearch)) { _ in searchFocused = true }
            }
            if !model.components.isEmpty { ChangeBar(model: model) }
            Group {
                if model.components.isEmpty {
                    EmptyState(systemImage: model.phase == .preparing ? "shippingbox" : "square.stack.3d.down.right",
                               title: model.phase == .preparing ? "Preparing the Pair" : "No Pair Prepared",
                               message: model.phase == .preparing ? "The KEXTs of both builds will appear here."
                                   : "Choose two builds above and click Prepare Pair. You can also drop KDK disk images from Apple onto this window.")
                } else if model.filteredComponents.isEmpty, model.componentSearch.trimmingCharacters(in: .whitespaces).isEmpty {
                    EmptyState(systemImage: "equal.circle", title: "No Changed KEXTs",
                               message: "Every KEXT is identical in both builds. Turn off Changed only to list them all.")
                } else if model.filteredComponents.isEmpty {
                    EmptyState(systemImage: "magnifyingglass", title: "No Matching KEXTs",
                               message: "Nothing in the list matches “\(model.componentSearch)”.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                            ForEach(groups, id: \.title) { group in
                                Section {
                                    ForEach(group.components) { component in
                                        ComponentRow(component: component, isSelected: model.selectedComponentIDs.contains(component.id)) {
                                            model.toggleComponent(component)
                                        }
                                        .disabled(model.phase.isBusy || !component.isSelectable)
                                    }
                                } header: {
                                    Text(group.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                                        .padding(.horizontal, 10).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color(nsColor: .textBackgroundColor))
                                }
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
            .card(fill: Color(nsColor: .textBackgroundColor))
        }
    }

    /// Kernels sit in their own group above the KEXTs.
    private var groups: [(title: String, components: [KEXTSelectionOption])] {
        let visible = model.filteredComponents
        return [(String(localized: "Kernels"), visible.filter { $0.kind == .kernel }), (String(localized: "KEXTs"), visible.filter { $0.kind == .kext })]
            .filter { !$0.1.isEmpty }
    }
}

/// How many KEXTs changed, the Changed only filter, and a shortcut to select every changed KEXT.
private struct ChangeBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Label(summary, systemImage: model.kextCount(.changed) == 0 ? "equal.circle" : "arrow.left.arrow.right")
                .font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Toggle("Changed only", isOn: $model.showsChangedOnly).toggleStyle(.switch).controlSize(.mini)
                .help("Hide KEXTs and kernels whose binary is identical in both builds")
            Button(String(localized: "Select All Changed")) { model.selectAllChangedComponents() }
                .disabled(model.phase.isBusy || model.changedKEXTs.isEmpty)
                .help("Select every KEXT whose binary differs between the builds. Kernels are not included.")
        }
    }

    private var summary: String {
        let changed = model.kextCount(.changed), total = model.kextTotal
        guard changed + model.kextCount(.added) + model.kextCount(.removed) > 0 else {
            return String(localized: "No KEXT changed. The two builds have identical KEXTs.")
        }
        var parts = [String(localized: "\(changed) of \(total) KEXTs changed")]
        if model.kextCount(.added) > 0 { parts.append(String(localized: "\(model.kextCount(.added)) added")) }
        if model.kextCount(.removed) > 0 { parts.append(String(localized: "\(model.kextCount(.removed)) removed")) }
        return parts.joined(separator: " · ")
    }
}

private struct ComponentRow: View {
    let component: KEXTSelectionOption
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: !component.isSelectable ? "minus.square" : isSelected ? "checkmark.square.fill" : "square").font(.system(size: 15))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(component.displayName).font(.body.weight(.medium))
                        if component.isHostKernel { Badge(text: "This Mac", systemImage: "laptopcomputer").help("The kernel built for the chip in this Mac") }
                    }
                    Text(component.relativeBundlePath).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                statusBadge
                switch component.symbolKind {
                case .dwarfDSYM: Badge(text: "dSYM", systemImage: "checkmark.seal")
                    .help("Apple ships a matching dSYM with full DWARF debug information for both builds")
                case .machOSymbolsOnly: Badge(text: "Symbols only", systemImage: "list.bullet")
                    .help("No separate dSYM. The extraction includes the binary and its Mach-O symbol table.")
                case .mixed: Badge(text: "Mixed", systemImage: "circle.lefthalf.filled")
                    .help("Only one of the two builds ships a dSYM for this KEXT")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(isHovered ? 0.05 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder private var statusBadge: some View {
        switch component.status {
        case .changed: Badge(text: "Changed", systemImage: "arrow.left.arrow.right", tint: .orange)
            .help("The binary differs between the two builds")
        case .identical: Badge(text: "Identical", systemImage: "equal")
            .help("The binary has the same size and checksum in both builds")
        case .added: Badge(text: "Added", systemImage: "plus.circle", tint: .teal)
            .help("Only the patched build has this, so it cannot be extracted as a pair")
        case .removed: Badge(text: "Removed", systemImage: "minus.circle", tint: .orange)
            .help("Only the vulnerable build has this, so it cannot be extracted as a pair")
        }
    }
}

// MARK: - Step 3: extract

private struct ExtractSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            StepHeader(number: 3, title: "Extract") { EmptyView() }
            HStack(spacing: 16) {
                Picker("Architecture", selection: $model.architectureChoice) {
                    ForEach(ArchitectureChoice.menu, id: \.self) { choice in
                        switch choice {
                        case .automatic: Text("Automatic").tag(choice)
                        case .specific(let architecture): Text(verbatim: architecture).tag(choice)
                        }
                    }
                }
                .fixedSize().disabled(model.phase.isBusy)
                .help("Automatic chooses for each KEXT: arm64e when both builds have it, then arm64, then x86_64. A specific architecture skips the KEXTs that lack it.")
                Divider().frame(height: 22)
                Image(nsImage: model.outputDirectory.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .folder))
                    .resizable().frame(width: 20, height: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Output").font(.caption).foregroundStyle(.secondary)
                    Text(model.outputDirectory.map { FileManager.default.displayName(atPath: $0.path) } ?? String(localized: "Not chosen"))
                        .font(.callout).foregroundStyle(model.outputDirectory == nil ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                }
                .help(model.outputDirectory?.path ?? "").fixedSize()
                Button("Choose…") { model.chooseOutputDirectory() }.disabled(model.phase.isBusy)
                Spacer(minLength: 12)
                Button { model.extractSelectedComponents() } label: {
                    Label(model.selectedComponentIDs.count > 1 ? String(localized: "Extract \(model.selectedComponentIDs.count) KEXTs") : String(localized: "Extract"),
                          systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canExtract).help(extractHelp)
            }
            Toggle("Replace existing results in the output folder", isOn: $model.overwriteExisting)
                .toggleStyle(.checkbox).font(.callout).disabled(model.phase.isBusy)
        }
        .padding(14)
        .card()
    }

    private var extractHelp: String {
        if !model.hasPreparedPair { return String(localized: "Prepare a pair first") }
        if model.selectedComponentIDs.isEmpty { return String(localized: "Select at least one KEXT") }
        if model.outputDirectory == nil { return String(localized: "Choose an output folder") }
        return String(localized: "Extract the binaries and symbols from both builds")
    }
}

// MARK: - Shared pieces

private struct StepHeader<Accessory: View>: View {
    let number: Int
    let title: LocalizedStringKey
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            Text("\(number)").font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(.white)
                .frame(width: 20, height: 20).background(Circle().fill(Color.accentColor)).accessibilityHidden(true)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            accessory
        }
    }
}

private struct Badge: View {
    let text: LocalizedStringKey
    let systemImage: String
    var tint: Color?

    var body: some View {
        Label(text, systemImage: systemImage).font(.caption.weight(.medium)).foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 7).padding(.vertical, 2).background((tint ?? .primary).opacity(tint == nil ? 0.06 : 0.12), in: Capsule()).fixedSize()
    }
}

private struct EmptyState: View {
    let systemImage: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage).font(.system(size: 34, weight: .light)).foregroundStyle(.tertiary).padding(.bottom, 4)
            Text(title).font(.title3.weight(.semibold)).foregroundStyle(.secondary)
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    /// The rounded, outlined panel every section sits on.
    func card(fill: Color = Color(nsColor: .controlBackgroundColor), tint: Color = .clear) -> some View {
        background(RoundedRectangle(cornerRadius: 12).fill(tint).background(RoundedRectangle(cornerRadius: 12).fill(fill)))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
