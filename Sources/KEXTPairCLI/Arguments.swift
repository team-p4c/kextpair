import Foundation
import KEXTPairCore
import KEXTPairKit

/// What `kextpair` was asked to do.
enum CLICommand: Equatable {
    case help, version
    case list(betas: Bool, json: Bool)
    case changed(before: String, after: String, json: Bool)
    case extract(ExtractOptions)
}

struct ExtractOptions: Equatable {
    var before = "", after = ""
    var changed = false
    var kexts: [String] = []
    /// `auto` for the kernel of this Mac, or a SoC such as `t8152`.
    var kernel: String?
    /// Nil means Automatic.
    var architecture: String?
    var output = ""
    var replace = false, json = false
}

struct UsageError: Error, Equatable {
    let message: String
}

/// Exit codes are part of the interface: scripts can tell a partial result from a failure.
enum ExitCode {
    static let success: Int32 = 0, failure: Int32 = 1, usage: Int32 = 2, partial: Int32 = 3
}

enum CLIParser {
    static let usage = """
        Usage:
          kextpair list [--betas] [--json]
          kextpair changed <before> <after> [--json]
          kextpair extract <before> <after> (--changed | --kext NAME... | --kernel SOC|auto)
                           [--arch ARCH] --out DIR [--replace] [--json]

        <before> and <after> are build IDs from the catalog, such as 26B123, or paths to KDK disk images.

        Options:
          --betas         Also list beta builds.
          --changed       Extract every KEXT whose binary differs between the builds.
          --kext NAME...  Extract these KEXTs, by name or bundle path. Repeat or list several.
          --kernel SOC    Also extract the release kernel for a SoC such as t8152, or auto for this Mac.
          --arch ARCH     arm64e, arm64 or x86_64. Without it, each KEXT gets arm64e, then arm64, then x86_64.
          --out DIR       Write <DIR>/<before>-<after>/<name>/{before,after} and index.json.
          --replace       Replace earlier results for the same KEXTs.
          --json          Print the result as JSON on standard output.

        Exit status: 0 success, 1 error, 2 usage error, 3 some KEXTs were skipped for lack of the architecture.
        """

    static func parse(_ arguments: [String]) throws -> CLICommand {
        guard let name = arguments.first else { return .help }
        var rest = Array(arguments.dropFirst())
        switch name {
        case "help", "--help", "-h": return .help
        case "version", "--version": return .version
        case "list":
            let flags = try flagsOnly(&rest, allowed: ["--betas", "--json"])
            return .list(betas: flags.contains("--betas"), json: flags.contains("--json"))
        case "changed":
            let flags = try flagsOnly(&rest, allowed: ["--json"], positionals: 2)
            return .changed(before: rest[0], after: rest[1], json: flags.contains("--json"))
        case "extract":
            return .extract(try parseExtract(rest))
        default:
            throw UsageError(message: "unknown command '\(name)'")
        }
    }

    private static func parseExtract(_ arguments: [String]) throws -> ExtractOptions {
        var options = ExtractOptions(), positionals: [String] = [], queue = expand(arguments)[...]
        func value(for flag: String) throws -> String {
            guard let next = queue.first, !next.hasPrefix("--") else { throw UsageError(message: "\(flag) needs a value") }
            return queue.removeFirst()
        }
        while let argument = queue.popFirst() {
            switch argument {
            case "--changed": options.changed = true
            case "--replace": options.replace = true
            case "--json": options.json = true
            case "--kext":
                let names = queue.prefix { !$0.hasPrefix("--") }
                guard !names.isEmpty else { throw UsageError(message: "--kext needs at least one name") }
                options.kexts += names
                queue.removeFirst(names.count)
            case "--kernel": options.kernel = try value(for: argument)
            case "--arch":
                let architecture = try value(for: argument)
                guard MachOContainer.isValidArchitectureName(architecture) else { throw UsageError(message: "invalid architecture '\(architecture)'") }
                options.architecture = ["auto", "automatic"].contains(architecture.lowercased()) ? nil : architecture
            case "--out": options.output = try value(for: argument)
            default:
                guard !argument.hasPrefix("-") else { throw UsageError(message: "unknown option '\(argument)'") }
                positionals.append(argument)
            }
        }
        guard positionals.count == 2 else { throw UsageError(message: "extract needs a vulnerable and a patched build") }
        (options.before, options.after) = (positionals[0], positionals[1])
        guard options.changed || !options.kexts.isEmpty || options.kernel != nil else {
            throw UsageError(message: "choose what to extract with --changed, --kext or --kernel")
        }
        guard !options.output.isEmpty else { throw UsageError(message: "--out is required") }
        return options
    }

    /// Accepts the listed flags only, and exactly `positionals` other arguments, which are left in `arguments`.
    private static func flagsOnly(_ arguments: inout [String], allowed: Set<String>, positionals: Int = 0) throws -> Set<String> {
        let flags = arguments.filter { $0.hasPrefix("-") }
        if let unknown = flags.first(where: { !allowed.contains($0) }) { throw UsageError(message: "unknown option '\(unknown)'") }
        arguments.removeAll { $0.hasPrefix("-") }
        guard arguments.count == positionals else {
            throw UsageError(message: positionals == 0 ? "unexpected argument '\(arguments[0])'" : "expected a vulnerable and a patched build")
        }
        return Set(flags)
    }

    /// `--out=DIR` is the same as `--out DIR`.
    private static func expand(_ arguments: [String]) -> [String] {
        arguments.flatMap { argument -> [String] in
            guard argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") else { return [argument] }
            return [String(argument[..<equals]), String(argument[argument.index(after: equals)...])]
        }
    }
}

/// Turns the extract options into the components to extract.
enum ComponentSelection {
    static func select(_ options: ExtractOptions, from components: [KEXTSelectionOption], hostKernel: String?) throws -> [KEXTSelectionOption] {
        var selected: [KEXTSelectionOption] = []
        func add(_ component: KEXTSelectionOption) { if !selected.contains(where: { $0.id == component.id }) { selected.append(component) } }
        if options.changed { components.filter { $0.kind == .kext && $0.status == .changed }.forEach(add) }
        for name in options.kexts {
            let kexts = components.filter { $0.kind == .kext }
            let matches = kexts.filter { $0.relativeBundlePath.caseInsensitiveCompare(name) == .orderedSame }
                .nonEmpty ?? kexts.filter { $0.folderName.caseInsensitiveCompare(name) == .orderedSame }
                .nonEmpty ?? kexts.filter { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
            guard !matches.isEmpty else { throw SelectionError.noSuchKEXT(name) }
            guard matches.count == 1 else { throw SelectionError.ambiguous(name, matches.map(\.relativeBundlePath)) }
            guard matches[0].isSelectable else { throw SelectionError.onlyInOneBuild(name, matches[0].status) }
            add(matches[0])
        }
        if let requested = options.kernel {
            let kernels = components.filter { $0.kind == .kernel }
            let name: String
            if requested.lowercased() == "auto" {
                guard let hostKernel else { throw SelectionError.unknownHostKernel(kernels.map(\.displayName)) }
                name = hostKernel
            } else {
                name = requested.lowercased().hasPrefix("kernel") ? requested.lowercased() : "kernel.release." + requested.lowercased()
            }
            guard let kernel = kernels.first(where: { $0.displayName == name }) else { throw SelectionError.noSuchKernel(name, kernels.map(\.displayName)) }
            guard kernel.isSelectable else { throw SelectionError.onlyInOneBuild(name, kernel.status) }
            add(kernel)
        }
        return selected
    }

    enum SelectionError: LocalizedError, Equatable {
        case noSuchKEXT(String), ambiguous(String, [String]), onlyInOneBuild(String, ChangeStatus)
        case noSuchKernel(String, [String]), unknownHostKernel([String])

        var errorDescription: String? {
            switch self {
            case .noSuchKEXT(let name): "No KEXT named '\(name)' is in either build. Run 'kextpair changed' to list them."
            case .ambiguous(let name, let paths): "Several KEXTs are named '\(name)'. Use a bundle path instead: \(paths.joined(separator: ", "))"
            case .onlyInOneBuild(let name, let status):
                "'\(name)' is only in the \(status == .added ? "patched" : "vulnerable") build, so it cannot be extracted as a pair."
            case .noSuchKernel(let name, let available): "Neither build has \(name). Available: \(available.joined(separator: ", "))"
            case .unknownHostKernel(let available): "Cannot tell which kernel this Mac runs. Pass a SoC instead. Available: \(available.joined(separator: ", "))"
            }
        }
    }
}

private extension Array {
    var nonEmpty: Self? { isEmpty ? nil : self }
}
