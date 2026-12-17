import AppKit
import KEXTPairKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct KEXTPairApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel(service: KDKPairService())

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .commands { AppCommands(model: model) }

        Settings {
            SettingsView(model: model)
        }
    }
}

private struct AppCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Kernel Debug Kit…") { model.chooseAndImportKDKDiskImages() }
                .keyboardShortcut("o")
                .disabled(model.phase.isBusy)
            Button("Choose Output Folder…") { model.chooseOutputDirectory() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(model.phase.isBusy)
        }

        CommandGroup(after: .textEditing) {
            Button("Find KEXTs") {
                NotificationCenter.default.post(name: .focusKEXTSearch, object: nil)
            }
            .keyboardShortcut("f")
            .disabled(model.components.isEmpty)
        }

        CommandGroup(before: .toolbar) {
            Toggle("Show Beta Builds", isOn: $model.includeBetas)
                .disabled(model.phase.isBusy)
            Divider()
        }

        CommandMenu("Pair") {
            Button("Refresh Build List") { model.refreshCatalog() }
                .keyboardShortcut("r")
                .disabled(model.phase.isBusy)
            Divider()
            Button("Prepare Pair") { model.prepareSelectedPair() }
                .disabled(!model.canPrepare)
            Button("Select All KEXTs") { model.selectAllFilteredComponents() }
                .disabled(model.phase.isBusy || !model.filteredComponents.contains(where: \.isSelectable))
            Button("Select All Changed KEXTs") { model.selectAllChangedComponents() }
                .disabled(model.phase.isBusy || model.changedKEXTs.isEmpty)
            Button("Extract") { model.extractSelectedComponents() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canExtract)
            Divider()
            Button("Show Result in Finder") { model.revealResult() }
                .disabled(model.resultDirectory == nil)
            Button("Cancel") { model.cancelCurrentOperation() }
                .keyboardShortcut(".")
                .disabled(!model.phase.isBusy || model.phase == .cancelling)
        }

        CommandGroup(replacing: .help) {
            Link("Download KDKs from Apple Developer", destination: KDKRelease.appleDownloadsURL)
            Link("Dortania KdkSupportPkg Mirror", destination: KDKRelease.mirrorProjectURL)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.usesCommunityMirror) {
                    Text("List builds from the Dortania community mirror")
                }
                Text("Apple has no public download service for Kernel Debug Kits. The mirror republishes Apple's disk images on GitHub. Before anything is read from a package, the app checks that Apple Software signed it. Turn this off to work only with disk images you downloaded from Apple yourself.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    Link("Apple Developer Downloads", destination: KDKRelease.appleDownloadsURL)
                    Link("About the Mirror", destination: KDKRelease.mirrorProjectURL)
                }
                .font(.caption)
            }
        }
        .disabled(model.phase.isBusy)
        .padding(20)
        .frame(width: 480)
    }
}
