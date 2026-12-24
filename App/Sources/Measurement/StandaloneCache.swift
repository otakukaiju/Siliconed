import Darwin
import Foundation

/// Only the standalone compilation identity. The next silicore-server launch uses its existing
/// build-mismatch reset path to retire that process's generated assets and specializations.
package enum StandaloneCache {
    package static let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Siliconed-server", isDirectory: true)

    /// Call under the server's exclusive job admission or the offline server.lock.
    /// Do not recursively remove folders or touch model weights, GUI caches or another process's files.
    package static func invalidate(in directory: URL = StandaloneCache.directory) throws {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw POSIXError(.EPERM)
        }
        let marker = directory.appendingPathComponent("compiled-for").path
        // unlink never follows a symlink in the final component and fails on directories.
        if unlink(marker) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
