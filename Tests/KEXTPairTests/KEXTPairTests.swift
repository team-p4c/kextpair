import Compression
import CryptoKit
import Foundation
import KEXTPairCore
import Security
import XCTest
@testable import KEXTPair

final class KEXTPairTests: XCTestCase {
    // MARK: - Model flow

    @MainActor
    func testCancellingWhileReadingKEXTsKeepsPairAndSelection() async throws {
        let service = ScriptedKDKPairService()
        let model = try await preparedModel(service: service)
        let slow = try XCTUnwrap(model.components.first { $0.id == "b" })
        model.toggleComponent(slow)
        model.extractSelectedComponents()
        XCTAssertEqual(model.phase, .readingKEXTs)
        try await waitUntil { service.didStartSlowArchitectureCheck }

        model.cancelCurrentOperation()
        try await waitUntil { model.phase == .ready }
        XCTAssertTrue(model.hasPreparedPair)
        XCTAssertEqual(model.selectedComponentIDs, ["b"])
        XCTAssertEqual(service.extractedComponentIDs, [])
    }

    @MainActor
    func testUnsharedArchitectureFailsAndKeepsThePair() async throws {
        let service = ScriptedKDKPairService()
        let model = try await preparedModel(service: service)
        model.selectAllFilteredComponents()
        model.architectureChoice = .specific("arm64")

        model.extractSelectedComponents()
        try await waitUntil { model.phase == .failed }
        XCTAssertEqual(model.errorMessage, ArchitectureChoiceError.notShared("arm64", shared: ["arm64e", "x86_64"]).errorDescription)
        XCTAssertTrue(model.hasPreparedPair)
        XCTAssertEqual(service.extractedComponentIDs, [])

        model.architectureChoice = .specific("x86_64")
        model.extractSelectedComponents()
        try await waitUntil { model.phase == .completed }
        XCTAssertEqual(service.extractedArchitecture, "x86_64")
    }

    func testAutomaticChoicePrefersArm64eAndSkipsUnnamedSlices() throws {
        XCTAssertEqual(try ArchitectureChoice.automatic.resolve(in: ["x86_64", "arm64e"]), "arm64e")
        XCTAssertEqual(try ArchitectureChoice.automatic.resolve(in: ["x86_64", "arm64"]), "arm64")
        XCTAssertEqual(try ArchitectureChoice.automatic.resolve(in: ["cpu_0x0100000C_subtype_0x00000C", "x86_64"]), "x86_64")
        XCTAssertThrowsError(try ArchitectureChoice.automatic.resolve(in: [])) { error in
            XCTAssertEqual(error as? ArchitectureChoiceError, .nothingShared)
        }
    }

    @MainActor
    func testTurningOffTheMirrorListsOnlyLocalDiskImages() async throws {
        let service = ScriptedKDKPairService()
        let model = makeModel(service: service)
        XCTAssertTrue(model.usesCommunityMirror)

        model.usesCommunityMirror = false
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle }
        XCTAssertEqual(service.lastIncludeMirror, false)
        XCTAssertTrue(model.releases.isEmpty)
        XCTAssertFalse(model.canPrepare)
    }

    @MainActor
    func testExtractionCompletesAndKeepsThePreparedPair() async throws {
        let service = ScriptedKDKPairService()
        let model = makeModel(service: service)
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle && model.releases.count == 2 }
        model.prepareSelectedPair()
        try await waitUntil { model.phase == .ready }
        model.selectAllFilteredComponents()
        XCTAssertEqual(model.selectedComponentIDs.count, 2)
        XCTAssertFalse(model.canExtract)

        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.setOutputDirectory(output)
        XCTAssertTrue(model.canExtract)

        model.extractSelectedComponents()
        try await waitUntil { model.phase == .completed }
        XCTAssertEqual(model.resultDirectory, output.standardizedFileURL)
        XCTAssertEqual(service.extractedComponentIDs, ["a", "b"])
        XCTAssertEqual(service.extractedArchitecture, "arm64e")
        XCTAssertTrue(model.hasPreparedPair)
        XCTAssertEqual(model.components.count, 2)
        XCTAssertTrue(model.canExtract)
        XCTAssertEqual(service.prepareCount, 1)
    }

    @MainActor
    func testBetaOnlyVersionIsVisibleByDefaultWithoutReplacingStableDefaults() async throws {
        // The mirror has 26.1 beta KDKs but no stable 26.1 KDK.
        let manifest = """
        [
          {"version":"26.2","build":"25C56","url":"https://example.invalid/25C56.dmg","fileSize":100},
          {"version":"26.1","build":"25B5062e","url":"https://example.invalid/25B5062e.dmg","fileSize":100},
          {"version":"26.1","build":"25B5057f","url":"https://example.invalid/25B5057f.dmg","fileSize":100},
          {"version":"15.7","build":"24G222","url":"https://example.invalid/24G222.dmg","fileSize":100}
        ]
        """
        let catalog = try KDKCatalog.decode(Data(manifest.utf8), includePrereleases: true).map {
            KDKReleaseOption(id: $0.id, version: $0.version, build: $0.build, isBeta: $0.isPrerelease)
        }
        let model = makeModel(service: ScriptedKDKPairService(releases: catalog))
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle && !model.releases.isEmpty }

        XCTAssertTrue(model.includeBetas)
        XCTAssertEqual(model.releases.filter { $0.version == "26.1" }.map(\.build), ["25B5062e", "25B5057f"])
        XCTAssertTrue(model.releases.first { $0.build == "25B5062e" }!.displayName.hasSuffix("Beta"))
        XCTAssertEqual(model.selectedAfterRelease?.build, "25C56")
        XCTAssertEqual(model.selectedBeforeRelease?.build, "24G222")

        model.beforeReleaseID = "25B5062e"
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle }
        XCTAssertEqual(model.selectedBeforeRelease?.build, "25B5062e")

        model.includeBetas = false
        model.refreshCatalog()
        try await waitUntil { model.phase == .idle }
        XCTAssertFalse(model.releases.contains { $0.version == "26.1" })
        XCTAssertEqual(model.selectedBeforeRelease?.build, "24G222")
        XCTAssertNotEqual(model.beforeReleaseID, model.afterReleaseID)
    }

    // MARK: - Catalog and file names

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

    func testImportsKDKDiskImagesByAppleFileName() throws {
        let cases = [
            ("Kernel_Debug_Kit_12.3.1_build_21E258.dmg", "12.3.1", "21E258", false),
            ("Kernel_Debug_Kit_26.1_build_25B5062e.dmg", "26.1", "25B5062e", true),
            ("Kernel_Debug_Kit_26.2_25C56.dmg", "26.2", "25C56", false),
            ("KDK_12.3.1_21E258.dmg", "12.3.1", "21E258", false),
            ("KDK_26.1_25B5062e.dmg", "26.1", "25B5062e", true),
        ]
        for (name, version, build, beta) in cases {
            let release = try KDKRelease.importedDiskImage(at: try fixtureFile(name))
            XCTAssertEqual(release.version, version, name)
            XCTAssertEqual(release.build, build, name)
            XCTAssertEqual(release.isPrerelease, beta, name)
            XCTAssertTrue(release.isLocalDiskImage, name)
        }
        let monterey = KDKRelease.parseVersionAndBuild(from: "Kernel_Debug_Kit_12_build_21A5506j.dmg")
        XCTAssertEqual(monterey?.version, "12.0")
        XCTAssertEqual(monterey?.build, "21A5506j")
        XCTAssertThrowsError(try KDKRelease.importedDiskImage(at: try fixtureFile("Kernel_Debug_Kit_11.6.5_build_20G527.dmg")))
    }

    // MARK: - Archive engine

    func testBOMListingFindsStandardLegacyNestedAndBinaryOnlyKEXTsInPayloadOrder() throws {
        let rows = """
        .\t40755\t0/0
        ./System/Library/Extensions/IOHIDFamily.kext.dSYM/Contents/Resources/DWARF/IOHIDFamily\t100644\t0/0\t30\t1
        ./System/Library/Extensions/IOHIDFamily.kext/Contents/MacOS/IOHIDFamily\t100755\t0/0\t20\t2
        ./System/Library/Extensions/IOGraphicsFamily.kext/IOGraphicsFamily\t100755\t0/0\t10\t3
        ./System/Library/Extensions/Parent.kext/Contents/PlugIns/AppleH16ANEInterface.kext/Contents/MacOS/AppleH16ANEInterface\t100755\t0/0\t5\t4
        ./System/Library/Extensions/Parent.kext/Contents/PlugIns/AppleH16ANEInterface.kext/Contents/MacOS/AppleH16ANEInterface_development\t100755\t0/0\t5\t5
        """
        let index = try BOMIndex.parseListing(rows)
        XCTAssertEqual(index.components.map(\.displayName), ["AppleH16ANEInterface", "IOGraphicsFamily", "IOHIDFamily"])
        XCTAssertEqual(index.components.last?.symbolAvailability, .dwarfCompanion)
        XCTAssertEqual(index.components.first?.symbolAvailability, .machOSymbolsOnly)
        XCTAssertFalse(index.components.contains { $0.executableName.hasSuffix("_development") })
        let dwarf = try XCTUnwrap(index.entries["./System/Library/Extensions/IOHIDFamily.kext.dSYM/Contents/Resources/DWARF/IOHIDFamily"])
        let binary = try XCTUnwrap(index.entries["./System/Library/Extensions/IOHIDFamily.kext/Contents/MacOS/IOHIDFamily"])
        XCTAssertLessThan(dwarf.rank, binary.rank)
        let dwarfPath = "./System/Library/Extensions/IOHIDFamily.kext.dSYM/Contents/Resources/DWARF/IOHIDFamily"
        XCTAssertEqual(binary.approxOffset, dwarf.approxOffset + 77 + Int64(dwarfPath.utf8.count) + dwarf.size)
        XCTAssertThrowsError(try BOMIndex.parseListing("./System/Library/Extensions/../x.kext/x\t100755\t0/0\t1\t1"))
    }

    func testPOSIXChecksumMatchesCksum() {
        XCTAssertEqual(BOMIndex.posixChecksum(Data("123456789".utf8)), 930_766_865)
        XCTAssertEqual(BOMIndex.posixChecksum(Data()), 4_294_967_295)
    }

    func testExtractsFilesFromRawCPIOAndFromXZCompressedPBZX() async throws {
        var files: [(String, Data)] = [(".", Data()), ("./System", Data())]
        for i in 0..<12 {
            files.append(("./System/Library/Extensions/K\(i).kext/K\(i)", Data((0..<1_500).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ i) })))
        }
        let cpio = CPIO.archive(files)
        let index = try BOMIndex.parseListing(files.map { path, data in
            "\(path)\t\(data.isEmpty ? "40755" : "100755")\t0/0\t\(data.count)\t\(BOMIndex.posixChecksum(data))"
        }.joined(separator: "\n"))
        let wanted: Set = ["./System/Library/Extensions/K3.kext/K3", "./System/Library/Extensions/K10.kext/K10"]
        let expected = Dictionary(uniqueKeysWithValues: files.filter { wanted.contains($0.0) })

        for payload in [cpio, try CPIO.pbzx(cpio, blockSize: 4_096)] {
            let found = try await PBZXExtractor.extract(paths: wanted, from: DataReader(payload), entries: index.entries,
                                                        totalUncompressed: index.totalUncompressedBytes)
            XCTAssertEqual(found, expected)
        }

        var corrupted = cpio
        let start = try XCTUnwrap(corrupted.range(of: Data("./System/Library/Extensions/K3.kext/K3\0".utf8))).upperBound
        corrupted[start + 10] ^= 0xFF
        do {
            _ = try await PBZXExtractor.extract(paths: wanted, from: DataReader(corrupted), entries: index.entries,
                                                totalUncompressed: index.totalUncompressedBytes)
            XCTFail("A file that does not match its BOM checksum was accepted")
        } catch KDKError.extractionFailed {}
    }

    func testRejectsPackageThatIsNotSignedByAppleSoftware() async throws {
        let toc = { (signature: String) in
            """
            <?xml version="1.0" encoding="UTF-8"?><xar><toc><creation-time>2026-01-01T00:00:00</creation-time>
            <checksum style="sha1"><offset>0</offset><size>20</size></checksum>\(signature)
            <file id="1"><name>Bom</name><data><offset>276</offset><length>4</length><size>4</size>
            <encoding style="application/octet-stream"/><archived-checksum style="sha1">00</archived-checksum></data></file>
            <file id="2"><name>Payload</name><data><offset>280</offset><length>4</length><size>4</size>
            <encoding style="application/octet-stream"/><archived-checksum style="sha1">00</archived-checksum></data></file></toc></xar>
            """
        }
        let unsigned = try XAR.package(toc(""), sign: nil)
        await assertUntrusted(unsigned, "no RSA signature")

        // A correct RSA signature from a self-signed certificate that copies Apple's intermediate name.
        let signature = """
        <signature style="RSA"><offset>20</offset><size>256</size><KeyInfo xmlns="http://www.w3.org/2000/09/xmldsig#">
        <X509Data><X509Certificate>\(Self.spoofedCertificate)</X509Certificate></X509Data></KeyInfo></signature>
        """
        let key = try XCTUnwrap(SecKeyCreateWithData(Data(base64Encoded: Self.spoofedKey, options: .ignoreUnknownCharacters)! as CFData,
                                                     [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil))
        let spoofed = try XAR.package(toc(signature), sign: key)
        await assertUntrusted(spoofed, "Apple Root CA")

        var tampered = spoofed
        let heap = 28 + Int(spoofed.subdata(in: 8..<16).reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        tampered[heap + 25] ^= 0x01
        await assertUntrusted(tampered, "RSA signature is invalid")
    }

    func testLocalDiskImageFixtureOpensWhenProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["KDK_TEST_DMG"] else {
            throw XCTSkip("Set KDK_TEST_DMG to a real KDK disk image to run this integration test")
        }
        let release = try KDKRelease.importedDiskImage(at: URL(fileURLWithPath: path))
        let archive = try await KDKArchive.open(release) { _, _, _ in }
        let kext = try XCTUnwrap(archive.components.first { $0.dwarfArchivePath != nil })
        let paths = Set([kext.binaryArchivePath, kext.dwarfArchivePath].compactMap { $0 })
        let files = try await archive.read(paths)
        XCTAssertEqual(Set(files.keys), paths)
        let binary = try MachOContainer.inspect(try XCTUnwrap(files[kext.binaryArchivePath]))
        let dwarf = try MachOContainer.inspect(try XCTUnwrap(kext.dwarfArchivePath.flatMap { files[$0] }))
        XCTAssertEqual(Set(binary.compactMap(\.uuid)), Set(dwarf.compactMap(\.uuid)))
    }

    // MARK: - Helpers

    private func assertUntrusted(_ package: Data, _ reason: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await XARPackage.open(DataReader(package))
            XCTFail("An untrusted package was opened", file: file, line: line)
        } catch KDKError.untrustedPackageSignature(let message) {
            XCTAssertTrue(reason.isEmpty || message.contains(reason), message, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    private func fixtureFile(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(name)
        try Data("fixture".utf8).write(to: url)
        return url
    }

    @MainActor
    private func preparedModel(service: ScriptedKDKPairService) async throws -> AppModel {
        let model = makeModel(service: service)
        model.refreshCatalog()
        try await waitUntil { model.releases.count == 2 && model.phase == .idle }
        model.prepareSelectedPair()
        try await waitUntil { model.phase == .ready && model.components.count == 2 }
        model.setOutputDirectory(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        return model
    }

    @MainActor
    private func makeModel(service: ScriptedKDKPairService) -> AppModel {
        let suite = "KEXTPairTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppModel(service: service, defaults: defaults)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static let spoofedCertificate = """
        MIIDMjCCAhqgAwIBAgIUNjORglmBvarB2u9fHznZtddUv+owDQYJKoZIhvcNAQELBQAwODE2MDQGA1UEAwwtQXBwbGUgU29mdHdh
        cmUgVXBkYXRlIENlcnRpZmljYXRpb24gQXV0aG9yaXR5MCAXDTI2MTIxNTE3MTk1NVoYDzIxMjYxMTIxMTcxOTU1WjA4MTYwNAYD
        VQQDDC1BcHBsZSBTb2Z0d2FyZSBVcGRhdGUgQ2VydGlmaWNhdGlvbiBBdXRob3JpdHkwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAw
        ggEKAoIBAQCKJeIYeGZl0AAl/hjDdGSbuJBDTXlOogOig9auHBB1gkwmWJvG7GBOi97bRcOGtlNQgmm7BwjcMdgGmqNFdRZxsCYn
        NvTSYH6nX9rEkPt8Uy0PqRAWJ6zUQrAzrvwEh9D6IrOYfQFrhch/Gu9RSzGAj+2Diut1UkB86JJfAVykdeRPlZv531fJX0j6WLF/
        iZ5RqCfPCWWhnr2lgNf4kHSBP2QHn+WsbJglXfTPmpusuVNBmm+0mb+2SirfrI/Zfdnbqz1+T9uGvilI7/NXYvV8Rori+CuXO3qt
        faT6ubkZIUq0otsUSpSeDl0OnvRAv3a/JVzNs90pAH+WSF/deGO1AgMBAAGjMjAwMB0GA1UdDgQWBBTYHGY3BalowRnh6WQhDurq
        SSgLaDAPBgNVHRMBAf8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQAW43O2YfdkF9kz3PQIpgAGPy6NT7BOXbP7FGLpmiuABGrV
        oDxgatzec+Msf4+8uwrU4/OJRXCLXv7wIVe3byi7GpH26xPueN4l5pr+xE3ssHCZB0bUhsxBCGdKwFrWFlEx3+sjw6BLlotqbIVF
        uY7ixamRZo9rEvKovSUjgfKbR9pK6Y50xSnQQQnnqg4Yh0scltQZNZJziCVWeXKNQVIXGZ+I6LKrmjD0TuSK1fJSVeS7eBQsWCqJ
        eY1HF17KYS39e9IdhwjGrRhmTitACzw/nfZ3HPcOLoppqn47YNcwSla+JTGWYtUpDMFs23Rts6a+2/Fea7Z8cA0i0N5mvS0s
        """
    private static let spoofedKey = """
        MIIEpAIBAAKCAQEAiiXiGHhmZdAAJf4Yw3Rkm7iQQ015TqIDooPWrhwQdYJMJlibxuxgTove20XDhrZTUIJpuwcI3DHYBpqjRXUW
        cbAmJzb00mB+p1/axJD7fFMtD6kQFies1EKwM678BIfQ+iKzmH0Ba4XIfxrvUUsxgI/tg4rrdVJAfOiSXwFcpHXkT5Wb+d9XyV9I
        +lixf4meUagnzwlloZ69pYDX+JB0gT9kB5/lrGyYJV30z5qbrLlTQZpvtJm/tkoq36yP2X3Z26s9fk/bhr4pSO/zV2L1fEaK4vgr
        lzt6rX2k+rm5GSFKtKLbFEqUng5dDp70QL92vyVczbPdKQB/lkhf3XhjtQIDAQABAoIBAAMhZH1F5JpociT8idRm3yh6MEIeKxkv
        RRkaBLO2CGCXA3zg9dvawBelRi4sQuNa8VNepJe03XV2MIrq6SU8bH8iA8or1v2r/WK8kEAFnVCyiz2AZHTa7E10dkPWsniO9C1o
        BFP4n3qvn3hBTcf94Uftlm8sS6MvBZuBR6hmMCThAse9ifIJT+tN9uyrW+3+hSLcyZy39cAVTxjT2RNooKzmiI3aXyDLVgT6pOhF
        H8cytz8oAfJu9wFIrFBAKtk74Ysy7swcLRp3VdD9D0bcmtWYhwye06qj6FFeCkYTzlTisewlpFWQ6eWrL9SFO6zzWuSXQCtMGyfh
        HbZEGEvHydcCgYEAv06puQlA2j3PjZF6Z5c1OcRh88XRkUS0caJxwrmIPLGTenvtoy0IoPAQy7D/vYU+9n9d51xFenCGfkB8XEn2
        Ii/rikqxy7+DPDxUDTPupN0+ybg5ygO8HIS7JmpSAjaA1f8Yi//5xMPRuNsS9gKiAiVK7IBRBoXLoM6EDf7aUx8CgYEAuN1B1hWf
        47LPj2qw5e0tZkvB6qMU2oY6PSnd4m92CSCxMKkf+/1Cp3OjfpYyJko2zEmZUWocsBtNkDduBTHNARRjj/RSHXVF4pbFJq9Ajdsw
        3gpFXlsXVHupxSi0FUfibNslPAtlLxqoDE8kSKGAHz6Auv9DBHHI0e7+FPEPYqsCgYEAuGLbFusiRLcamvpCniGRPXJYbpqVmIw9
        1uCZAPPNqaIF4SIdMw8up996cLjSZRpOS0sLePjoRlC6cGk688CdqOnC/fFsWFLn7GDBKlCJjQFpiQc1O85Jurr7ntUO4e8iUh+i
        yx0W4V1Tf/Y22kJDYAoNotEyRzUhxIYHpW2jhEUCgYA6I4OoE6b0UnEKlrBJr3zetianZ2CQlTRNthQNOaaymjB/sEDZ3D2RMkIR
        9qSQ/DgdqWvpeejJzdxn5bbZNV9W3pWtWVZV42L2LxqT3vv7YRsOScalNRqyPC4ZToLMSo5AU+9y4daRqN1++YjcusXzjZGovczS
        4gIZXANWjLWc/wKBgQCYP5ZTdfTQu/iBr21nArNnoraM0AI/ERGC6te8nR65EEZamzdYCM+yDOdxcvj2B87Zw0STMgQtTjzwjoYv
        BTKYi6jT86JSlsU5VvTJsnmB98v51hDncjI6Kl30e/WWDSgUgQwba8H9NdFGCbhxjIzVH0XHPleHf77Ncf4JLwmm7A==
        """
}

private struct DataReader: ByteReading {
    let data: Data
    init(_ data: Data) { self.data = data }
    var length: UInt64 { UInt64(data.count) }
    func read(offset: UInt64, length: Int) async throws -> Data {
        guard offset <= UInt64(data.count), length <= data.count - Int(offset) else { throw KDKError.malformedDiskImage("out of range") }
        return data.subdata(in: Int(offset)..<(Int(offset) + length))
    }
}

/// Builds odc CPIO archives and pbzx payloads the way Apple's packages store them.
private enum CPIO {
    static func archive(_ files: [(String, Data)]) -> Data {
        var out = Data()
        for (index, (name, data)) in (files + [("TRAILER!!!", Data())]).enumerated() {
            let mode = name == "TRAILER!!!" ? 0 : data.isEmpty ? 0o40755 : 0o100755
            let fields = [(0, 6), (index + 1, 6), (mode, 6), (0, 6), (0, 6), (1, 6), (0, 6), (0, 11), (name.utf8.count + 1, 6), (data.count, 11)]
            out += Data(("070707" + fields.map { value, width in
                let octal = String(value, radix: 8)
                return String(repeating: "0", count: width - octal.count) + octal
            }.joined() + name).utf8) + [0] + data
        }
        return out
    }

    static func pbzx(_ raw: Data, blockSize: Int) throws -> Data {
        var out = Data("pbzx".utf8) + bigEndian(UInt64(blockSize))
        for start in stride(from: 0, to: raw.count, by: blockSize) {
            let chunk = raw.subdata(in: start..<min(start + blockSize, raw.count))
            var encoded = Data(count: chunk.count + 4_096)
            let size = encoded.withUnsafeMutableBytes { dst in
                chunk.withUnsafeBytes { src in
                    compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                              src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZMA)
                }
            }
            guard size > 0 else { throw CocoaError(.coderInvalidValue) }
            out += bigEndian(UInt64(chunk.count)) + bigEndian(UInt64(size)) + encoded.prefix(size)
        }
        return out
    }
}

/// Builds a XAR whose TOC checksum is correct and, when a key is given, whose RSA signature is correct too.
private enum XAR {
    static func package(_ toc: String, sign key: SecKey?) throws -> Data {
        let xml = Data(toc.utf8)
        var deflated = Data(count: xml.count + 1_024)
        let size = deflated.withUnsafeMutableBytes { dst in
            xml.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        let compressed = Data([0x78, 0x9C]) + deflated.prefix(size)
        var heap = Data(Insecure.SHA1.hash(data: compressed))
        if let key {
            var error: Unmanaged<CFError>?
            guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA1, compressed as CFData, &error) as Data? else {
                throw error!.takeRetainedValue() as Error
            }
            heap += signature
        } else {
            heap += Data(count: 256)
        }
        heap += Data("BOM!PBZX".utf8)
        return Data("xar!".utf8) + bigEndian(UInt16(28)) + bigEndian(UInt16(1)) + bigEndian(UInt64(compressed.count))
            + bigEndian(UInt64(xml.count)) + bigEndian(UInt32(1)) + compressed + heap
    }
}

private func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

/// Answers immediately, except that reading KEXT "b" alone takes ten seconds,
/// so a test can cancel while the KEXTs are being read.
private final class ScriptedKDKPairService: KDKPairServicing, @unchecked Sendable {
    private let lock = NSLock()
    private let releases: [KDKReleaseOption]
    private let options = [
        KEXTSelectionOption(id: "a", displayName: "FirstKEXT", relativeBundlePath: "FirstKEXT.kext", symbolKind: .dwarfDSYM),
        KEXTSelectionOption(id: "b", displayName: "SlowKEXT", relativeBundlePath: "SlowKEXT.kext", symbolKind: .machOSymbolsOnly),
    ]
    private var state = State()

    private struct State {
        var slowArchitectureCheckStarted = false, includeMirror: Bool?, extracted: [String] = [], architecture: String?, prepareCount = 0
    }

    init(releases: [KDKReleaseOption] = [KDKReleaseOption(id: "v", version: "1.0", build: "1A1"), KDKReleaseOption(id: "p", version: "1.1", build: "1A2")]) {
        self.releases = releases
    }

    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    var didStartSlowArchitectureCheck: Bool { withState { $0.slowArchitectureCheckStarted } }
    var lastIncludeMirror: Bool? { withState { $0.includeMirror } }
    var extractedComponentIDs: [String] { withState { $0.extracted } }
    var extractedArchitecture: String? { withState { $0.architecture } }
    var prepareCount: Int { withState { $0.prepareCount } }

    func fetchReleases(includeBetas: Bool, includeMirror: Bool) async throws -> [KDKReleaseOption] {
        withState { $0.includeMirror = includeMirror }
        return includeMirror ? releases.filter { includeBetas || !$0.isBeta } : []
    }

    func importKDKDiskImages(_ urls: [URL], includeBetas: Bool) async throws -> [KDKReleaseOption] { releases }

    func preparePair(before: KDKReleaseOption, after: KDKReleaseOption, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> PreparedKDKPair {
        withState { $0.prepareCount += 1 }
        return PreparedKDKPair(before: before, after: after)
    }

    func components(in pair: PreparedKDKPair) async throws -> [KEXTSelectionOption] { options }

    func architectures(for components: [KEXTSelectionOption], in pair: PreparedKDKPair) async throws -> [String] {
        if components.map(\.id) == ["b"] {
            withState { $0.slowArchitectureCheckStarted = true }
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
        try Task.checkCancellation()
        return ["arm64e", "x86_64"]
    }

    func extract(components: [KEXTSelectionOption], architecture: String, in pair: PreparedKDKPair, outputDirectory: URL,
                 overwrite: Bool, progress: @escaping @Sendable (ServiceProgress) -> Void) async throws -> URL {
        withState { ($0.extracted, $0.architecture) = (components.map(\.id), architecture) }
        progress(ServiceProgress(stage: .extractingBefore, fractionCompleted: 0.5, message: "extracting"))
        return outputDirectory
    }
}
