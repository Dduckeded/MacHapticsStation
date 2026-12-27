import Foundation

enum FMODBankParser {
    private static let pathLimit = 1024
    private static let eventPrefix: [UInt8] = Array("event:/".utf8)

    static func parse(_ url: URL) throws -> [BankSoundName] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let paths = data.withUnsafeBytes { bytes in
            var result: [String] = []
            var seen: Set<String> = []
            func add(_ path: String) {
                if path.lowercased().hasPrefix("event:/"), path.utf8.count > eventPrefix.count,
                   !path.hasSuffix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                   seen.insert(path.lowercased()).inserted {
                    result.append(path)
                }
            }

            var reader = BankReader(bytes)
            if let riff = reader.chunk(), riff.id == "RIFF", riff.payload.count >= 4,
               bytes[riff.payload.prefix(4)].elementsEqual("FEV ".utf8) {
                let contents = (riff.payload.lowerBound + 4)..<riff.payload.upperBound
                readChunks(BankReader(bytes, range: contents), depth: 0, add: add)
            }
            // Some banks contain literal paths outside a recognized chunk or lack a RIFF wrapper.
            if result.isEmpty || !url.lastPathComponent.lowercased().hasSuffix(".strings.bank") {
                scanPaths(bytes, add: add)
            }
            return result
        }
        return paths.map { BankSoundName(name: $0, sourceURL: url) }
    }

    private static func readChunks(_ contents: BankReader, depth: Int, add: (String) -> Void) {
        guard depth < 8 else { return }
        var reader = contents
        while let chunk = reader.chunk() {
            switch chunk.id {
            case "LIST" where chunk.payload.count >= 4:
                let children = (chunk.payload.lowerBound + 4)..<chunk.payload.upperBound
                readChunks(BankReader(reader.bytes, range: children), depth: depth + 1, add: add)
            case "STBL":
                var table = BankReader(reader.bytes, range: chunk.payload)
                if let count = table.uint32() {
                    for _ in 0..<count {
                        guard let field = table.cString(limit: pathLimit) else { break }
                        if let path = String(bytes: reader.bytes[field], encoding: .utf8) { add(path) }
                    }
                }
            case "STDT":
                readTrie(BankReader(reader.bytes, range: chunk.payload), add: add)
            default: break
            }
            if !chunk.payload.count.isMultiple(of: 2) { _ = reader.take(1) }
        }
    }

    /// FMOD Studio banks may split paths across a radix trie (STDT v1).
    /// The 8-byte nodes reference UTF-8 fragments and a separate parent table.
    private static func readTrie(_ payload: BankReader, add: (String) -> Void) {
        var table = payload
        guard table.uint32() == 1,
              let packedNodes = readPacked(&table), table.uint16() == 8,
              let nodes = table.take((packedNodes >> 1) * 8),
              let packedGUIDs = readPacked(&table), table.uint16() == 16,
              table.take((packedGUIDs >> 1) * 16) != nil,
              let poolSize = readPacked(&table), let pool = table.take(poolSize),
              let leafCount = readPacked(&table), table.take(leafCount * 3) != nil,
              let nodeCount = readPacked(&table), nodeCount == packedNodes >> 1,
              let parents = table.take(nodeCount * 3) else { return }

        func uint24(at index: Int) -> Int {
            Int(table.bytes[index]) | (Int(table.bytes[index + 1]) << 8) | (Int(table.bytes[index + 2]) << 16)
        }

        for node in 1..<max(1, nodeCount) {
            let offset = nodes.lowerBound + node * 8
            guard table.bytes[offset + 7] == 0, uint24(at: offset + 4) < packedGUIDs >> 1 else { continue }
            var fragments: [Range<Int>] = []
            var length = 0
            var current = node
            // Bound traversal even if the table has parent cycles.
            for _ in 0..<128 {
                if current == 0 {
                    let path = fragments.reversed().flatMap { table.bytes[$0] }
                    if let decoded = String(bytes: path, encoding: .utf8) { add(decoded) }
                    break
                }
                guard current < nodeCount else { break }
                let stringOffset = uint24(at: nodes.lowerBound + current * 8)
                guard stringOffset < pool.count else { break }
                var fragment = BankReader(table.bytes, range: (pool.lowerBound + stringOffset)..<pool.upperBound)
                guard let field = fragment.cString(limit: pathLimit - length) else { break }
                fragments.append(field)
                length += field.count
                current = uint24(at: parents.lowerBound + current * 3)
            }
        }
    }

    private static func readPacked(_ reader: inout BankReader) -> Int? {
        guard let low = reader.uint16() else { return nil }
        if low < 0x8000 { return low }
        return reader.uint16().map { ($0 << 15) | (low & 0x7FFF) }
    }

    private static func scanPaths(_ bytes: UnsafeRawBufferPointer, add: (String) -> Void) {
        guard bytes.count > eventPrefix.count else { return }
        var index = 0
        while index < bytes.count - eventPrefix.count {
            if bytes[index] == eventPrefix[0],
               bytes[index..<(index + eventPrefix.count)].elementsEqual(eventPrefix) {
                var end = index + eventPrefix.count
                while end < bytes.count, end - index <= pathLimit,
                      bytes[end] >= 0x20, bytes[end] != 0x7F {
                    end += 1
                }
                if end - index <= pathLimit, let path = String(bytes: bytes[index..<end], encoding: .utf8) {
                    add(path.trimmingCharacters(in: .whitespaces))
                }
            }
            index += 1
        }
    }
}
