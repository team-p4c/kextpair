import Foundation

enum BOMIndex {
    /// `checksum` is the POSIX `cksum` CRC the BOM records for a regular file.
    struct Entry: Sendable { let rank: Int; let size: Int64; let approxOffset: Int64; var checksum: UInt32? }
    typealias Index = (components: [PackagedKEXT], entries: [String: Entry], totalUncompressedBytes: Int64)
    private typealias Row = (path: String, mode: Int, size: Int64, checksum: UInt32)

    /// Reads the BOM natively. File IDs record the order in which the package was built,
    /// which is exactly the order of the Payload's CPIO entries; `lsbom` sorts by path instead.
    static func parse(bomData data: Data) throws -> Index {
        let bad = KDKError.invalidBOM(String(localized: "the BOM structure is invalid"))
        guard data.prefix(8) == Data("BOMStore".utf8) else { throw bad }
        let table = Int(try data.be(16, as: UInt32.self)), vars = Int(try data.be(24, as: UInt32.self)), blocks = Int(try data.be(table, as: UInt32.self))
        func block(_ index: UInt32) throws -> Data {
            let at = Int(try data.be(table + 4 + Int(index) * 8, as: UInt32.self)), length = Int(try data.be(table + 8 + Int(index) * 8, as: UInt32.self))
            guard Int(index) < blocks, at <= data.count, length <= data.count - at else { throw bad }
            return data.subdata(in: at..<(at + length))
        }
        var tree: Data?, cursor = vars + 4
        for _ in 0..<min(Int(try data.be(vars, as: UInt32.self)), 64) {
            let index: UInt32 = try data.be(cursor), length = Int(try data.be(cursor + 4, as: UInt8.self))
            guard cursor + 5 + length <= data.count else { throw bad }
            if data.subdata(in: (cursor + 5)..<(cursor + 5 + length)) == Data("Paths".utf8) { tree = try block(index) }
            cursor += 5 + length
        }
        guard let tree, tree.prefix(4) == Data("tree".utf8) else { throw bad }
        var node = try block(try tree.be(8)), visited = 0, rows: [UInt32: (parent: UInt32, name: String, row: Row)] = [:]
        while visited <= blocks {
            visited += 1
            guard try node.be(0, as: UInt16.self) != 0 else { node = try block(try node.be(12)); continue }
            for i in 0..<Int(try node.be(2, as: UInt16.self)) {
                let info = try block(try node.be(12 + i * 8)), file = try block(try node.be(16 + i * 8)), attributes = try block(try info.be(4))
                rows[try info.be(0)] = (try file.be(0), String(decoding: file.dropFirst(4).prefix { $0 != 0 }, as: UTF8.self),
                                        ("", Int(try attributes.be(4, as: UInt16.self)), Int64(try attributes.be(18, as: UInt32.self)), try attributes.be(23)))
            }
            let forward: UInt32 = try node.be(4)
            guard forward != 0 else {
                return try index(rows.keys.sorted().compactMap { id in
                    var names: [String] = [], current = id
                    while let row = rows[current], names.count < 256 { (names, current) = (names + [row.name], row.parent) }
                    return rows[id].map { (names.reversed().joined(separator: "/"), $0.row.mode, $0.row.size, $0.row.checksum) }
                })
            }
            node = try block(forward)
        }
        throw bad
    }

    /// Parses `lsbom` output whose lines are already in Payload order.
    static func parseListing(_ text: String) throws -> Index {
        try index(text.utf8.split(separator: 0x0A).compactMap { line in
            let fields = line.split(separator: 0x09, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            return fields.count < 2 ? nil : (fields[0], Int(fields[1], radix: 8) ?? 0, fields.count > 3 ? Int64(fields[3]) ?? 0 : 0, fields.count > 4 ? UInt32(fields[4]) ?? 0 : 0)
        })
    }

    private static func index(_ rows: [Row]) throws -> Index {
        var entries: [String: Entry] = [:], binaries: [String: [String]] = [:], dwarfs: [String: [String]] = [:], cursor: Int64 = 0
        var kernels: [String: (binary: String?, dwarf: String?)] = [:]
        for (path, mode, listedSize, checksum) in rows {
            // A BOM records 32-bit sizes; anything larger is damage, not a file.
            guard (0...Int64(UInt32.max)).contains(listedSize) else { throw KDKError.invalidBOM(String(localized: "the BOM structure is invalid")) }
            let type = mode & 0o170000, size = type == 0o100000 || type == 0o120000 ? listedSize : 0
            entries[path] = Entry(rank: entries.count, size: size, approxOffset: cursor, checksum: type == 0o100000 ? checksum : nil)
            cursor += Int64(77 + path.utf8.count) + size
            guard type == 0o100000 else { continue }
            if path.hasPrefix(PackagedKEXT.kernelsPrefix) {
                try PackagedKEXT.validateArchivePath(path)
                let parts = path.dropFirst(PackagedKEXT.kernelsPrefix.count).split(separator: "/").map(String.init)
                if parts.count == 1, mode & 0o111 != 0, PackagedKEXT.isReleaseKernel(parts[0]) {
                    kernels[parts[0], default: (nil, nil)].binary = path
                } else if parts.count == 5, parts[0] == parts[4] + ".dSYM", parts[1...3].elementsEqual(["Contents", "Resources", "DWARF"]),
                          PackagedKEXT.isReleaseKernel(parts[4]) {
                    kernels[parts[4], default: (nil, nil)].dwarf = path
                }
                continue
            }
            guard path.hasPrefix(PackagedKEXT.extensionsPrefix) else { continue }
            try PackagedKEXT.validateArchivePath(path)
            let parts = path.dropFirst(2).split(separator: "/").map(String.init)
            guard let name = parts.last?.lowercased(), !name.hasSuffix("_development"), !name.hasSuffix("_kasan") else { continue }
            if mode & 0o111 != 0, let kext = parts.lastIndex(where: { $0.lowercased().hasSuffix(".kext") }),
               parts.count == kext + 2 || (parts.count == kext + 4 && parts[kext + 1] == "Contents" && parts[kext + 2] == "MacOS") {
                binaries["./" + parts[...kext].joined(separator: "/"), default: []].append(path)
            } else if let dsym = parts.lastIndex(where: { $0.lowercased().hasSuffix(".kext.dsym") }), parts.count == dsym + 5,
                      parts[(dsym + 1)...(dsym + 3)].elementsEqual(["Contents", "Resources", "DWARF"]) {
                dwarfs["./" + (parts[..<dsym] + [String(parts[dsym].dropLast(5))]).joined(separator: "/"), default: []].append(path)
            }
        }
        func preferred(_ paths: [String], _ name: String) -> String? {
            paths.min { ($0.hasSuffix("/" + name) ? 0 : 1, $0.count) < ($1.hasSuffix("/" + name) ? 0 : 1, $1.count) }
        }
        let kexts = binaries.compactMap { bundle, paths -> PackagedKEXT? in
            let displayName = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
            guard let binary = preferred(paths, displayName) else { return nil }
            let executable = (binary as NSString).lastPathComponent
            let dwarf = dwarfs[bundle].flatMap { $0.first { ($0 as NSString).lastPathComponent == executable } ?? preferred($0, displayName) }
            return PackagedKEXT(bundleArchivePath: bundle, binaryArchivePath: binary, dwarfArchivePath: dwarf, executableName: executable, displayName: displayName)
        }
        let kernelComponents = kernels.compactMap { name, paths in
            paths.binary.map { PackagedKEXT(kernel: name, binaryArchivePath: $0, dwarfArchivePath: paths.dwarf) }
        }
        return (PackagedKEXT.sorted(kernelComponents + kexts), entries, cursor)
    }

    private static let crcTable: [UInt32] = (0..<256).map { (0..<8).reduce(UInt32($0) << 24) { c, _ in c & 0x8000_0000 != 0 ? c << 1 ^ 0x04C1_1DB7 : c << 1 } }

    /// The POSIX `cksum` CRC: CRC-32/CKSUM over the bytes, then over the length.
    static func posixChecksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0, length = data.count
        data.withUnsafeBytes { for byte in $0 { crc = crc << 8 ^ crcTable[Int(crc >> 24 ^ UInt32(byte))] } }
        while length > 0 { (crc, length) = (crc << 8 ^ crcTable[Int(crc >> 24 ^ UInt32(length & 0xFF))], length >> 8) }
        return ~crc
    }
}
