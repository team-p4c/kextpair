import Foundation
import XCTest
@testable import KEXTPairCLI
@testable import KEXTPairKit

final class CLITests: XCTestCase {
    func testParsesEveryCommand() throws {
        XCTAssertEqual(try CLIParser.parse([]), .help)
        XCTAssertEqual(try CLIParser.parse(["--help"]), .help)
        XCTAssertEqual(try CLIParser.parse(["list"]), .list(betas: false, json: false))
        XCTAssertEqual(try CLIParser.parse(["list", "--betas", "--json"]), .list(betas: true, json: true))
        XCTAssertEqual(try CLIParser.parse(["changed", "26B123", "26B131"]), .changed(before: "26B123", after: "26B131", json: false))
        XCTAssertEqual(try CLIParser.parse(["changed", "26B123", "/tmp/K.dmg", "--json"]), .changed(before: "26B123", after: "/tmp/K.dmg", json: true))

        let extract = try CLIParser.parse(["extract", "26B123", "26B131", "--kext", "IOHIDFamily", "AppleANE", "--kext", "X.kext/Y.kext",
                                            "--kernel", "auto", "--arch", "arm64e", "--out=out dir", "--replace", "--json"])
        var expected = ExtractOptions(before: "26B123", after: "26B131", kexts: ["IOHIDFamily", "AppleANE", "X.kext/Y.kext"], kernel: "auto",
                                      architecture: "arm64e", output: "out dir", replace: true, json: true)
        XCTAssertEqual(extract, .extract(expected))
        expected = ExtractOptions(before: "a.dmg", after: "b.dmg", changed: true, output: "o")
        XCTAssertEqual(try CLIParser.parse(["extract", "a.dmg", "b.dmg", "--changed", "--arch", "auto", "--out", "o"]), .extract(expected))
    }

    func testRejectsBadArgumentsWithAUsageError() {
        let cases: [([String], String)] = [
            (["frobnicate"], "unknown command 'frobnicate'"),
            (["list", "--json", "extra"], "unexpected argument 'extra'"),
            (["list", "--verbose"], "unknown option '--verbose'"),
            (["changed", "26B123"], "expected a vulnerable and a patched build"),
            (["extract", "26B123", "26B131", "--out", "o"], "choose what to extract with --changed, --kext or --kernel"),
            (["extract", "26B123", "26B131", "--changed"], "--out is required"),
            (["extract", "26B123", "--changed", "--out", "o"], "extract needs a vulnerable and a patched build"),
            (["extract", "26B123", "26B131", "--kext", "--out", "o"], "--kext needs at least one name"),
            (["extract", "26B123", "26B131", "--changed", "--out"], "--out needs a value"),
            (["extract", "26B123", "26B131", "--changed", "--arch", "../x", "--out", "o"], "invalid architecture '../x'"),
            (["extract", "26B123", "26B131", "--changed", "--out", "o", "--force"], "unknown option '--force'"),
        ]
        for (arguments, message) in cases {
            XCTAssertThrowsError(try CLIParser.parse(arguments), arguments.joined(separator: " ")) {
                XCTAssertEqual($0 as? UsageError, UsageError(message: message))
            }
        }
    }

    func testVersionMatchesTheReleaseScripts() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../scripts/version.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        XCTAssertTrue(text.contains("VERSION=\"\(KEXTPairCommand.version)\""), text)
        XCTAssertEqual(try CLIParser.parse(["--version"]), .version)
    }

    func testUsageErrorsExitWithTwo() async {
        let status = await KEXTPairCommand.run(["extract", "26B123"])
        XCTAssertEqual(status, ExitCode.usage)
        let help = await KEXTPairCommand.run(["help"])
        XCTAssertEqual(help, ExitCode.success)
    }

    func testSelectsChangedKEXTsNamedKEXTsAndKernels() throws {
        func select(_ options: ExtractOptions, host: String? = "kernel.release.t8152") throws -> [String] {
            try ComponentSelection.select(options, from: Self.components, hostKernel: host).map(\.id)
        }
        XCTAssertEqual(try select(ExtractOptions(changed: true)), ["a", "b"])
        XCTAssertEqual(try select(ExtractOptions(changed: true, kexts: ["samekext", "FirstKEXT"])), ["a", "b", "c"])
        XCTAssertEqual(try select(ExtractOptions(kexts: ["Parent.kext/Contents/PlugIns/Dup.kext"])), ["dup2"])
        XCTAssertEqual(try select(ExtractOptions(kernel: "auto")), ["k"])
        XCTAssertEqual(try select(ExtractOptions(kernel: "T8152")), ["k"])
        XCTAssertEqual(try select(ExtractOptions(kernel: "kernel.release.t6000")), ["k2"])

        XCTAssertThrowsError(try select(ExtractOptions(kexts: ["Nope"])))
        XCTAssertThrowsError(try select(ExtractOptions(kexts: ["Dup"]))) {
            XCTAssertEqual($0 as? ComponentSelection.SelectionError, .ambiguous("Dup", ["Dup.kext", "Parent.kext/Contents/PlugIns/Dup.kext"]))
        }
        XCTAssertThrowsError(try select(ExtractOptions(kexts: ["NewKEXT"]))) {
            XCTAssertEqual($0 as? ComponentSelection.SelectionError, .onlyInOneBuild("NewKEXT", .added))
        }
        XCTAssertThrowsError(try select(ExtractOptions(kernel: "auto"), host: nil))
        XCTAssertThrowsError(try select(ExtractOptions(kernel: "t9999")))
    }

    func testChangedReportJSONShape() throws {
        let before = KDKReleaseOption(id: "26B123", version: "27.2", build: "26B123", downloadSizeBytes: 10, catalogDate: "2026-10-23T20:39:00")
        let after = KDKReleaseOption(id: "26B7131", version: "27.2.1", build: "26B7131", isAvailableLocally: true)
        let report = ChangedReport(before: before, after: after, components: Self.components)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try JSONOutput.encode(report).utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["before", "after", "kexts", "kernels", "warnings", "components"])
        XCTAssertEqual(json["kexts"] as? [String: Int], ["total": 6, "changed": 2, "identical": 1, "added": 1, "removed": 0].merging(["identical": 3]) { $1 })
        XCTAssertEqual(json["kernels"] as? [String: Int], ["total": 2, "changed": 1, "identical": 1, "added": 0, "removed": 0])
        let beforeJSON = try XCTUnwrap(json["before"] as? [String: Any])
        XCTAssertEqual(Set(beforeJSON.keys), ["build", "version", "platformFamily", "beta", "local", "sizeBytes", "listed"])
        XCTAssertEqual(beforeJSON["listed"] as? String, "2026-10-23")
        XCTAssertEqual((json["after"] as? [String: Any])?["train"] as? String, "26B7")
        XCTAssertEqual((json["warnings"] as? [String])?.count, 1)
        let first = try XCTUnwrap((json["components"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(first.keys), ["name", "displayName", "bundlePath", "kind", "status", "symbols", "hostKernel"])
        XCTAssertEqual(first["kind"] as? String, "kernel")
        XCTAssertEqual(first["hostKernel"] as? Bool, true)

        XCTAssertTrue(report.text.contains("2 of 6 KEXTs changed, 1 added, 0 removed."), report.text)
        XCTAssertFalse(report.text.contains("SameKEXT"), report.text)
    }

    func testExtractReportJSONShape() throws {
        var summary = ExtractionSummary(directory: URL(fileURLWithPath: "/out/26B123-26B131"))
        let side = PairIndex.Side(uuid: "U", binary: "A/before/A", symbols: "A/before/A.symbols.txt")
        summary.extracted = [PairIndex.Item(name: "A", displayName: "A", kind: .kext, status: .changed, bundlePath: "A.kext", architecture: "arm64e", before: side, after: side)]
        summary.skipped = [PairIndex.Skipped(Self.components[1], requested: "arm64e", available: ["x86_64"])]
        summary.downloadedBytes = 42
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try JSONOutput.encode(ExtractReport(summary)).utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["directory", "extracted", "skipped", "downloadedBytes"])
        XCTAssertEqual(json["directory"] as? String, "/out/26B123-26B131")
        let skipped = try XCTUnwrap((json["skipped"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(skipped.keys), ["name", "displayName", "kind", "status", "reason", "requestedArchitecture", "availableArchitectures"])
        XCTAssertEqual(skipped["reason"] as? String, "architectureUnavailable")
    }

    func testReleaseListShowsTrainsAndBetas() {
        let text = ReleaseList.text([
            KDKReleaseOption(id: "26B7131", version: "27.2.1", build: "26B7131"),
            KDKReleaseOption(id: "26C5056a", version: "27.3", build: "26C5056a", isBeta: true),
        ])
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[1].contains("26B7xxx"), text)
        XCTAssertTrue(lines[2].contains("main") && lines[2].hasSuffix("beta"), text)
    }

    private static let components = [
        KEXTSelectionOption(id: "k", displayName: "kernel.release.t8152", relativeBundlePath: "System/Library/Kernels/kernel.release.t8152",
                            symbolKind: .dwarfDSYM, status: .changed, kind: .kernel, isHostKernel: true),
        KEXTSelectionOption(id: "k2", displayName: "kernel.release.t6000", relativeBundlePath: "System/Library/Kernels/kernel.release.t6000",
                            symbolKind: .dwarfDSYM, status: .identical, kind: .kernel),
        KEXTSelectionOption(id: "a", displayName: "FirstKEXT", relativeBundlePath: "FirstKEXT.kext", symbolKind: .dwarfDSYM, status: .changed),
        KEXTSelectionOption(id: "b", displayName: "SlowKEXT", relativeBundlePath: "SlowKEXT.kext", symbolKind: .machOSymbolsOnly, status: .changed),
        KEXTSelectionOption(id: "c", displayName: "SameKEXT", relativeBundlePath: "SameKEXT.kext", symbolKind: .dwarfDSYM, status: .identical),
        KEXTSelectionOption(id: "d", displayName: "NewKEXT", relativeBundlePath: "NewKEXT.kext", symbolKind: .dwarfDSYM, status: .added),
        KEXTSelectionOption(id: "dup1", displayName: "Dup", relativeBundlePath: "Dup.kext", symbolKind: .dwarfDSYM, status: .identical, outputName: "Dup.kext"),
        KEXTSelectionOption(id: "dup2", displayName: "Dup", relativeBundlePath: "Parent.kext/Contents/PlugIns/Dup.kext", symbolKind: .dwarfDSYM,
                            status: .identical, outputName: "Parent.kext_Contents_PlugIns_Dup.kext"),
    ]
}
