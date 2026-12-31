import Foundation

enum WwiseBankParser {
    private static let nameLimit = 2_000
    private static let fallbackNameLength = 128
    /// Upper bound on embedded media files extracted from one bank.
    private static let mediaLimit = 10_000

    static func parse(_ url: URL) throws -> [BankSoundName] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let names = data.withUnsafeBytes { bytes in
            var names: [String] = []
            var seen: Set<String> = []
            func add(_ name: String) {
                if names.count < nameLimit, seen.insert(name.lowercased()).inserted {
                    names.append(name)
                }
            }

            var reader = BankReader(bytes)
            var version: Int?
            var stringTables: [Range<Int>] = []
            var hierarchies: [Range<Int>] = []
            var fallbackRanges: [Range<Int>] = []
            var endOfChunks = 0
            // Wwise uses FourCC + little-endian size like RIFF, but does not pad odd chunks.
            while let chunk = reader.chunk() {
                endOfChunks = reader.offset
                switch chunk.id {
                case "BKHD":
                    var header = BankReader(bytes, range: chunk.payload)
                    version = header.uint32()
                case "STID": stringTables.append(chunk.payload)
                case "HIRC":
                    hierarchies.append(chunk.payload)
                    fallbackRanges.append(chunk.payload)
                default: fallbackRanges.append(chunk.payload)
                }
            }
            fallbackRanges.append(endOfChunks..<bytes.count)

            var stringsByID: [Int: String] = [:]
            for range in stringTables {
                var table = BankReader(bytes, range: range)
                guard table.uint32() != nil, let count = table.uint32() else {
                    fallbackRanges.append(range)
                    continue
                }
                for _ in 0..<count {
                    guard names.count < nameLimit else { break }
                    guard let id = table.uint32(), let length = table.uint8(), let field = table.take(length) else {
                        fallbackRanges.append(range)
                        break
                    }
                    guard let name = text(bytes, in: field) else { continue }
                    stringsByID[id] = name
                    add(name)
                }
            }
            for range in hierarchies {
                var hierarchy = BankReader(bytes, range: range)
                guard let count = hierarchy.uint32() else { continue }
                let oldObjectType = version.map { $0 <= 48 } ?? false
                for _ in 0..<count {
                    guard names.count < nameLimit,
                          let type = oldObjectType ? hierarchy.uint32() : hierarchy.uint8(),
                          let size = hierarchy.uint32(), size >= 4,
                          let body = hierarchy.take(size) else { break }
                    guard type == 4 else { continue }
                    var event = BankReader(bytes, range: body)
                    guard let id = event.uint32() else { continue }
                    // Standard HIRC events contain only numeric IDs and action links.
                    // Use a name if provided in STID or explicitly appended after the actions.
                    if let name = stringsByID[id] ?? appendedEventName(event, version: version) {
                        add(name)
                    }
                }
            }

            // Supplement structured metadata (which often only names other banks)
            // with whole printable runs from banks that embed identifiers elsewhere.
            // Scan each payload independently so a name cannot absorb the next FourCC.
            for range in fallbackRanges where names.count < nameLimit {
                var start = range.lowerBound
                for index in range.lowerBound...range.upperBound {
                    if index == range.upperBound || !(0x20...0x7E).contains(bytes[index]) {
                        if (4...fallbackNameLength).contains(index - start),
                           isIdentifier(bytes, range: start..<index) {
                            add(String(decoding: bytes[start..<index], as: UTF8.self))
                            if names.count == nameLimit { break }
                        }
                        start = index + 1
                    }
                }
            }
            return names
        }
        return names.map { BankSoundName(name: $0, sourceURL: url) }
    }

    private static func appendedEventName(_ input: BankReader, version: Int?) -> String? {
        var event = input
        let actionCount: Int?
        if (version ?? 120) <= 122 {
            actionCount = event.uint32()
        } else {
            // Action counts are stored as 7-bit groups, high group first.
            var count = 0
            var complete = false
            for _ in 0..<5 {
                guard let byte = event.uint8() else { break }
                count = (count << 7) | (byte & 0x7F)
                if byte < 0x80 {
                    complete = true
                    break
                }
            }
            actionCount = complete ? count : nil
        }
        guard let actionCount, actionCount <= event.remaining / 4,
              event.take(actionCount * 4) != nil, event.remaining > 0 else { return nil }
        var prefixed = event
        if let length = prefixed.uint8(), length == prefixed.remaining,
           let field = prefixed.take(length) {
            return text(event.bytes, in: field)
        }
        if let field = event.cString(limit: 255), event.remaining == 0 {
            return text(event.bytes, in: field)
        }
        return nil
    }

    private static func text(_ bytes: UnsafeRawBufferPointer, in range: Range<Int>) -> String? {
        let trimmed = range.last.map { bytes[$0] == 0 } == true ? range.dropLast() : range
        guard !trimmed.isEmpty, let name = String(bytes: bytes[trimmed], encoding: .utf8),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return name
    }

    private static func isIdentifier(_ bytes: UnsafeRawBufferPointer, range: Range<Int>) -> Bool {
        var hasLetter = false
        var hasSeparator = false
        var hasCamelCase = false
        var previousLowercase = false
        for byte in bytes[range] {
            let lowercase = (0x61...0x7A).contains(byte)
            let uppercase = (0x41...0x5A).contains(byte)
            hasLetter = hasLetter || lowercase || uppercase
            hasSeparator = hasSeparator || byte == 0x5F
            hasCamelCase = hasCamelCase || (previousLowercase && uppercase)
            guard lowercase || uppercase || (0x30...0x39).contains(byte)
                || byte == 0x5F || byte == 0x2D || byte == 0x2E else { return false }
            previousLowercase = lowercase
        }
        return hasLetter && (hasSeparator || hasCamelCase)
    }

    // MARK: - Embedded media extraction (DIDX/DATA)

    /// One WEM file embedded in a bank's DATA chunk.
    struct EmbeddedMedia: Equatable {
        /// Wwise object/media ID (banks reference it by this number).
        let id: UInt32
        /// File name (`<bank stem>-<id>.wem`) inside the extraction directory.
        let fileName: String
        let url: URL
    }

    /// Extracts the WEM files embedded in a bank's DIDX/DATA chunks into
    /// `directory` and returns them. Bank versions newer than 26 store the
    /// DIDX index as 12-byte records — media ID, offset relative to the DATA
    /// chunk payload, size; older banks and banks without media yield an
    /// empty list. Parse problems are treated as "no media" (the name
    /// parser reports bank-level failures separately).
    static func extractEmbeddedMedia(from bankURL: URL, to directory: URL) -> [EmbeddedMedia] {
        guard let data = try? Data(contentsOf: bankURL, options: .mappedIfSafe) else { return [] }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [EmbeddedMedia] in
            var version: Int?
            var didxRanges: [Range<Int>] = []
            var dataRanges: [Range<Int>] = []
            var reader = BankReader(bytes)
            while let chunk = reader.chunk() {
                switch chunk.id {
                case "BKHD":
                    var header = BankReader(bytes, range: chunk.payload)
                    version = header.uint32()
                case "DIDX":
                    didxRanges.append(chunk.payload)
                case "DATA":
                    dataRanges.append(chunk.payload)
                default: break
                }
            }
            // Only banks that carry a DIDX+DATA pair have embedded media,
            // and only versions newer than 26 use the 12-byte DIDX records.
            guard !didxRanges.isEmpty, didxRanges.count <= dataRanges.count,
                  let version, version > 26 else { return [] }

            let stem = bankURL.deletingPathExtension().lastPathComponent
            var media: [EmbeddedMedia] = []
            for (index, didx) in didxRanges.enumerated() {
                let dataPayload = dataRanges[index]
                var indexReader = BankReader(bytes, range: didx)
                while indexReader.remaining >= 12, media.count < mediaLimit {
                    guard let id = indexReader.uint32(), let offset = indexReader.uint32(),
                          let size = indexReader.uint32() else { break }
                    guard size > 0, offset < dataPayload.count,
                          offset + size <= dataPayload.count else { continue }
                    let range = dataPayload.lowerBound + offset..<dataPayload.lowerBound + offset + size
                    let fileName = "\(stem)-\(id).wem"
                    let url = directory.appending(path: fileName)
                    guard (try? Data(bytes[range]).write(to: url, options: .atomic)) != nil else { continue }
                    media.append(EmbeddedMedia(id: UInt32(id), fileName: fileName, url: url))
                }
            }
            return media
        }
    }
}
