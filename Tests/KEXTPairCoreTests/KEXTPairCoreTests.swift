import Foundation
import XCTest
@testable import KEXTPairCore

final class KEXTPairCoreTests: XCTestCase {
    static let armUUID: [UInt8] = Array(0x10...0x1F)
    static let x86UUID: [UInt8] = Array(0x20...0x2F)

    // MARK: - MachOContainer

    func testFatContainerSlicesUUIDsAndExtraction() throws {
        let arm = makeThin(cpu: 0x0100_000C, subtype: 0xC100_0002, uuid: Self.armUUID)
        let x86 = makeThin(cpu: 0x0100_0007, subtype: 3, uuid: Self.x86UUID)
        let fat = makeFat([(0x0100_0007, 3, x86), (0x0100_000C, 0xC100_0002, arm)])

        let slices = try MachOContainer.inspect(fat)
        XCTAssertEqual(slices.map(\.architecture), ["x86_64", "arm64e"])
        XCTAssertEqual(slices[1].uuid, "10111213-1415-1617-1819-1A1B1C1D1E1F")
        XCTAssertEqual(slices[1].rawCPUSubtype, 0xC100_0002)

        let extracted = try MachOContainer.extractSlice("arm64e", from: fat)
        XCTAssertEqual(extracted.data, arm)
        XCTAssertEqual(try MachOContainer.inspect(extracted.data).map(\.architecture), ["arm64e"])
        // Data slices with a non-zero start index must be handled too.
        let shifted = (Data([0xAA]) + fat).dropFirst()
        XCTAssertEqual(try MachOContainer.extractSlice("x86_64", from: shifted).data, x86)

        XCTAssertThrowsError(try MachOContainer.extractSlice("arm64", from: fat)) {
            guard case KDKExtractorError.architectureUnavailable = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try MachOContainer.extractSlice("../x", from: fat)) {
            guard case KDKExtractorError.invalidArchitecture = $0 else { return XCTFail("\($0)") }
        }
        let twice = makeFat([(0x0100_000C, 0xC100_0002, arm), (0x0100_000C, 0xC100_0002, arm)])
        XCTAssertThrowsError(try MachOContainer.extractSlice("arm64e", from: twice)) {
            guard case KDKExtractorError.architectureAmbiguous(_, _, 2) = $0 else { return XCTFail("\($0)") }
        }
    }

    func testMalformedContainersAreRejected() {
        let arm = makeThin(cpu: 0x0100_000C, subtype: 2, uuid: Self.armUUID)
        var cases: [String: Data] = [
            "not Mach-O": Data("hello world".utf8),
            "truncated": arm.prefix(20),
            "CPU mismatch": makeFat([(0x0100_0007, 3, arm)]),
        ]
        var badCommands = arm
        badCommands.replaceSubrange(20..<24, with: le32(UInt32(arm.count)))
        cases["sizeofcmds"] = badCommands
        var overlapping = makeFat([(0x0100_000C, 2, arm), (0x0100_000C, 2, arm)])
        overlapping.replaceSubrange(36..<40, with: be32(0x100))
        cases["overlap"] = overlapping
        var hugeCount = makeFat([(0x0100_000C, 2, arm)])
        hugeCount.replaceSubrange(4..<8, with: be32(10_000))
        cases["count"] = hugeCount
        for (name, data) in cases {
            XCTAssertThrowsError(try MachOContainer.inspect(data, label: name), name) {
                guard case KDKExtractorError.malformedMachO = $0 else { return XCTFail("\(name): \($0)") }
            }
        }
    }

    func testSymbolTableIsSortedAndSkipsStabs() throws {
        let symbols: [(String, UInt8, UInt64)] = [
            ("_zeta", 0x0F, 0x2000), ("_alpha_local", 0x0E, 0x1000), ("_undefined", 0x01, 0), ("stab", 0x24, 0x10),
        ]
        let table = try MachOContainer.symbolTable(of: makeThin(cpu: 0x0100_000C, subtype: 2, uuid: Self.armUUID, symbols: symbols))
        XCTAssertEqual(table, """
            0000000000000000 U _undefined
            0000000000001000 t _alpha_local
            0000000000002000 T _zeta

            """)
        XCTAssertEqual(try MachOContainer.symbolTable(of: makeThin(cpu: 0x0100_000C, subtype: 2, uuid: nil)), "")
    }

    // MARK: - KDKExtractor

    func testExtractionCreatesVerifiedPairAndManifests() async throws {
        let (root, pair) = try makePair(includeDSYM: true)
        let extractor = KDKExtractor()
        let architectures = try await extractor.commonArchitectures(for: pair)
        XCTAssertEqual(architectures, ["arm64e", "x86_64"])

        let output = root.appendingPathComponent("result", isDirectory: true)
        let result = try await extractor.extract(PairExtractionRequest(pair: pair, architecture: "arm64e", outputDirectory: output))
        let binary = output.appendingPathComponent("before/ExampleDriver")
        XCTAssertEqual(try MachOContainer.inspect(Data(contentsOf: binary)).map(\.architecture), ["arm64e"])
        let mode = try FileManager.default.attributesOfItem(atPath: binary.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o755)
        let dwarf = output.appendingPathComponent("after/ExampleDriver.dSYM/Contents/Resources/DWARF/ExampleDriver")
        XCTAssertEqual(try MachOContainer.inspect(Data(contentsOf: dwarf)).map(\.uuid), ["10111213-1415-1617-1819-1A1B1C1D1E1F"])
        let info = NSDictionary(contentsOf: output.appendingPathComponent("after/ExampleDriver.dSYM/Contents/Info.plist"))
        XCTAssertEqual(info?["CFBundleIdentifier"] as? String, "com.apple.xcode.dsym.ExampleDriver")
        XCTAssertEqual(result.manifest.formatVersion, 3)
        XCTAssertEqual(result.manifest.before.binaryFile, "ExampleDriver")
        XCTAssertEqual(result.manifest.before.uuid, "10111213-1415-1617-1819-1A1B1C1D1E1F")
        XCTAssertEqual(result.manifest.before.uuidMatched, true)
        XCTAssertEqual(result.manifest.after.build, "25F71")
        XCTAssertEqual(result.manifest.after.source, "KDK_26.5_25F71.dmg")
        XCTAssertEqual(result.manifest.after.platformFamily, "Tahoe")

        let side = try JSONDecoder().decode(SideExtractionManifest.self,
                                            from: Data(contentsOf: result.directory(.before).appendingPathComponent("manifest.json")))
        XCTAssertEqual(side.symbolAvailability, .dwarfCompanion)
        XCTAssertEqual(side.symbolFile, "ExampleDriver.dSYM/Contents/Resources/DWARF/ExampleDriver")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: output.path)), ["before", "after", "manifest.json"])
    }

    func testBinaryOnlyExtractionWritesSymbolMap() async throws {
        let (root, pair) = try makePair(includeDSYM: false)
        let result = try await KDKExtractor().extract(PairExtractionRequest(
            pair: pair, architecture: "x86_64", outputDirectory: root.appendingPathComponent("binary-only")))
        XCTAssertEqual(result.manifest.before.symbolFile, "ExampleDriver.symbols.txt")
        XCTAssertNil(result.manifest.before.uuidMatched)
        XCTAssertEqual(result.manifest.before.symbolAvailability, .machOSymbolsOnly)
        let symbols = try String(contentsOf: result.directory(.before).appendingPathComponent("ExampleDriver.symbols.txt"), encoding: .utf8)
        XCTAssertEqual(symbols, "0000000000004000 T _example_symbol\n")
    }

    func testRenamedExecutableIsRejected() async throws {
        let (root, pair) = try makePair(includeDSYM: false)
        let after = pair.after
        let renamed = KEXTPair(id: pair.id, before: pair.before, after: KEXTSource(
            version: after.version, build: after.build, origin: after.origin, bundlePath: after.bundlePath,
            displayName: after.displayName, executableName: "RenamedDriver", binaryData: after.binaryData))
        await assertThrows(try await KDKExtractor().extract(PairExtractionRequest(
            pair: renamed, architecture: "arm64e", outputDirectory: root.appendingPathComponent("renamed")))) {
            guard case KDKExtractorError.componentNotCommon = $0 else { return XCTFail("\($0)") }
        }
    }

    func testUUIDMismatchLeavesNoPartialPair() async throws {
        let (root, pair) = try makePair(includeDSYM: true, dwarfUUID: Array(0x30...0x3F))
        let output = root.appendingPathComponent("mismatch", isDirectory: true)
        await assertThrows(try await KDKExtractor().extract(PairExtractionRequest(pair: pair, architecture: "arm64e", outputDirectory: output))) {
            guard case KDKExtractorError.uuidMismatch = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    func testMissingArchitectureIsRejected() async throws {
        let (root, pair) = try makePair(includeDSYM: false)
        await assertThrows(try await KDKExtractor().extract(PairExtractionRequest(
            pair: pair, architecture: "arm64", outputDirectory: root.appendingPathComponent("arm64")))) {
            guard case KDKExtractorError.architectureUnavailable = $0 else { return XCTFail("\($0)") }
        }
    }

    func testPreCancelledExtractionLeavesNoFinalPair() async throws {
        let (root, pair) = try makePair(includeDSYM: false)
        let output = root.appendingPathComponent("cancelled")
        let task = Task { try await KDKExtractor().extract(PairExtractionRequest(pair: pair, architecture: "arm64e", outputDirectory: output)) }
        task.cancel()
        await assertThrows(try await task.value) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("manifest.json").path))
    }

    func testExistingResultIsKeptUnlessReplaceIsOn() async throws {
        let (root, pair) = try makePair(includeDSYM: false)
        let extractor = KDKExtractor()
        let output = root.appendingPathComponent("existing", isDirectory: true)
        let request = PairExtractionRequest(pair: pair, architecture: "arm64e", outputDirectory: output)
        _ = try await extractor.extract(request)
        await assertThrows(try await extractor.extract(request)) {
            guard case KDKExtractorError.outputAlreadyExists = $0 else { return XCTFail("\($0)") }
        }
        let replaced = try await extractor.extract(PairExtractionRequest(pair: pair, architecture: "x86_64", outputDirectory: output, overwriteExisting: true))
        XCTAssertEqual(replaced.manifest.architecture, "x86_64")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: output.path)), ["before", "after", "manifest.json"])
        XCTAssertEqual(try MachOContainer.inspect(Data(contentsOf: output.appendingPathComponent("after/ExampleDriver"))).map(\.architecture), ["x86_64"])
    }

    func testPlatformNamesAndArchitectureOrder() {
        XCTAssertEqual(MacOSPlatform.displayName(version: "15.4", build: "24E248"), "macOS Sequoia 15.4 (24E248)")
        XCTAssertEqual(MacOSPlatform.label(for: "28.0"), "macOS 28")
        XCTAssertEqual(MacOSPlatform.displayName(version: "28.0", build: "27A1"), "macOS 28.0 (27A1)")
        XCTAssertEqual(ArchitectureOrder.sorted(["x86_64", "i386", "arm64e", "arm64"]), ["arm64e", "arm64", "x86_64", "i386"])
        XCTAssertEqual(ExtractionEvent(phase: .preparing, fractionCompleted: 3, message: "").fractionCompleted, 1)
    }

    // MARK: - Fixtures

    private func makePair(includeDSYM: Bool, dwarfUUID: [UInt8]? = nil) throws -> (URL, KEXTPair) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairCoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let symbols: [(String, UInt8, UInt64)] = [("_example_symbol", 0x0F, 0x4000)]
        let binary = makeFat([(0x0100_0007, 3, makeThin(cpu: 0x0100_0007, subtype: 3, uuid: Self.x86UUID, symbols: symbols)),
                              (0x0100_000C, 2, makeThin(cpu: 0x0100_000C, subtype: 2, uuid: Self.armUUID, symbols: symbols))])
        let dwarf = makeFat([(0x0100_0007, 3, makeThin(cpu: 0x0100_0007, subtype: 3, uuid: Self.x86UUID)),
                             (0x0100_000C, 2, makeThin(cpu: 0x0100_000C, subtype: 2, uuid: dwarfUUID ?? Self.armUUID))])
        func source(_ version: String, _ build: String) -> KEXTSource {
            KEXTSource(version: version, build: build, origin: "KDK_\(version)_\(build).dmg", bundlePath: "ExampleDriver.kext",
                       displayName: "ExampleDriver", executableName: "ExampleDriver", binaryData: binary, dwarfData: includeDSYM ? dwarf : nil)
        }
        return (root, KEXTPair(id: "./system/library/extensions/exampledriver.kext", before: source("26.4.1", "25E253"), after: source("26.5", "25F71")))
    }

    /// A little-endian 64-bit Mach-O with optional LC_UUID and an LC_SYMTAB.
    private func makeThin(cpu: UInt32, subtype: UInt32, uuid: [UInt8]?, symbols: [(String, UInt8, UInt64)] = []) -> Data {
        let commandsSize = (uuid == nil ? 0 : 24) + 24
        let symoff = 32 + commandsSize
        var strings = Data([0])
        var nlist = Data()
        for (name, type, value) in symbols {
            nlist += le32(UInt32(strings.count)) + Data([type, 1, 0, 0]) + withUnsafeBytes(of: value.littleEndian) { Data($0) }
            strings += Data(name.utf8) + Data([0])
        }
        var data = le32(0xFEED_FACF) + le32(cpu) + le32(subtype) + le32(0xB)
        data += le32(uuid == nil ? 1 : 2) + le32(UInt32(commandsSize)) + le32(0) + le32(0)
        if let uuid { data += le32(0x1B) + le32(24) + Data(uuid) }
        data += le32(0x02) + le32(24) + le32(UInt32(symoff)) + le32(UInt32(symbols.count))
        data += le32(UInt32(symoff + nlist.count)) + le32(UInt32(strings.count))
        return data + nlist + strings
    }

    private func makeFat(_ slices: [(UInt32, UInt32, Data)]) -> Data {
        var header = be32(0xCAFE_BABE) + be32(UInt32(slices.count)), body = Data()
        var offset = 0x100
        for (cpu, subtype, slice) in slices {
            header += be32(cpu) + be32(subtype) + be32(UInt32(offset)) + be32(UInt32(slice.count)) + be32(4)
            body += slice + Data(count: (16 - slice.count % 16) % 16)
            offset += slice.count + (16 - slice.count % 16) % 16
        }
        return header + Data(count: 0x100 - header.count) + body
    }

    private func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private func be32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    private func assertThrows<T>(_ body: @autoclosure () async throws -> T, _ check: (Error) -> Void,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await body(); XCTFail("Expected an error", file: file, line: line) } catch { check(error) }
    }
}
