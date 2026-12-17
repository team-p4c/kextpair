import Compression
import Foundation
import KEXTPairCore
import Security
import XCTest
@testable import KEXTPairKit

final class ArchiveTests: XCTestCase {
    // MARK: - Bill of materials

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

    func testBOMListingFindsReleaseKernelsWithTheirDSYMsAndSkipsOtherVariants() throws {
        let rows = """
        ./System/Library/Kernels/kernel\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.dSYM/Contents/Info.plist\t100644\t0/0\t10\t1
        ./System/Library/Kernels/kernel.dSYM/Contents/Resources/DWARF/kernel\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.development.t8152\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.kasan.t8152\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.kasan.t8152.dSYM/Contents/Resources/DWARF/kernel.kasan.t8152\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.release.t8152\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.release.t8152.dSYM/Contents/Resources/DWARF/kernel.release.t8152\t100755\t0/0\t10\t1
        ./System/Library/Kernels/kernel.release.vmapple\t100755\t0/0\t10\t1
        ./System/Library/Extensions/Zed.kext/Zed\t100755\t0/0\t10\t1
        """
        let index = try BOMIndex.parseListing(rows)
        XCTAssertEqual(index.components.map(\.displayName), ["kernel", "kernel.release.t8152", "kernel.release.vmapple", "Zed"])
        let kernel = try XCTUnwrap(index.components.first { $0.displayName == "kernel.release.t8152" })
        XCTAssertEqual(kernel.kind, .kernel)
        XCTAssertEqual(kernel.executableName, "kernel.release.t8152")
        XCTAssertEqual(kernel.bundlePath, "System/Library/Kernels/kernel.release.t8152")
        XCTAssertEqual(kernel.dwarfArchivePath, "./System/Library/Kernels/kernel.release.t8152.dSYM/Contents/Resources/DWARF/kernel.release.t8152")
        XCTAssertEqual(index.components[0].dwarfArchivePath, "./System/Library/Kernels/kernel.dSYM/Contents/Resources/DWARF/kernel")
        XCTAssertNil(index.components[2].dwarfArchivePath)
        XCTAssertThrowsError(try BOMIndex.parseListing("./System/Library/Kernels/../kernel\t100755\t0/0\t1\t1"))
    }

    func testPOSIXChecksumMatchesCksum() {
        XCTAssertEqual(BOMIndex.posixChecksum(Data("123456789".utf8)), 930_766_865)
        XCTAssertEqual(BOMIndex.posixChecksum(Data()), 4_294_967_295)
    }

    // MARK: - Payload

    func testExtractsFilesFromRawCPIOAndFromXZCompressedPBZX() async throws {
        var files: [(String, Data)] = [(".", Data()), ("./System", Data())]
        for i in 0..<12 {
            files.append(("./System/Library/Extensions/K\(i).kext/K\(i)", Data((0..<1_500).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ i) })))
        }
        let cpio = CPIO.archive(files)
        let index = try BOMIndex.parseListing(CPIO.listing(files))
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

    func testReadsVersionAndBuildFromThePackagesSystemVersion() async throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["ProductVersion": "27.2.1", "ProductBuildVersion": "26B131"], format: .xml, options: 0)
        let (archive, _) = try FixtureKDK.archive(build: "unknown", files: [
            ("./System/Library/CoreServices/SystemVersion.plist", plist), ("./System/Library/Extensions/A.kext/A", Data([1])),
        ])
        let declared = try await archive.systemVersion()
        XCTAssertEqual(declared?.version, "27.2.1")
        XCTAssertEqual(declared?.build, "26B131")

        let bogus = try PropertyListSerialization.data(fromPropertyList: ["ProductVersion": "../x", "ProductBuildVersion": "26B131"], format: .xml, options: 0)
        let (rejected, _) = try FixtureKDK.archive(build: "unknown", files: [("./System/Library/CoreServices/SystemVersion.plist", bogus)])
        let none = try await rejected.systemVersion()
        XCTAssertNil(none)
    }

    // MARK: - Signature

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
        let release = try await KDKRelease.importedDiskImage(at: URL(fileURLWithPath: path))
        let archive = try await KDKArchive.open(release) { _, _, _ in }
        let kext = try XCTUnwrap(archive.components.first { $0.kind == .kext && $0.dwarfArchivePath != nil })
        let paths = Set([kext.binaryArchivePath, kext.dwarfArchivePath].compactMap { $0 })
        let files = try await archive.read(paths)
        XCTAssertEqual(Set(files.keys), paths)
        let binary = try MachOContainer.inspect(try XCTUnwrap(files[kext.binaryArchivePath]))
        let dwarf = try MachOContainer.inspect(try XCTUnwrap(kext.dwarfArchivePath.flatMap { files[$0] }))
        XCTAssertEqual(Set(binary.compactMap(\.uuid)), Set(dwarf.compactMap(\.uuid)))
    }

    // MARK: - Crafted input that used to trap

    /// 1.0.0 added the chunk offset to the data base before checking the chunk type, so a
    /// zero-filled chunk with a huge offset overflowed and crashed the app.
    func testZeroFillChunkWithHugeOffsetIsAccepted() async throws {
        let image = try CraftedUDIF.image([(2, 0, 4, 0xFFFF_FFFF_FFFF_FFF0, 0)])
        let volume = try await UDIFImage.open(DataReader(image))
        let bytes = try await volume.read(offset: 0, length: 2048)
        XCTAssertEqual(bytes, Data(count: 2048))
    }

    func testCompressedChunkWhoseOffsetOverflowsIsRejected() async throws {
        let image = try CraftedUDIF.image([(0x8000_0005, 0, 4, 0xFFFF_FFFF_FFFF_FFF0, 16)])
        do {
            _ = try await UDIFImage.open(DataReader(image))
            XCTFail("An out-of-range chunk was accepted")
        } catch KDKError.malformedDiskImage {}
    }

    /// 1.0.0 summed extent sizes unchecked, so a catalog with enough huge extents crashed the app.
    func testForkExtentsThatOverflowAreRejected() async throws {
        let reader = ForkReader(volume: DataReader(Data(count: 4096)), blockSize: 1 << 20, length: 1,
                                extents: Array(repeating: (start: 0, count: UInt64(UInt32.max)), count: 5000))
        XCTAssertNil(reader.coveredBytes)
        let huge = ForkReader(volume: DataReader(Data(count: 4096)), blockSize: 1 << 20, length: 4096,
                              extents: [(start: UInt64.max / 2, count: 1)])
        do {
            _ = try await huge.read(offset: 0, length: 16)
            XCTFail("An extent past the end of the address space was read")
        } catch KDKError.malformedDiskImage {}
    }

    /// 1.0.0 added listed sizes unchecked into the running payload offset.
    func testBOMListingWithHugeSizesIsRejected() {
        XCTAssertThrowsError(try BOMIndex.parseListing(hugeListing)) {
            guard case KDKError.invalidBOM = $0 else { return XCTFail("\($0)") }
        }
    }

    /// The TOC is parsed before its signature is checked, so it must never load a file named by an external entity.
    func testTOCNeverLoadsExternalEntities() throws {
        let secret = FileManager.default.temporaryDirectory.appendingPathComponent("KEXTPairXXE-\(UUID().uuidString)")
        try Data("SECRET".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        let xml = """
        <?xml version="1.0"?><!DOCTYPE xar [<!ENTITY x SYSTEM "\(secret.absoluteString)">]><xar><toc><a>&x;</a></toc></xar>
        """
        let toc = try XARPackage.parseTOC(Data(xml.utf8))
        XCTAssertFalse(toc.xmlString.contains("SECRET"))
        XCTAssertNotEqual(try toc.nodes(forXPath: "/xar/toc/a").first?.stringValue, "SECRET")
    }

    // MARK: - HTTP

    func testRangeRequestsRetryTransientFailuresAndReuseTheRedirectTarget() async throws {
        let origin = URL(string: "https://github.example/release/KDK.dmg")!, signed = URL(string: "https://objects.example/signed?sig=1")!
        let body = Data((0..<64).map { UInt8($0) })
        let failures = Counter()
        let session = StubURLProtocol.install { request in
            let range = request.value(forHTTPHeaderField: "Range")!.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            if range == [0, 0] { return (206, ["Content-Range": "bytes 0-0/64"], body.prefix(1), signed) }
            // The second range fails twice with a 503 and a timeout before it succeeds.
            if range == [16, 31], failures.next() < 2 {
                if failures.value == 1 { return (503, [:], Data(), nil) }
                throw URLError(.timedOut)
            }
            return (206, ["Content-Range": "bytes \(range[0])-\(range[1])/64"], body.subdata(in: range[0]..<(range[1] + 1)), request.url)
        }
        let reader = try await HTTPByteReader.open(origin, session: session, retryDelay: 0.001)
        XCTAssertEqual(reader.length, 64)
        XCTAssertEqual(reader.resolvedURL, signed)
        let first = try await reader.read(offset: 0, length: 16)
        let second = try await reader.read(offset: 16, length: 16)
        XCTAssertEqual(first + second, body.prefix(32))
        XCTAssertEqual(StubURLProtocol.requests.dropFirst(), [signed, signed, signed, signed])
    }

    func testExpiredSignedURLIsResolvedAgainAndPermanentErrorsAreNotRetried() async throws {
        let origin = URL(string: "https://github.example/release/KDK.dmg")!
        let generation = Counter()
        let session = StubURLProtocol.install { request in
            let range = request.value(forHTTPHeaderField: "Range")!.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            if range == [40, 47], request.url == origin { return (404, [:], Data(), nil) }
            if request.url == origin {
                let signed = URL(string: "https://objects.example/signed?gen=\(generation.next())")!
                return (206, ["Content-Range": "bytes \(range[0])-\(range[1])/64"], Data(count: range[1] - range[0] + 1), signed)
            }
            // Only the newest signature is valid.
            guard request.url?.query == "gen=\(generation.value - 1)" else { return (403, [:], Data(), nil) }
            if range == [40, 47] { return (404, [:], Data(), nil) }
            return (206, ["Content-Range": "bytes \(range[0])-\(range[1])/64"], Data(count: range[1] - range[0] + 1), nil)
        }
        let reader = try await HTTPByteReader.open(origin, session: session, retryDelay: 0.001)
        _ = try await reader.read(offset: 8, length: 8)
        _ = generation.next() // The signed URL expires.
        let data = try await reader.read(offset: 16, length: 8)
        XCTAssertEqual(data.count, 8)
        XCTAssertEqual(reader.resolvedURL?.query, "gen=2")
        XCTAssertEqual(StubURLProtocol.requests.map { $0.query ?? "origin" }, ["origin", "gen=0", "gen=0", "origin"])

        let before = StubURLProtocol.requests.count
        do {
            _ = try await reader.read(offset: 40, length: 8)
            XCTFail("A 404 from the server was accepted")
        } catch KDKError.httpStatus(let status) {
            XCTAssertEqual(status, 404)
        }
        // A 404 from the signed URL resolves it once more through the original URL, whose 404 is final.
        XCTAssertEqual(StubURLProtocol.requests.count - before, 2)
    }

    func testServerErrorsGiveUpAfterThreeAttempts() async throws {
        let session = StubURLProtocol.install { _ in (500, [:], Data(), nil) }
        do {
            _ = try await HTTPByteReader.open(URL(string: "https://github.example/KDK.dmg")!, session: session, retryDelay: 0.001)
            XCTFail("A 500 was accepted")
        } catch KDKError.httpStatus(let status) {
            XCTAssertEqual(status, 500)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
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

/// A thread-safe counter for scripted HTTP replies.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    /// Returns the current value, then increments it.
    func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count - 1 }
}
