import Foundation

// MARK: - Northlight RMDP pack reader (Control, index version 9)
//
// Control Ultimate Edition keeps its Wwise soundbanks and dialogue media
// inside Remedy `.rmdp` packs (`Contents/Resources/data_packfiles/*.rmdp`),
// each paired with a `.bin` directory index. The `.rmdp` holds file bytes
// uncompressed at 32-byte-aligned offsets, so extraction is plain slicing.
//
// `.bin` layout (little-endian, verified against this machine's 23 packs
// with stored CRC-32 checks):
//
//   header — 153 bytes
//     0x00  u8   byte-order flag (0 = little-endian)
//     0x01  u32  version (9)
//     0x05  u32  folder count (root included, closing entry not)
//     0x09  u32  file count
//     0x0D  u64  unknown (1 in every known package)
//     0x15  u32  names size (bytes, NUL terminators included)
//     0x19  char[128] base path (NUL-terminated UTF-8)
//   folder records — 48 bytes each
//     u32 name checksum, u64 next sibling, u64 parent, u32 unknown,
//     u64 name offset, u64 first child, u64 first file
//   file records — 60 bytes each
//     u32 name checksum, u64 next sibling, u64 parent, u32 flags,
//     u64 name offset, u64 data offset, u64 data size, u32 data CRC-32,
//     u64 timestamp (Windows FILETIME)
//   closing entry — one more 48-byte folder record, all links null
//   names block — `names size` bytes of NUL-terminated UTF-8 names
//
// Null links are 0xFFFF_FFFF_FFFF_FFFF; name offsets are relative to the
// names block. Package paths use Windows separators; this reader normalizes
// them to "/". Some packs on this machine (metadata-only variants) do not
// follow this layout — `entries(binURL:)` rejects them and callers count
// the failure as a warning instead of aborting.

/// One file listed by a Northlight `.bin` index.
struct RMDPPackEntry {
    /// Full path inside the pack, "/"-separated (e.g. `data/soundbanks/foo.bnk`).
    let path: String
    /// Byte offset of the file's data in the `.rmdp`.
    let offset: UInt64
    /// File size in bytes.
    let size: UInt64
}

enum RMDPReaderError: LocalizedError, Equatable {
    /// The `.bin` is not a supported version-9 index (wrong flag/version/
    /// header values, or the tables do not fit in the file).
    case unsupportedIndex(URL, detail: String)
    /// The index references a folder or name outside its tables.
    case corruptIndex(URL, detail: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedIndex(let url, let detail):
            return "无法解析 Northlight 索引“\(url.lastPathComponent)”（\(detail)）"
        case .corruptIndex(let url, let detail):
            return "Northlight 索引“\(url.lastPathComponent)”已损坏（\(detail)）"
        }
    }
}

enum RMDPReader {
    static let headerSize = 153
    static let folderRecordSize = 48
    static let fileRecordSize = 60
    private static let supportedVersion: UInt32 = 9
    private static let nullLink: UInt64 = 0xFFFF_FFFF_FFFF_FFFF

    /// Parses the `.bin` index and returns every file entry with its full
    /// package path. Throws `unsupportedIndex` for non-v9 packs (counted
    /// warnings upstream) and `corruptIndex` for structurally broken tables.
    static func entries(binURL: URL) throws -> [RMDPPackEntry] {
        let data = try Data(contentsOf: binURL, options: [.mappedIfSafe])
        return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [RMDPPackEntry] in
            guard bytes.count >= headerSize else {
                throw RMDPReaderError.unsupportedIndex(binURL, detail: "index smaller than the v9 header")
            }
            guard bytes[0] == 0 else {
                throw RMDPReaderError.unsupportedIndex(binURL, detail: "byte-order flag \(bytes[0])")
            }
            let reader = ByteReader(bytes)
            let version = reader.uint32(at: 1)
            guard version == supportedVersion else {
                throw RMDPReaderError.unsupportedIndex(binURL, detail: "version \(version)")
            }
            let folderCount = Int(reader.uint32(at: 5))
            let fileCount = Int(reader.uint32(at: 9))
            let unknown = reader.uint64(at: 13)
            guard unknown == 1 else {
                // The metadata-only pack variants on this machine fail here.
                throw RMDPReaderError.unsupportedIndex(binURL, detail: "header marker \(unknown)")
            }
            let namesSize = Int(reader.uint32(at: 21))
            let foldersStart = headerSize
            let filesStart = foldersStart + folderCount * folderRecordSize
            let namesStart = filesStart + fileCount * fileRecordSize + folderRecordSize
            let namesEnd = namesStart + namesSize
            guard folderCount >= 1, namesEnd <= bytes.count else {
                throw RMDPReaderError.corruptIndex(binURL, detail: "tables exceed the index size")
            }

            func name(at offset: UInt64) throws -> String {
                let start = namesStart + Int(offset)
                guard offset != nullLink, start >= namesStart, start < namesEnd else {
                    throw RMDPReaderError.corruptIndex(binURL, detail: "name offset \(offset) out of range")
                }
                var end = start
                while end < namesEnd, bytes[end] != 0 { end += 1 }
                guard end < namesEnd else {
                    throw RMDPReaderError.corruptIndex(binURL, detail: "unterminated name at \(offset)")
                }
                let raw = bytes[start..<end]
                let text = String(bytes: raw, encoding: .utf8)
                    ?? String(bytes: raw.map { UInt8(max(0x20, $0)) }, encoding: .utf8)
                    ?? ""
                return text.replacingOccurrences(of: "\\", with: "/")
            }

            // Folder paths: parent links form a tree rooted at folder 0.
            var folderPaths = [String?](repeating: nil, count: folderCount)
            var inProgress = Set<Int>()
            func folderPath(_ index: Int) throws -> String {
                if let cached = folderPaths[index] { return cached }
                guard inProgress.insert(index).inserted else {
                    throw RMDPReaderError.corruptIndex(binURL, detail: "folder cycle at \(index)")
                }
                defer { inProgress.remove(index) }
                let record = foldersStart + index * folderRecordSize
                let parent = reader.uint64(at: record + 12)
                let nameOffset = reader.uint64(at: record + 24)
                let path: String
                if parent == nullLink {
                    // The root folder has no name; its children start the path.
                    path = ""
                } else if parent < UInt64(folderCount) {
                    let parentPath = try folderPath(Int(parent))
                    let ownName = try name(at: nameOffset)
                    path = parentPath.isEmpty ? ownName : parentPath + "/" + ownName
                } else {
                    throw RMDPReaderError.corruptIndex(binURL, detail: "folder \(index) parent out of range")
                }
                folderPaths[index] = path
                return path
            }
            _ = try folderPath(0)

            var result: [RMDPPackEntry] = []
            result.reserveCapacity(fileCount)
            for index in 0..<fileCount {
                let record = filesStart + index * fileRecordSize
                let parent = reader.uint64(at: record + 12)
                let nameOffset = reader.uint64(at: record + 24)
                let dataOffset = reader.uint64(at: record + 32)
                let dataSize = reader.uint64(at: record + 40)
                guard parent != nullLink, parent < UInt64(folderCount) else {
                    throw RMDPReaderError.corruptIndex(binURL, detail: "file \(index) parent out of range")
                }
                let folder = try folderPath(Int(parent))
                let fileName = try name(at: nameOffset)
                let path = folder.isEmpty ? fileName : folder + "/" + fileName
                result.append(RMDPPackEntry(path: path, offset: dataOffset, size: dataSize))
            }
            return result
        }
    }

    /// True when the entry is audio the enhanced engine can consume:
    /// Wwise banks under a `soundbanks` folder, or WEM media under `audio`.
    static func isAudioEntry(_ entry: RMDPPackEntry) -> Bool {
        let path = entry.path.lowercased()
        if path.hasSuffix(".bnk"), path.contains("/soundbanks/") || path.hasPrefix("soundbanks/") { return true }
        if path.hasSuffix(".wem"), path.contains("/audio/") || path.hasPrefix("audio/") { return true }
        return false
    }

    /// Copies `entries` (in the given order) from `rmdpURL` into
    /// `directory`, mirroring their package paths. Stops without an error
    /// once `budgetBytes` have been written or the task is cancelled;
    /// entries whose extents fall outside the data file are skipped and
    /// counted. Returns each extracted file next to its entry.
    @discardableResult
    static func extract(
        _ entries: [RMDPPackEntry],
        from rmdpURL: URL,
        to directory: URL,
        budgetBytes: Int64
    ) throws -> (extracted: [(entry: RMDPPackEntry, url: URL)], bytes: Int64, skipped: Int) {
        let manager = FileManager.default
        let handle = try FileHandle(forReadingFrom: rmdpURL)
        defer { try? handle.close() }
        let dataSize = (try? rmdpURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        var extracted: [(entry: RMDPPackEntry, url: URL)] = []
        var written: Int64 = 0
        var skipped = 0
        for entry in entries {
            try Task.checkCancellation()
            let size = Int64(entry.size)
            guard size > 0 else { continue }
            guard Int64(entry.offset) + size <= dataSize else {
                skipped += 1
                continue
            }
            guard written + size <= budgetBytes else { break }
            let destination = destination(for: entry.path, under: directory)
            try manager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try handle.seek(toOffset: entry.offset)
            guard let chunk = try handle.read(upToCount: Int(entry.size)), chunk.count == Int(entry.size) else {
                skipped += 1
                continue
            }
            try chunk.write(to: destination, options: .atomic)
            extracted.append((entry, destination))
            written += size
        }
        return (extracted, written, skipped)
    }

    /// A `.rmdp` data file kept open for repeated single-entry reads (lazy
    /// extraction of training candidates).
    final class PackDataReader {
        private let handle: FileHandle
        private let dataSize: Int64

        init(rmdpURL: URL) throws {
            handle = try FileHandle(forReadingFrom: rmdpURL)
            dataSize = (try? rmdpURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        }

        deinit { try? handle.close() }

        /// The entry's bytes, or nil when its extents fall outside the pack.
        func read(_ entry: RMDPPackEntry) -> Data? {
            let size = Int64(entry.size)
            guard size > 0, Int64(entry.offset) + size <= dataSize else { return nil }
            guard (try? handle.seek(toOffset: entry.offset)) != nil,
                  let chunk = try? handle.read(upToCount: Int(entry.size)),
                  chunk.count == Int(entry.size) else { return nil }
            return chunk
        }
    }

    /// Maps a package path to a file under `directory`, rejecting path
    /// traversal and filesystem-hostile components.
    static func destination(for path: String, under directory: URL) -> URL {
        var safe: [String] = []
        for component in path.split(separator: "/") {
            guard !component.isEmpty, component != ".", component != ".." else { continue }
            safe.append(component.replacingOccurrences(of: ":", with: "_"))
        }
        if safe.isEmpty { safe = ["entry-\(UUID().uuidString)"] }
        return safe.reduce(directory) { $0.appending(path: $1) }
    }
}

/// Bounded little-endian reads over a mapped index.
private struct ByteReader {
    let bytes: UnsafeRawBufferPointer

    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    func uint32(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        // No-op on the little-endian arm64 target; kept for correctness.
        return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    func uint64(at offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= bytes.count else { return 0 }
        return UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }
}
