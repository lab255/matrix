import Foundation
import CryptoKit

public enum ArchiveError: Error, CustomStringConvertible, Equatable {
    case layout(String)
    case tooLarge(UInt64, limit: UInt64)
    case unreadable(String)

    public var description: String {
        switch self {
        case .layout(let why): return "the update archive is not laid out as expected: \(why)"
        case .tooLarge(let n, let limit): return "the update archive expands to \(n) bytes, more than the \(limit) allowed"
        case .unreadable(let why): return "the update archive cannot be read: \(why)"
        }
    }
}

/// The update archive (`ditto -c -k --keepParent Matrix.app`), checked before it is expanded and
/// again after: one top-level entry, a real directory `Matrix.app`, no path that leaves it, no
/// symlink that points out of it or that another entry is written through, and a limit on the
/// expanded size.
public enum UpdateArchive {
    /// The most an archive may expand to: 20 times its size, and at least 200 MB.
    public static func expansionLimit(archiveSize: UInt64) -> UInt64 { max(archiveSize.multipliedReportingOverflow(by: 20).partialValue, 200_000_000) }

    struct Entry { var name: String; var size: UInt64; var mode: UInt32?; var isSymlink: Bool { mode.map { $0 & 0o170000 == 0o120000 } ?? false } }

    /// Read the zip's central directory (no expansion). Zip64 archives are refused: an update is far
    /// smaller than 4 GB.
    static func entries(of data: Data) throws -> [Entry] {
        func u16(_ o: Int) -> UInt32 { UInt32(data[data.startIndex + o]) | UInt32(data[data.startIndex + o + 1]) << 8 }
        func u32(_ o: Int) -> UInt32 { u16(o) | u16(o + 2) << 16 }
        let n = data.count
        guard n >= 22 else { throw ArchiveError.unreadable("too short") }
        var eocd = -1
        var i = n - 22
        while i >= max(0, n - 22 - 65535) {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ArchiveError.unreadable("no end of central directory") }
        let count = Int(u16(eocd + 10)), cdSize = Int(u32(eocd + 12)), cdOffset = Int(u32(eocd + 16))
        guard count != 0xFFFF, cdOffset != 0xFFFF_FFFF, cdOffset + cdSize <= eocd else { throw ArchiveError.unreadable("zip64 or inconsistent directory") }
        var out = [Entry](), p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= eocd, u32(p) == 0x0201_4b50 else { throw ArchiveError.unreadable("bad central directory entry") }
            let madeBy = u16(p + 4) >> 8
            let size = u32(p + 24)
            let nameLen = Int(u16(p + 28)), extraLen = Int(u16(p + 30)), commentLen = Int(u16(p + 32))
            let attrs = u32(p + 38)
            guard size != 0xFFFF_FFFF, p + 46 + nameLen <= eocd else { throw ArchiveError.unreadable("zip64 entry") }
            let nameData = data[(data.startIndex + p + 46)..<(data.startIndex + p + 46 + nameLen)]
            guard let name = String(data: nameData, encoding: .utf8) else { throw ArchiveError.layout("an entry name is not UTF-8") }
            out.append(Entry(name: name, size: UInt64(size), mode: madeBy == 3 ? attrs >> 16 : nil))
            p += 46 + nameLen + extraLen + commentLen
        }
        return out
    }

    /// The checks that can be made on the archive itself, before anything is written.
    public static func checkBeforeExpanding(_ data: Data) throws {
        let all = try entries(of: data)
        guard !all.isEmpty else { throw ArchiveError.layout("it is empty") }
        var total: UInt64 = 0
        var links = [String]()
        var hasRoot = false
        for e in all {
            let name = e.name
            guard !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0") else { throw ArchiveError.layout("entry \(name) has an absolute or odd path") }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.first == "Matrix.app" else { throw ArchiveError.layout("entry \(name) is outside Matrix.app") }
            guard !parts.dropLast().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }), !parts.contains("..") else {
                throw ArchiveError.layout("entry \(name) has an unsafe path")
            }
            if name == "Matrix.app/" || name == "Matrix.app" {
                guard !e.isSymlink, name.hasSuffix("/") else { throw ArchiveError.layout("Matrix.app is not a directory") }
                hasRoot = true
            }
            if e.isSymlink { links.append(name.hasSuffix("/") ? String(name.dropLast()) : name) }
            total += e.size
        }
        guard hasRoot else { throw ArchiveError.layout("there is no Matrix.app directory entry") }
        let limit = expansionLimit(archiveSize: UInt64(data.count))
        guard total <= limit else { throw ArchiveError.tooLarge(total, limit: limit) }
        // Nothing may be written through a link (`Matrix.app/x -> /`, then `Matrix.app/x/file`).
        for l in links where all.contains(where: { $0.name.hasPrefix(l + "/") }) {
            throw ArchiveError.layout("entries are written through the link \(l)")
        }
    }

    /// The checks on the expanded tree: `directory` holds exactly `Matrix.app`, a real directory;
    /// every symlink in it resolves inside it; the total size is within the limit.
    public static func checkExpanded(_ directory: URL, archiveSize: UInt64) throws -> URL {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        guard items == ["Matrix.app"] else { throw ArchiveError.layout("it holds \(items.joined(separator: ", ")), not Matrix.app alone") }
        let app = directory.appendingPathComponent("Matrix.app")
        var st = stat()
        guard lstat(app.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw ArchiveError.layout("Matrix.app is not a real directory") }
        let root = app.resolvingSymlinksInPath().standardizedFileURL.path
        var total: UInt64 = 0
        let limit = expansionLimit(archiveSize: archiveSize)
        guard let walker = fm.enumerator(atPath: app.path) else { throw ArchiveError.unreadable("cannot list the expanded app") }
        while let rel = walker.nextObject() as? String {
            let path = app.appendingPathComponent(rel).path
            guard lstat(path, &st) == 0 else { throw ArchiveError.unreadable(rel) }
            total += UInt64(max(0, st.st_size))
            guard total <= limit else { throw ArchiveError.tooLarge(total, limit: limit) }
            if st.st_mode & S_IFMT == S_IFLNK {
                guard let target = try? fm.destinationOfSymbolicLink(atPath: path), !target.hasPrefix("/") else {
                    throw ArchiveError.layout("the link \(rel) is absolute")
                }
                let resolved = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL.path
                guard resolved == root || resolved.hasPrefix(root + "/") else { throw ArchiveError.layout("the link \(rel) points outside Matrix.app") }
            }
        }
        return app
    }

    /// Copy the archive at `source` to `destination` (created exclusively, 0600) through one open
    /// descriptor, hashing as it goes, and check size and SHA-384. What lands at `destination` is
    /// exactly the bytes that were hashed.
    public static func copyVerified(from source: URL, to destination: URL, size: UInt64, sha384: String) throws -> Data {
        let src = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard src >= 0 else { throw ArchiveError.unreadable("\(source.lastPathComponent): \(String(cString: strerror(errno)))") }
        let input = FileHandle(fileDescriptor: src, closeOnDealloc: true)
        let dst = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dst >= 0 else { throw ArchiveError.unreadable("\(destination.path): \(String(cString: strerror(errno)))") }
        let output = FileHandle(fileDescriptor: dst, closeOnDealloc: true)
        var hasher = SHA384(), count: UInt64 = 0, all = Data()
        while true {
            let chunk = try input.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            count += UInt64(chunk.count)
            guard count <= size else { throw DownloadError.sizeMismatch(expected: Int64(clamping: size), got: Int64(clamping: count)) }
            hasher.update(data: chunk)
            all.append(chunk)
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        try Fetcher.check(digest: hasher.finalize(), count: Int64(clamping: count), size: Int64(clamping: size), sha384: sha384)
        return all
    }
}
