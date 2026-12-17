import Foundation

/// Writes one verified pair: the chosen slice of each binary, its dSYM slice as a
/// dSYM bundle or its Mach-O symbol map, and manifests, moved into place in one step.
public actor KDKExtractor {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) { self.fileManager = fileManager }

    /// Architectures present in both binaries and in every dSYM.
    public func commonArchitectures(for pair: KEXTPair) throws -> [String] {
        var common: Set<String>?
        for source in [pair.before, pair.after] {
            for data in [source.binaryData, source.dwarfData].compactMap({ $0 }) {
                let values = Set(try MachOContainer.inspect(data, label: source.displayName).map(\.architecture))
                common = common.map { $0.intersection(values) } ?? values
            }
        }
        return ArchitectureOrder.sorted(common ?? [])
    }

    public func extract(_ request: PairExtractionRequest,
                        progress: @escaping @Sendable (ExtractionEvent) -> Void = { _ in }) throws -> PairExtractionResult {
        try Task.checkCancellation()
        let arch = request.architecture, pair = request.pair, output = request.outputDirectory
        guard MachOContainer.isValidArchitectureName(arch) else { throw KDKExtractorError.invalidArchitecture(arch) }
        let executable = pair.before.executableName
        guard executable == pair.after.executableName else { throw KDKExtractorError.componentNotCommon(pair.displayName) }
        guard !executable.isEmpty, !executable.contains("/"), ![".", "..", "manifest.json"].contains(executable) else { throw KDKExtractorError.unsafeFileName(executable) }
        let names = PairSide.allCases.map(\.rawValue) + ["manifest.json"]
        progress(ExtractionEvent(phase: .preparing, fractionCompleted: 0.02, message: String(localized: "Preparing the output folder…")))
        try fileManager.createDirectory(at: output, withIntermediateDirectories: true)
        try preflight(output, names: names, overwrite: request.overwriteExisting)
        guard try commonArchitectures(for: pair).contains(arch) else { throw KDKExtractorError.architectureUnavailable(arch, pair.displayName) }
        let stage = output.appendingPathComponent(".KEXTPair-stage-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: stage) }
        var sides: [SideExtractionManifest] = []
        for (index, side) in PairSide.allCases.enumerated() {
            try Task.checkCancellation()
            let source = pair.source(side), dir = stage.appendingPathComponent(side.rawValue, isDirectory: true)
            let buildName = MacOSPlatform.displayName(version: source.version, build: source.build)
            progress(ExtractionEvent(phase: side == .before ? .extractingBefore : .extractingAfter, fractionCompleted: 0.1 + 0.4 * Double(index),
                                     message: String(localized: "Extracting \(arch) from the \(buildName) binary…")))
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: false)
            let binary = try MachOContainer.extractSlice(arch, from: source.binaryData, label: "\(buildName) \(executable)")
            guard let uuid = binary.slice.uuid else { throw KDKExtractorError.missingUUID(path: executable, architecture: arch) }
            let symbols = try source.dwarfData.map { try MachOContainer.extractSlice(arch, from: $0, label: "\(buildName) \(executable).dSYM") }
            if let symbols, symbols.slice.uuid != uuid { throw KDKExtractorError.uuidMismatch(binary: uuid, symbols: symbols.slice.uuid ?? "—", architecture: arch) }
            // The thin binary keeps its own name, and its dSYM is a real bundle beside it, so lldb, IDA and Ghidra find it.
            let binaryName = executable, symbolName = symbols == nil ? "\(executable).symbols.txt" : Self.dwarfPath(executable)
            try binary.data.write(to: dir.appendingPathComponent(binaryName), options: .withoutOverwriting)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent(binaryName).path)
            if let symbols {
                try writeDSYMBundle(symbols.data, executable: executable, in: dir)
            } else {
                try Data(try MachOContainer.symbolTable(of: binary.data).utf8).write(to: dir.appendingPathComponent(symbolName), options: .withoutOverwriting)
            }
            let manifest = SideExtractionManifest(
                side: side, platformFamily: MacOSPlatform.familyName(for: source.version), macOSVersion: source.version, build: source.build,
                source: source.origin, componentName: source.displayName, sourceBundlePath: source.bundlePath, architecture: arch, binaryFile: binaryName,
                symbolFile: symbolName, symbolAvailability: source.symbolAvailability, uuid: uuid, uuidMatched: symbols == nil ? nil : true)
            try Self.encoder.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
            sides.append(manifest)
        }
        try Task.checkCancellation()
        progress(ExtractionEvent(phase: .finishing, fractionCompleted: 0.86, message: String(localized: "Writing UUIDs and provenance to manifest.json…")))
        let manifest = PairExtractionManifest(formatVersion: PairExtractionManifest.currentFormatVersion, generatedAt: Date(), componentIdentity: pair.id,
                                              componentName: pair.displayName, architecture: arch, before: sides[0], after: sides[1])
        try Self.encoder.encode(manifest).write(to: stage.appendingPathComponent("manifest.json"), options: .atomic)
        try Task.checkCancellation()
        progress(ExtractionEvent(phase: .finishing, fractionCompleted: 0.92, message: String(localized: "Moving the verified result into place…")))
        try commit(stage, into: output, names: names, overwrite: request.overwriteExisting)
        progress(ExtractionEvent(phase: .completed, fractionCompleted: 1, message: String(localized: "Extracted and verified \(pair.displayName).")))
        return PairExtractionResult(outputDirectory: output, manifest: manifest)
    }

    /// `<exe>.dSYM/Contents/Resources/DWARF/<exe>`, relative to a side folder.
    public static func dwarfPath(_ executable: String) -> String { "\(executable).dSYM/Contents/Resources/DWARF/\(executable)" }

    /// The same layout and Info.plist that `dsymutil` writes.
    private func writeDSYMBundle(_ dwarf: Data, executable: String, in directory: URL) throws {
        let contents = directory.appendingPathComponent("\(executable).dSYM/Contents", isDirectory: true)
        try fileManager.createDirectory(at: contents.appendingPathComponent("Resources/DWARF", isDirectory: true), withIntermediateDirectories: true)
        let info: [String: String] = [
            "CFBundleDevelopmentRegion": "English", "CFBundleIdentifier": "com.apple.xcode.dsym.\(executable)",
            "CFBundleInfoDictionaryVersion": "6.0", "CFBundlePackageType": "dSYM", "CFBundleSignature": "????",
            "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"), options: .withoutOverwriting)
        try dwarf.write(to: directory.appendingPathComponent(Self.dwarfPath(executable)), options: .withoutOverwriting)
    }

    private func preflight(_ output: URL, names: [String], overwrite: Bool) throws {
        guard !overwrite else { return }
        for target in names.map(output.appendingPathComponent) where fileManager.fileExists(atPath: target.path) {
            throw KDKExtractorError.outputAlreadyExists(target)
        }
    }

    /// Moves earlier results aside, installs the new ones, and on failure puts
    /// everything back. A backup that cannot be restored is kept, not deleted.
    private func commit(_ stage: URL, into output: URL, names: [String], overwrite: Bool) throws {
        try preflight(output, names: names, overwrite: overwrite)
        let backup = output.appendingPathComponent(".KEXTPair-backup-\(UUID().uuidString)", isDirectory: true)
        var backedUp: [String] = [], installed: [String] = []
        do {
            if overwrite {
                try fileManager.createDirectory(at: backup, withIntermediateDirectories: false)
                for name in names where fileManager.fileExists(atPath: output.appendingPathComponent(name).path) {
                    try fileManager.moveItem(at: output.appendingPathComponent(name), to: backup.appendingPathComponent(name))
                    backedUp.append(name)
                }
            }
            for name in names {
                try fileManager.moveItem(at: stage.appendingPathComponent(name), to: output.appendingPathComponent(name))
                installed.append(name)
            }
        } catch {
            installed.reversed().forEach { try? fileManager.removeItem(at: output.appendingPathComponent($0)) }
            let failures = backedUp.reversed().compactMap { name -> String? in
                do { try fileManager.moveItem(at: backup.appendingPathComponent(name), to: output.appendingPathComponent(name)); return nil } catch { return "\(name): \(error.localizedDescription)" }
            }
            if failures.isEmpty { try? fileManager.removeItem(at: backup); throw KDKExtractorError.commitFailed(error.localizedDescription) }
            throw KDKExtractorError.commitFailed(String(localized: "\(error.localizedDescription) Earlier results that could not be restored were kept in \(backup.path): ")
                + failures.joined(separator: "; "))
        }
        if overwrite { try? fileManager.removeItem(at: backup) }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        (encoder.outputFormatting, encoder.dateEncodingStrategy) = ([.prettyPrinted, .sortedKeys, .withoutEscapingSlashes], .iso8601)
        return encoder
    }
}
