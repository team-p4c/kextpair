import Foundation

/// One validated Mach-O image inside a thin or universal container.
public struct MachOSlice: Equatable, Sendable {
    public let architecture: String
    public let rawCPUType: UInt32
    public let rawCPUSubtype: UInt32
    public let uuid: String?
    /// Byte range of the image, relative to the start of the inspected data.
    public let range: Range<Int>
}

/// Dependency-free Mach-O reader for untrusted input: every offset and size
/// is bounds-checked before use.
public enum MachOContainer {
    public static func isValidArchitectureName(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }
    }

    public static func inspect(_ data: Data, label: String = "Mach-O") throws -> [MachOSlice] {
        let bytes = Bytes(data: data, little: false, label: label)
        let magic: UInt32 = try bytes.read(0)
        if thinOrder(magic) != nil { return [try thin(bytes, at: 0, size: data.count, expected: nil).slice] }
        let fatOrders: [UInt32: (is64: Bool, little: Bool)] = [0xCAFE_BABE: (false, false), 0xBEBA_FECA: (false, true), 0xCAFE_BABF: (true, false), 0xBFBA_FECA: (true, true)]
        guard let (is64, little) = fatOrders[magic] else { throw bytes.fail("not a Mach-O file") }
        let fat = Bytes(data: data, little: little, label: label)
        let count = Int(try fat.read(4) as UInt32)
        guard (1...256).contains(count) else { throw fat.fail("invalid universal entry count") }
        let entrySize = is64 ? 32 : 20, tableEnd = 8 + count * entrySize
        guard tableEnd <= data.count else { throw fat.fail("universal table exceeds file range") }
        var slices: [MachOSlice] = []
        for index in 0..<count {
            let e = 8 + index * entrySize
            let cpu: UInt32 = try fat.read(e), sub: UInt32 = try fat.read(e + 4)
            let offset = is64 ? try fat.read(e + 8) as UInt64 : UInt64(try fat.read(e + 8) as UInt32)
            let size = is64 ? try fat.read(e + 16) as UInt64 : UInt64(try fat.read(e + 12) as UInt32)
            let align: UInt32 = try fat.read(e + (is64 ? 24 : 16))
            guard align <= 31, offset % (UInt64(1) << align) == 0 else { throw fat.fail("entry \(index) is misaligned") }
            guard offset >= UInt64(tableEnd), size > 0, offset <= UInt64(data.count), size <= UInt64(data.count) - offset else {
                throw fat.fail("entry \(index) is outside the file range")
            }
            slices.append(try thin(bytes, at: Int(offset), size: Int(size), expected: (cpu, sub)).slice)
        }
        let sorted = slices.sorted { $0.range.lowerBound < $1.range.lowerBound }
        guard zip(sorted, sorted.dropFirst()).allSatisfy({ $0.range.upperBound <= $1.range.lowerBound }) else {
            throw fat.fail("universal slices overlap")
        }
        return slices
    }

    public static func extractSlice(_ architecture: String, from data: Data, label: String = "Mach-O") throws -> (data: Data, slice: MachOSlice) {
        guard isValidArchitectureName(architecture) else { throw KDKExtractorError.invalidArchitecture(architecture) }
        let matches = try inspect(data, label: label).filter { $0.architecture == architecture }
        guard let slice = matches.first else { throw KDKExtractorError.architectureUnavailable(architecture, label) }
        guard matches.count == 1 else { throw KDKExtractorError.architectureAmbiguous(architecture, label, matches.count) }
        let start = data.startIndex
        return (Data(data[(start + slice.range.lowerBound)..<(start + slice.range.upperBound)]), slice)
    }

    /// A deterministic `value kind name` map of the symbols left in a thin Mach-O.
    public static func symbolTable(of thinData: Data) throws -> String {
        let info = try thin(Bytes(data: thinData, little: false, label: "Mach-O"), at: 0, size: thinData.count, expected: nil)
        guard let symtab = info.symtab else { return "" }
        let b = info.bytes, entrySize = info.is64 ? 16 : 12
        let (symoff, nsyms, stroff, strsize) = (Int(symtab.0), Int(symtab.1), Int(symtab.2), Int(symtab.3))
        guard symoff <= thinData.count, nsyms <= (thinData.count - symoff) / entrySize,
              stroff <= thinData.count, strsize <= thinData.count - stroff else { throw b.fail("symbol table is outside the image") }
        let strings = thinData.withUnsafeBytes { Array($0[stroff..<(stroff + strsize)]) }
        var symbols: [(value: UInt64, kind: String, name: String)] = []
        symbols.reserveCapacity(nsyms)
        for index in 0..<nsyms {
            if index & 0xFFF == 0, Task.isCancelled { throw CancellationError() }
            let e = symoff + index * entrySize
            let strx = Int(try b.read(e) as UInt32), type: UInt8 = try b.read(e + 4)
            let value = info.is64 ? try b.read(e + 8) as UInt64 : UInt64(try b.read(e + 8) as UInt32)
            guard type & 0xE0 == 0, strx > 0, strx < strsize else { continue }
            let end = strings[strx...].firstIndex(of: 0) ?? strsize
            guard end > strx else { continue }
            let kind = type & 0x0E == 0 ? "U" : (type & 0x01 != 0 ? "T" : "t")
            symbols.append((value, kind, String(decoding: strings[strx..<end], as: UTF8.self)))
        }
        symbols.sort { $0.value != $1.value ? $0.value < $1.value : $0.name < $1.name }
        return symbols.map { symbol in
            let hex = String(symbol.value, radix: 16)
            return String(repeating: "0", count: 16 - hex.count) + hex + " \(symbol.kind) \(symbol.name)\n"
        }.joined()
    }

    private struct ThinInfo { let slice: MachOSlice; let bytes: Bytes; let is64: Bool; let symtab: (UInt32, UInt32, UInt32, UInt32)? }

    private static func thinOrder(_ magic: UInt32) -> (is64: Bool, little: Bool)? {
        [0xFEED_FACE: (false, false), 0xCEFA_EDFE: (false, true), 0xFEED_FACF: (true, false), 0xCFFA_EDFE: (true, true)][magic]
    }

    private static func thin(_ outer: Bytes, at base: Int, size: Int, expected: (UInt32, UInt32)?) throws -> ThinInfo {
        guard let order = thinOrder(try outer.read(base)) else { throw outer.fail("no thin Mach-O header at \(base)") }
        let is64 = order.is64, b = Bytes(data: outer.data, little: order.little, label: outer.label), headerSize = is64 ? 32 : 28
        guard size >= headerSize else { throw b.fail("truncated thin Mach-O header") }
        let cpu: UInt32 = try b.read(base + 4), sub: UInt32 = try b.read(base + 8)
        let ncmds = Int(try b.read(base + 16) as UInt32), sizeofcmds = Int(try b.read(base + 20) as UInt32)
        if let expected, expected != (cpu, sub) { throw b.fail("universal entry CPU type disagrees with its inner header") }
        guard sizeofcmds <= size - headerSize, ncmds <= sizeofcmds / 8 else { throw b.fail("load-command table exceeds image range") }
        var cursor = base + headerSize, uuid: String?, symtab: (UInt32, UInt32, UInt32, UInt32)?
        let end = cursor + sizeofcmds
        for _ in 0..<ncmds {
            guard end - cursor >= 8 else { throw b.fail("truncated load-command entry") }
            let cmd: UInt32 = try b.read(cursor), cmdsize = Int(try b.read(cursor + 4) as UInt32)
            guard cmdsize >= 8, cmdsize <= end - cursor else { throw b.fail("invalid load-command size") }
            if cmd == 0x1B, cmdsize == 24 {
                let raw = outer.data[(outer.data.startIndex + cursor + 8)..<(outer.data.startIndex + cursor + 24)]
                let hex = raw.map { String(format: "%02X", $0) }.joined()
                uuid = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
                    String(hex.dropFirst(range.lowerBound).prefix(range.count))
                }.joined(separator: "-")
            } else if cmd == 0x02, cmdsize >= 24 {
                symtab = (try b.read(cursor + 8), try b.read(cursor + 12), try b.read(cursor + 16), try b.read(cursor + 20))
            }
            cursor += cmdsize
        }
        guard cursor == end else { throw b.fail("load-command table size is inconsistent") }
        let slice = MachOSlice(architecture: architectureName(cpu, sub), rawCPUType: cpu, rawCPUSubtype: sub, uuid: uuid, range: base..<(base + size))
        return ThinInfo(slice: slice, bytes: Bytes(data: outer.data, little: order.little, label: outer.label, base: base), is64: is64, symtab: symtab)
    }

    private static func architectureName(_ cpu: UInt32, _ subtype: UInt32) -> String {
        switch (cpu, subtype & 0x00FF_FFFF) {
        case (7, _): "i386"
        case (0x0100_0007, 3): "x86_64"
        case (0x0100_0007, 8): "x86_64h"
        case (0x0100_000C, 0), (0x0100_000C, 1): "arm64"
        case (0x0100_000C, 2): "arm64e"
        case (12, _): "arm"
        case (18, _): "ppc"
        case (0x0100_0012, _): "ppc64"
        case (_, let base): String(format: "cpu_0x%08X_subtype_0x%06X", cpu, base)
        }
    }

    private struct Bytes {
        let data: Data
        let little: Bool
        let label: String
        var base = 0

        func read<T: FixedWidthInteger>(_ relative: Int) throws -> T {
            let size = MemoryLayout<T>.size, offset = base + relative
            guard relative >= 0, offset >= 0, offset <= data.count - size else { throw fail("unexpected end of data") }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
            return little ? T(littleEndian: value) : T(bigEndian: value)
        }

        func fail(_ reason: String) -> KDKExtractorError { .malformedMachO(path: label, reason: reason) }
    }
}
