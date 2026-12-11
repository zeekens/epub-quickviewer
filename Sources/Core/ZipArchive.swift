import Foundation
import Compression
import Darwin
import CPreviewSupport

/// Read access to an EPUB's files, whether zipped or exploded on disk.
protocol EPUBContainer {
    func read(_ name: String, limit: Int, budget: inout EPUBReadBudget) -> Data?
    func contains(_ name: String) -> Bool
}

extension EPUBContainer {
    func read(_ name: String, limit: Int) -> Data? {
        var budget = EPUBReadBudget()
        return read(name, limit: limit, budget: &budget)
    }
}

/// Per-preview I/O limits, including unsuccessful lookups. ZIPs charge the
/// compressed input and inflation work before allocating, and directories
/// charge file bytes.
struct EPUBReadBudget {
    private var readsRemaining: Int
    private var bytesRemaining: Int
    private(set) var exhausted = false

    init(reads: Int = 4_096, bytes: Int = 128 << 20) {
        readsRemaining = reads
        bytesRemaining = bytes
    }

    mutating func beginRead() -> Bool {
        guard !exhausted, readsRemaining > 0 else {
            exhausted = true
            return false
        }
        readsRemaining -= 1
        return true
    }

    mutating func reserveBytes(_ count: Int) -> Bool {
        guard !exhausted, count <= bytesRemaining else {
            exhausted = true
            return false
        }
        bytesRemaining -= count
        return true
    }
}

/// Directory-format EPUB (e.g. Apple Books stores them unzipped).
final class DirectoryContainer: EPUBContainer {
    private let rootFD: Int32

    init?(root: URL) {
        let fd = root.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        rootFD = fd
    }

    deinit { close(rootFD) }

    func read(_ name: String, limit: Int, budget: inout EPUBReadBudget) -> Data? {
        let limit = min(limit, ZipArchive.maxEntrySize)
        guard budget.beginRead(), limit >= 0, let fd = openFile(name) else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 0, info.st_size <= limit else { return nil }
        let size = Int(info.st_size)
        guard budget.reserveBytes(size + 1) else { return nil }

        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        // The extra byte detects growth after fstat while keeping the read bounded.
        do {
            let data = try file.read(upToCount: size + 1) ?? Data()
            return data.count == size ? data : nil
        } catch {
            return nil
        }
    }

    func contains(_ name: String) -> Bool {
        guard let fd = openFile(name) else { return false }
        close(fd)
        return true
    }

    private func openFile(_ name: String) -> Int32? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }),
              !name.contains("\\") else { return nil }

        var directory = rootFD
        defer { if directory != rootFD { close(directory) } }
        for part in parts.dropLast() {
            let next = epub_open_at(directory, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return nil }
            if directory != rootFD { close(directory) }
            directory = next
        }

        // O_NONBLOCK keeps a special file from blocking open before fstat rejects it.
        guard let filename = parts.last else { return nil }
        let fd = epub_open_at(directory, String(filename), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            close(fd)
            return nil
        }
        return fd
    }
}

/// Minimal read-only ZIP archive parser, sufficient for EPUB files.
/// Supports stored (0) and deflate (8) entries; no zip64, no encryption.
final class ZipArchive: EPUBContainer {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let file: ArchiveFile
    private var centralDirectoryOffset = 0
    private(set) var entries: [String: Entry] = [:]

    init?(url: URL) {
        guard let file = ArchiveFile(url: url, maxSize: Self.maxArchiveSize) else { return nil }
        self.file = file
        guard parseCentralDirectory(), file.isUnchanged() else { return nil }
    }

    /// Retain the validated descriptor; each read copies only the requested
    /// range and does not rely on the file's path or on mapped pages.
    private final class ArchiveFile {
        private let fd: Int32
        private let original: stat
        let size: Int

        init?(url: URL, maxSize: Int) {
            guard url.isFileURL else { return nil }
            let fd = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            }
            guard fd >= 0 else { return nil }
            var info = stat()
            guard fstat(fd, &info) == 0,
                  (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                  info.st_size >= 22, info.st_size <= maxSize else {
                close(fd)
                return nil
            }
            self.fd = fd
            original = info
            size = Int(info.st_size)
        }

        deinit { close(fd) }

        func isUnchanged() -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0
                && info.st_size == original.st_size
                && info.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec
                && info.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec
                && info.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec
                && info.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
        }

        func read(at offset: Int, count: Int) -> Data? {
            guard offset >= 0, count >= 0, offset <= size,
                  count <= size - offset else { return nil }
            guard count > 0 else { return Data() }
            var data = Data(count: count)
            let complete = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
                guard let start = bytes.baseAddress else { return false }
                var copied = 0
                while copied < count {
                    let result = Darwin.pread(fd, start.advanced(by: copied),
                                              min(count - copied, 1 << 20), off_t(offset + copied))
                    if result < 0 && errno == EINTR { continue }
                    guard result > 0 else { return false }
                    copied += result
                }
                return true
            }
            return complete ? data : nil
        }
    }

    var entryNames: [String] { Array(entries.keys) }

    func contains(_ name: String) -> Bool { entries[name] != nil }

    /// Ceiling on a single entry's decompressed size — stops zip bombs from
    /// exhausting memory (no legitimate EPUB resource approaches this).
    static let maxEntrySize = 128 << 20  // 128 MiB
    private static let maxArchiveSize = 512 << 20

    // Bound metadata separately from the archive and resource budgets.
    private static let maxCentralDirectorySize = 16 << 20

    /// Extract an entry's decompressed contents.
    func read(_ name: String, limit: Int, budget: inout EPUBReadBudget) -> Data? {
        let limit = min(limit, Self.maxEntrySize)
        // Allow ordinary deflate overhead while keeping input allocations
        // proportionate to the caller's resource limit.
        guard budget.beginRead(), let entry = entries[name],
              entry.uncompressedSize <= limit,
              entry.compressedSize <= min(Self.maxEntrySize, entry.uncompressedSize + (64 << 10)),
              entry.method == 8 || (entry.method == 0 && entry.compressedSize == entry.uncompressedSize),
              file.isUnchanged() else { return nil }

        let lho = entry.localHeaderOffset
        guard lho <= centralDirectoryOffset, centralDirectoryOffset - lho >= 30,
              budget.reserveBytes(30),
              let header = file.read(at: lho, count: 30),
              Self.le32(in: header, at: 0) == 0x04034b50,
              Self.le16(in: header, at: 8) == entry.method,
              Self.le16(in: header, at: 6) & 1 == 0 else { return nil }
        let nameLen = Int(Self.le16(in: header, at: 26))
        let extraLen = Int(Self.le16(in: header, at: 28))
        let payloadStart = lho + 30 + nameLen + extraLen
        guard payloadStart <= centralDirectoryOffset,
              entry.compressedSize <= centralDirectoryOffset - payloadStart,
              budget.reserveBytes(entry.compressedSize + (entry.method == 8 ? entry.uncompressedSize : 0)),
              let payload = file.read(at: payloadStart, count: entry.compressedSize),
              file.isUnchanged() else { return nil }

        return entry.method == 0 ? payload
            : Self.inflate(payload: payload, expectedSize: entry.uncompressedSize)
    }

    // MARK: - Central directory

    private func parseCentralDirectory() -> Bool {
        // Read at most the fixed end record and the maximum ZIP comment.
        let minEOCD = 22
        let tailSize = min(file.size, minEOCD + 0xFFFF)
        let tailOffset = file.size - tailSize
        guard let tail = file.read(at: tailOffset, count: tailSize) else { return false }
        let eocd = stride(from: tailSize - minEOCD, through: 0, by: -1).first { offset in
            Self.le32(in: tail, at: offset) == 0x06054b50
                && offset + minEOCD + Int(Self.le16(in: tail, at: offset + 20)) == tailSize
        }
        guard let eocd else { return false }

        let entryCount = Int(Self.le16(in: tail, at: eocd + 10))
        let cdOffset = Int(Self.le32(in: tail, at: eocd + 16))
        let cdSize = Int(Self.le32(in: tail, at: eocd + 12))
        let eocdOffset = tailOffset + eocd
        guard cdOffset <= eocdOffset, cdSize <= eocdOffset - cdOffset,
              cdSize <= Self.maxCentralDirectorySize, entryCount <= cdSize / 46,
              Self.le16(in: tail, at: eocd + 4) == 0,
              Self.le16(in: tail, at: eocd + 6) == 0,
              Int(Self.le16(in: tail, at: eocd + 8)) == entryCount,
              let directory = file.read(at: cdOffset, count: cdSize) else { return false }
        centralDirectoryOffset = cdOffset

        var cursor = 0
        for _ in 0 ..< entryCount {
            guard cursor + 46 <= cdSize,
                  Self.le32(in: directory, at: cursor) == 0x02014b50 else { return false }
            let method = Self.le16(in: directory, at: cursor + 10)
            let compressed = Int(Self.le32(in: directory, at: cursor + 20))
            let uncompressed = Int(Self.le32(in: directory, at: cursor + 24))
            let nameLen = Int(Self.le16(in: directory, at: cursor + 28))
            let extraLen = Int(Self.le16(in: directory, at: cursor + 30))
            let commentLen = Int(Self.le16(in: directory, at: cursor + 32))
            let lho = Int(Self.le32(in: directory, at: cursor + 42))
            let next = cursor + 46 + nameLen + extraLen + commentLen
            guard next <= cdSize else { return false }
            let nameData = directory.subdata(in: cursor + 46 ..< cursor + 46 + nameLen)
            if compressed != 0xFFFFFFFF, uncompressed != 0xFFFFFFFF, lho != 0xFFFFFFFF,
               let name = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) {
                entries[name] = Entry(name: name, method: method,
                                      compressedSize: compressed,
                                      uncompressedSize: uncompressed,
                                      localHeaderOffset: lho)
            }
            cursor = next
        }
        return !entries.isEmpty
    }

    // MARK: - Byte helpers (bytewise reads: Data may not be aligned)

    private static func le16(in data: Data, at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return UInt16(data[data.startIndex + offset])
            | UInt16(data[data.startIndex + offset + 1]) << 8
    }

    private static func le32(in data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            value |= UInt32(data[data.startIndex + offset + i]) << (8 * i)
        }
        return value
    }

    private static func inflate(payload: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }
        // Extra capacity distinguishes exact output from a truncated decode.
        let capacity = expectedSize + 1
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { outPtr -> Int in
            payload.withUnsafeBytes { inPtr -> Int in
                guard let outBase = outPtr.bindMemory(to: UInt8.self).baseAddress,
                      let inBase = inPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(outBase, capacity,
                                                 inBase, payload.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { return nil }
        output.removeLast()
        return output
    }
}
