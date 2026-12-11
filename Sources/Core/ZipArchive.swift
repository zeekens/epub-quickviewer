import Foundation
import Compression
import Darwin
import CPreviewSupport

/// Read access to an EPUB's files, whether zipped or exploded on disk.
protocol EPUBContainer {
    func read(_ name: String, limit: Int) -> Data?
    func contains(_ name: String) -> Bool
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

    func read(_ name: String, limit: Int) -> Data? {
        let limit = min(limit, ZipArchive.maxEntrySize)
        guard limit >= 0, let fd = openFile(name) else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 0, info.st_size <= limit else { return nil }
        let size = Int(info.st_size)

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

    private let data: Data
    private var centralDirectoryOffset = 0
    private(set) var entries: [String: Entry] = [:]

    init?(url: URL) {
        guard let snapshot = Self.readArchive(url) else { return nil }
        data = snapshot
        guard parseCentralDirectory() else { return nil }
    }

    /// Validate and copy the same open file. Keeping owned bytes avoids faults
    /// if the original file is truncated after the preview starts.
    private static func readArchive(_ url: URL) -> Data? {
        guard url.isFileURL else { return nil }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size >= 22, info.st_size <= maxArchiveSize else { return nil }
        let size = Int(info.st_size)
        var snapshot = Data(count: size)

        let complete = snapshot.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            guard let start = bytes.baseAddress else { return false }
            var offset = 0
            while offset < size {
                let count = Darwin.read(fd, start.advanced(by: offset), min(size - offset, 1 << 20))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard complete else { return nil }

        // A short read, an extra byte, or a changed size invalidates the snapshot.
        var extra: UInt8 = 0
        var trailing: Int
        repeat { trailing = Darwin.read(fd, &extra, 1) } while trailing < 0 && errno == EINTR
        guard trailing == 0, fstat(fd, &info) == 0, info.st_size == size else { return nil }
        return snapshot
    }

    var entryNames: [String] { Array(entries.keys) }

    func contains(_ name: String) -> Bool { entries[name] != nil }

    /// Ceiling on a single entry's decompressed size — stops zip bombs from
    /// exhausting memory (no legitimate EPUB resource approaches this).
    static let maxEntrySize = 128 << 20  // 128 MiB
    private static let maxArchiveSize = 512 << 20

    /// Extract an entry's decompressed contents.
    func read(_ name: String, limit: Int) -> Data? {
        guard let entry = entries[name], entry.compressedSize <= Self.maxEntrySize,
              entry.uncompressedSize <= min(limit, Self.maxEntrySize) else { return nil }

        let lho = entry.localHeaderOffset
        guard lho + 30 <= centralDirectoryOffset, le32(at: lho) == 0x04034b50,
              le16(at: lho + 8) == entry.method, le16(at: lho + 6) & 1 == 0 else {
            return nil
        }
        let nameLen = Int(le16(at: lho + 26))
        let extraLen = Int(le16(at: lho + 28))
        let payloadStart = lho + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadEnd <= centralDirectoryOffset else { return nil }

        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.uncompressedSize else { return nil }
            return data.subdata(in: payloadStart..<payloadEnd)
        case 8:
            return inflate(payload: payloadStart..<payloadEnd, expectedSize: entry.uncompressedSize)
        default:
            return nil
        }
    }

    // MARK: - Central directory

    private func parseCentralDirectory() -> Bool {
        // Locate End Of Central Directory record: scan backwards over the
        // maximum comment length (64 KiB) for the PK\x05\x06 signature.
        let minEOCD = 22
        guard data.count >= minEOCD else { return false }
        let scanStart = max(0, data.count - minEOCD - 0xFFFF)
        var eocd = -1
        var pos = data.count - minEOCD
        while pos >= scanStart {
            if le32(at: pos) == 0x06054b50,
               pos + minEOCD + Int(le16(at: pos + 20)) == data.count {
                eocd = pos
                break
            }
            pos -= 1
        }
        guard eocd >= 0 else { return false }

        let entryCount = Int(le16(at: eocd + 10))
        let cdOffset = Int(le32(at: eocd + 16))
        let cdSize = Int(le32(at: eocd + 12))
        let cdEnd = cdOffset + cdSize
        guard cdEnd <= eocd, le16(at: eocd + 4) == 0, le16(at: eocd + 6) == 0,
              Int(le16(at: eocd + 8)) == entryCount else { return false }
        centralDirectoryOffset = cdOffset

        var cursor = cdOffset
        for _ in 0 ..< entryCount {
            guard cursor + 46 <= cdEnd, le32(at: cursor) == 0x02014b50 else { return false }
            let method = le16(at: cursor + 10)
            let compressed = Int(le32(at: cursor + 20))
            let uncompressed = Int(le32(at: cursor + 24))
            let nameLen = Int(le16(at: cursor + 28))
            let extraLen = Int(le16(at: cursor + 30))
            let commentLen = Int(le16(at: cursor + 32))
            let lho = Int(le32(at: cursor + 42))
            let next = cursor + 46 + nameLen + extraLen + commentLen
            guard next <= cdEnd else { return false }
            let nameData = data.subdata(in: cursor + 46 ..< cursor + 46 + nameLen)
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

    private func le16(at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return UInt16(data[data.startIndex + offset])
            | UInt16(data[data.startIndex + offset + 1]) << 8
    }

    private func le32(at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            value |= UInt32(data[data.startIndex + offset + i]) << (8 * i)
        }
        return value
    }

    private func inflate(payload: Range<Int>, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }
        // Extra capacity distinguishes exact output from a truncated decode.
        let capacity = expectedSize + 1
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { outPtr -> Int in
            data.withUnsafeBytes { inPtr -> Int in
                guard let outBase = outPtr.bindMemory(to: UInt8.self).baseAddress,
                      let inBase = inPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(outBase, capacity,
                                                 inBase.advanced(by: payload.lowerBound), payload.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { return nil }
        output.removeLast()
        return output
    }
}
