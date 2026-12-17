import Foundation
import KEXTPairCore
import XCTest
@testable import KEXTPairKit

final class ReleaseTests: XCTestCase {
    func testCatalogDecodesStableReleaseAndFiltersPrerelease() throws {
        let manifest = """
        [
          {"version":"26.5","build":"25F71","url":"https://example.invalid/25F71.dmg","fileSize":1179313408,"date":"2026-05-01T21:57:00"},
          {"version":"26.5","build":"25F5058e","url":"https://example.invalid/25F5058e.dmg","fileSize":100},
          {"version":"26.4","build":"25E1","url":"http://example.invalid/insecure.dmg","fileSize":100}
        ]
        """
        XCTAssertEqual(try KDKCatalog.decode(Data(manifest.utf8)).map(\.build), ["25F71"])
        XCTAssertEqual(Set(try KDKCatalog.decode(Data(manifest.utf8), includePrereleases: true).map(\.build)), ["25F71", "25F5058e"])
        XCTAssertThrowsError(try KDKCatalog.decode(Data("[]".utf8)))
    }

    /// Files that are not real packages fall back to Apple's file name pattern.
    func testImportsKDKDiskImagesByAppleFileName() async throws {
        let cases = [
            ("Kernel_Debug_Kit_12.3.1_build_21E258.dmg", "12.3.1", "21E258", false),
            ("Kernel_Debug_Kit_26.1_build_25B5062e.dmg", "26.1", "25B5062e", true),
            ("Kernel_Debug_Kit_26.2_25C56.dmg", "26.2", "25C56", false),
            ("KDK_12.3.1_21E258.dmg", "12.3.1", "21E258", false),
            ("KDK_26.1_25B5062e.dmg", "26.1", "25B5062e", true),
        ]
        for (name, version, build, beta) in cases {
            let release = try await KDKRelease.importedDiskImage(at: try fixtureFile(name))
            XCTAssertEqual(release.version, version, name)
            XCTAssertEqual(release.build, build, name)
            XCTAssertEqual(release.isPrerelease, beta, name)
            XCTAssertTrue(release.isLocalDiskImage, name)
        }
        let monterey = KDKRelease.parseVersionAndBuild(from: "Kernel_Debug_Kit_12_build_21A5506j.dmg")
        XCTAssertEqual(monterey?.version, "12.0")
        XCTAssertEqual(monterey?.build, "21A5506j")
        for name in ["Kernel_Debug_Kit_11.6.5_build_20G527.dmg", "my-kdk.dmg"] {
            do {
                _ = try await KDKRelease.importedDiskImage(at: try fixtureFile(name))
                XCTFail("\(name) was accepted")
            } catch KDKError.unsupportedLocalKDK {}
        }
        XCTAssertTrue(KDKRelease.isPlausible(version: "27.2.1", build: "26B131"))
        XCTAssertTrue(KDKRelease.isPlausible(version: "27.0", build: "26A5425a"))
        XCTAssertFalse(KDKRelease.isPlausible(version: "27.2", build: "../26B131"))
    }

    func testBuildTrainsTellDeviceSpecificBuildsFromTheMainTrain() {
        XCTAssertNil(BuildTrain(build: "26B123").prefix)
        XCTAssertNil(BuildTrain(build: "26C5056a").prefix, "betas count as the main train")
        XCTAssertEqual(BuildTrain(build: "26B7124").prefix, "26B7")
        XCTAssertEqual(BuildTrain(build: "26B7131"), BuildTrain(build: "26B7124"))
        XCTAssertNotEqual(BuildTrain(build: "26B8132"), BuildTrain(build: "26B7131"))
        XCTAssertEqual(BuildTrain(build: "26B7124").label, "26B7xxx train")
        XCTAssertTrue(BuildTrain(build: "26B131").isMain)
    }

    func testFamiliesAreExplicitAndUnknownNamesAreNotInvented() {
        let cases = [("12.7.6", "Monterey"), ("13.7", "Ventura"), ("14.7.1", "Sonoma"),
                     ("15.0", "Sequoia"), ("26.1", "Tahoe"), ("27.0", "Golden Gate")]
        for (version, family) in cases {
            let release = KDKReleaseOption(id: "id", version: version, build: "23A123")
            XCTAssertEqual(release.familyName, family)
            XCTAssertTrue(release.displayName.contains(family))
        }
        XCTAssertNil(MacOSPlatform.familyName(for: "99.0"))
        XCTAssertEqual(MacOSPlatform.displayName(version: "99.0", build: "99A1"), "macOS 99.0 (99A1)")
    }

    func testWarningsCoverFamiliesTrainsAndBetasButNotCatalogDates() {
        let sequoia = KDKReleaseOption(id: "a", version: "15.0", build: "24A335", catalogDate: "2024-09-16T10:00:00")
        let sonoma = KDKReleaseOption(id: "b", version: "14.7.1", build: "23H222", catalogDate: "2024-10-28T10:00:00")
        XCTAssertEqual(ReleaseComparison.warnings(from: sequoia, to: sonoma).count, 1)
        // Mirror dates are upload dates, so a "patched" build listed earlier is not a warning.
        XCTAssertEqual(ReleaseComparison.warnings(from: sonoma, to: sequoia).count, 1)
        XCTAssertEqual(ReleaseComparison.catalogDay(sonoma.catalogDate), "2024-10-28")
        XCTAssertNil(ReleaseComparison.catalogDay("2024-99-99"))
        XCTAssertNil(ReleaseComparison.catalogDay("9999-01-01T00:00:00"))

        let main = KDKReleaseOption(id: "26B123", version: "27.2", build: "26B123")
        let device = KDKReleaseOption(id: "26B7131", version: "27.2.1", build: "26B7131")
        let warnings = ReleaseComparison.warnings(from: main, to: device)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("26B7xxx"), warnings[0])
        XCTAssertTrue(ReleaseComparison.warnings(from: KDKReleaseOption(id: "26B7124", version: "27.2", build: "26B7124"), to: device).isEmpty)

        let older = KDKReleaseOption(id: "a", version: "14.7.1", build: "23H222")
        let newer = KDKReleaseOption(id: "b", version: "14.7.2", build: "23H311")
        let beta = KDKReleaseOption(id: "c", version: "14.8", build: "23J5010a", isBeta: true)
        XCTAssertTrue(ReleaseComparison.warnings(from: older, to: newer).isEmpty)
        XCTAssertEqual(ReleaseComparison.warnings(from: newer, to: beta).count, 1)
    }

    func testHostKernelIsReadFromTheKernelVersionString() {
        let arm = "Darwin Kernel Version 27.3.0: Sat Nov 14 16:57:33 PST 2026; root:xnu-13432.61.2~6/RELEASE_ARM64_T8152"
        XCTAssertEqual(HostKernel.kernelName(fromVersion: arm), "kernel.release.t8152")
        XCTAssertEqual(HostKernel.kernelName(fromVersion: "root:xnu-1~1/DEVELOPMENT_ARM64_T6000\n"), "kernel.release.t6000")
        XCTAssertEqual(HostKernel.kernelName(fromVersion: "root:xnu-1~1/RELEASE_ARM64_VMAPPLE"), "kernel.release.vmapple")
        XCTAssertEqual(HostKernel.kernelName(fromVersion: "root:xnu-1~1/RELEASE_X86_64"), "kernel")
        XCTAssertNil(HostKernel.kernelName(fromVersion: "something else"))
        XCTAssertNil(HostKernel.kernelName(fromVersion: nil))
    }

    private func fixtureFile(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(name)
        try Data("fixture".utf8).write(to: url)
        return url
    }
}
