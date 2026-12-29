import Darwin
import Foundation

/// Only the SQLite files Sheaf owns in Application Support. SQLite opens its
/// journal and WAL files by name, so check those alongside the main database.
final class LocalSQLiteFiles {
    private let directory: Int32
    private let name: String
    private static let suffixes = ["", "-wal", "-shm", "-journal"]

    init?(_ url: URL) {
        let fd = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        directory = fd
        name = url.lastPathComponent
    }

    deinit { Darwin.close(directory) }

    private func isOrdinaryFileOrAbsent(_ filename: String) -> Bool {
        var info = stat()
        guard fstatat(directory, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
    }

    /// SQLITE_OPEN_NOFOLLOW also rejects the system's /var alias. Get the
    /// physical parent path from the open directory, never by resolving a
    /// link at the database itself.
    var checkedPath: String? {
        guard Self.suffixes.allSatisfy({ isOrdinaryFileOrAbsent(name + $0) }) else { return nil }
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(directory, F_GETPATH, &path) == 0,
              let parent = String(validating: path.prefix { $0 != 0 }, as: UTF8.self) else { return nil }
        return parent + "/" + name
    }

    /// Never recurse into a directory or follow a link found at a cache name.
    func removeCache() -> Bool {
        guard checkedPath != nil else { return false }
        for suffix in Self.suffixes {
            if unlinkat(directory, name + suffix, 0) != 0 && errno != ENOENT { return false }
        }
        return true
    }
}
