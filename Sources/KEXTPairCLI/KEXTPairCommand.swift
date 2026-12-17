import Foundation
import KEXTPairCore
import KEXTPairKit

@main
enum KEXTPairCommand {
    static func main() async {
        exit(await run(Array(CommandLine.arguments.dropFirst())))
    }

    static func run(_ arguments: [String]) async -> Int32 {
        let command: CLICommand
        do {
            command = try CLIParser.parse(arguments)
        } catch let error as UsageError {
            Output.error("kextpair: \(error.message)\nRun 'kextpair help' for usage.")
            return ExitCode.usage
        } catch {
            return ExitCode.usage
        }
        do {
            switch command {
            case .help:
                Output.print(CLIParser.usage)
                return ExitCode.success
            case .version:
                Output.print(version)
                return ExitCode.success
            case .list(let betas, let json):
                let releases = try await KDKPairService().fetchReleases(includeBetas: betas, includeMirror: true)
                Output.print(json ? try JSONOutput.encode(releases.map(ReleaseInfo.init)) : ReleaseList.text(releases))
                return ExitCode.success
            case .changed(let before, let after, let json):
                let (service, pair) = try await prepare(before, after)
                let report = ChangedReport(before: pair.before, after: pair.after, components: try await service.components(in: pair))
                Output.print(json ? try JSONOutput.encode(report) : report.text)
                return ExitCode.success
            case .extract(let options):
                return try await extract(options)
            }
        } catch {
            Output.error("kextpair: \(error.localizedDescription)")
            return ExitCode.failure
        }
    }

    /// Kept in step with scripts/version.sh; CLITests checks that they match.
    static let version = "1.1.0"

    private static func extract(_ options: ExtractOptions) async throws -> Int32 {
        let (service, pair) = try await prepare(options.before, options.after)
        let components = try await service.components(in: pair)
        let selection = try ComponentSelection.select(options, from: components, hostKernel: HostKernel.name)
        guard !selection.isEmpty else {
            Output.error("No KEXT changed between the two builds. Nothing to extract.")
            if options.json { Output.print(try JSONOutput.encode(ExtractReport(ExtractionSummary(directory: URL(fileURLWithPath: options.output))))) }
            return ExitCode.success
        }
        let summary = try await service.extract(components: selection, architecture: options.architecture.map { .specific($0) } ?? .automatic, in: pair,
                                                outputDirectory: URL(fileURLWithPath: options.output, isDirectory: true), overwrite: options.replace,
                                                progress: Output.progress)
        let report = ExtractReport(summary)
        Output.print(options.json ? try JSONOutput.encode(report) : report.text)
        if summary.extracted.isEmpty { return ExitCode.failure }
        return summary.skipped.isEmpty ? ExitCode.success : ExitCode.partial
    }

    /// Resolves each argument as a disk image path or a catalog build, then opens and verifies both KDKs.
    private static func prepare(_ before: String, _ after: String) async throws -> (KDKPairService, PreparedKDKPair) {
        let service = KDKPairService()
        func isPath(_ value: String) -> Bool { value.lowercased().hasSuffix(".dmg") || value.contains("/") }
        let catalog = isPath(before) && isPath(after) ? [] : try await service.fetchReleases(includeBetas: true, includeMirror: true)
        func resolve(_ value: String) async throws -> KDKReleaseOption {
            if isPath(value) { return try await service.importDiskImage(URL(fileURLWithPath: value)) }
            guard let release = catalog.first(where: { $0.build.caseInsensitiveCompare(value) == .orderedSame }) else {
                throw CLIError("Build \(value) is not in the catalog. Run 'kextpair list --betas' to see the builds, or pass a disk image path.")
            }
            return release
        }
        let (from, to) = (try await resolve(before), try await resolve(after))
        guard from.id != to.id else { throw CLIError("Choose two different builds.") }
        ReleaseComparison.warnings(from: from, to: to).forEach { Output.error("warning: \($0)") }
        let pair = try await service.preparePair(before: from, after: to, progress: Output.progress)
        return (service, pair)
    }
}

struct CLIError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Results go to standard output; progress, warnings and errors go to standard error.
enum Output {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastProgress = ""

    static func print(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
    static func error(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

    /// Prints each new progress message once.
    static let progress: @Sendable (ServiceProgress) -> Void = { update in
        lock.lock()
        defer { lock.unlock() }
        guard update.message != lastProgress else { return }
        lastProgress = update.message
        error(update.message)
    }
}
