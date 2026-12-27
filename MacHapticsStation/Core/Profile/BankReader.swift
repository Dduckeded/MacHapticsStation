import Foundation

struct BankSoundName: Hashable {
    let name: String
    let sourceURL: URL
}

/// A bounded cursor over a mapped bank. Sub-cursors never read beyond a chunk.
struct BankReader {
    let bytes: UnsafeRawBufferPointer
    private(set) var offset: Int
    let end: Int

    init(_ bytes: UnsafeRawBufferPointer, range: Range<Int>? = nil) {
        self.bytes = bytes
        offset = range?.lowerBound ?? 0
        end = range?.upperBound ?? bytes.count
    }

    var remaining: Int { end - offset }

    mutating func take(_ length: Int) -> Range<Int>? {
        guard length >= 0, length <= remaining else { return nil }
        let start = offset
        offset += length
        return start..<offset
    }

    mutating func uint8() -> Int? {
        take(1).map { Int(bytes[$0.lowerBound]) }
    }

    mutating func uint16() -> Int? {
        take(2).map { Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0.lowerBound, as: UInt16.self))) }
    }

    mutating func uint32() -> Int? {
        take(4).map { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0.lowerBound, as: UInt32.self))) }
    }

    mutating func chunk() -> (id: String, payload: Range<Int>)? {
        guard let id = take(4), bytes[id].allSatisfy({ (0x20...0x7E).contains($0) }),
              let size = uint32(), let payload = take(size) else { return nil }
        return (String(decoding: bytes[id], as: UTF8.self), payload)
    }

    mutating func cString(limit: Int) -> Range<Int>? {
        let start = offset
        let maximum = min(end, start + limit + 1)
        while offset < maximum {
            if bytes[offset] == 0 {
                let result = start..<offset
                offset += 1
                return result
            }
            offset += 1
        }
        return nil
    }
}
