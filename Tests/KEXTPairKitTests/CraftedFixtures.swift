import Foundation

/// Builds UDIF disk images whose block map says whatever a test needs.
enum CraftedUDIF {
    typealias Chunk = (type: UInt32, sector: UInt64, sectors: UInt64, offset: UInt64, length: UInt64)

    static func image(_ chunks: [Chunk], data: Data = Data(count: 1024)) throws -> Data {
        // The block map's data starts 512 bytes into the image, so every chunk offset is added to 512.
        var mish = Data("mish".utf8) + Data(count: 196)
        mish.replaceSubrange(24..<32, with: be(UInt64(512)))
        mish += be(UInt32(chunks.count + 1))
        for chunk in chunks + [(0xFFFF_FFFF, 0, 0, 0, 0)] {
            mish += be(chunk.type) + be(UInt32(0)) + be(chunk.sector) + be(chunk.sectors) + be(chunk.offset) + be(chunk.length)
        }
        let plist: [String: Any] = ["resource-fork": ["blkx": [["Name": "Apple_HFS", "Data": mish]]]]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        var trailer = Data("koly".utf8) + Data(count: 508)
        trailer.replaceSubrange(216..<224, with: be(UInt64(data.count)))
        trailer.replaceSubrange(224..<232, with: be(UInt64(xml.count)))
        return data + xml + trailer
    }

    static func be<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
}

/// `lsbom`-style rows whose sizes add up past Int64.max.
let hugeListing = """
./System/Library/Extensions/A.kext/A\t100755\t0/0\t9223372036854775000\t1
./System/Library/Extensions/B.kext/B\t100755\t0/0\t9223372036854775000\t2
"""
