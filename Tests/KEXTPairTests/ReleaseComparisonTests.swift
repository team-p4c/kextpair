import KEXTPairCore
import XCTest
@testable import KEXTPair

final class ReleaseComparisonTests: XCTestCase {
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

    func testOlderMajorCanHaveLaterDateAndNeitherProvesPatchState() {
        let sequoia = KDKReleaseOption(id: "a", version: "15.0", build: "24A335", catalogDate: "2024-09-16T10:00:00")
        let sonoma = KDKReleaseOption(id: "b", version: "14.7.1", build: "23H222", catalogDate: "2024-10-28T10:00:00")

        // Different families only; the dates are in order.
        XCTAssertEqual(ReleaseComparison.warnings(from: sequoia, to: sonoma).count, 1)
        // Different families and the "patched" side is listed earlier.
        XCTAssertEqual(ReleaseComparison.warnings(from: sonoma, to: sequoia).count, 2)

        XCTAssertEqual(ReleaseComparison.catalogDay(sonoma.catalogDate), "2024-10-28")
        XCTAssertNil(ReleaseComparison.catalogDay("2024-99-99"))
        XCTAssertNil(ReleaseComparison.catalogDay("9999-01-01T00:00:00"))
        XCTAssertNil(ReleaseComparison.catalogDay(nil))

        // A placeholder date is reported as unusable rather than compared.
        let placeholder = KDKReleaseOption(id: "c", version: "15.1", build: "24B83", catalogDate: "9999-01-01")
        XCTAssertEqual(ReleaseComparison.warnings(from: placeholder, to: sequoia).count, 1)
    }

    func testBetaSelectionWarnsAndSameFamilyStablePairDoesNot() {
        let older = KDKReleaseOption(id: "a", version: "14.7.1", build: "23H222", catalogDate: "2024-10-28")
        let newer = KDKReleaseOption(id: "b", version: "14.7.2", build: "23H311", catalogDate: "2024-12-11")
        let beta = KDKReleaseOption(id: "c", version: "14.8", build: "23J5010a", isBeta: true, catalogDate: "2025-01-10")
        XCTAssertTrue(ReleaseComparison.warnings(from: older, to: newer).isEmpty)
        XCTAssertEqual(ReleaseComparison.warnings(from: newer, to: beta).count, 1)
    }
}
