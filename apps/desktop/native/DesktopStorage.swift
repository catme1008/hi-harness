import Darwin
import Foundation

enum DesktopTemporaryDirectoryError: LocalizedError, Equatable {
    case unavailable(reason: String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return "System user temporary directory is unavailable (\(reason))."
        }
    }
}

// Resolves macOS's per-user temporary directory via confstr instead of trusting an inherited TMPDIR.
enum DesktopTemporaryDirectory {
    static func resolve(provider: () -> String? = systemUserTempPath) throws -> URL {
        guard let raw = provider(), !raw.isEmpty else {
            throw DesktopTemporaryDirectoryError.unavailable(reason: "confstr_failed")
        }
        return try validate(path: raw)
    }

    static func systemUserTempPath() -> String? {
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        let written = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard written > 0, written <= buffer.count else { return nil }
        let path = String(cString: buffer)
        return path.isEmpty ? nil : path
    }

    static func validate(path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw DesktopTemporaryDirectoryError.unavailable(reason: "not_absolute")
        }
        let trailing = path.reversed().prefix(while: { $0 == "/" }).count
        let trimmed = path.count > 1 && trailing > 0 ? String(path.dropLast(trailing)) : path
        let target = trimmed.isEmpty ? "/" : trimmed
        var linkInfo = stat()
        guard lstat(target, &linkInfo) == 0 else {
            throw DesktopTemporaryDirectoryError.unavailable(reason: "missing_or_inaccessible")
        }
        guard (linkInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw DesktopTemporaryDirectoryError.unavailable(reason: "not_directory")
        }
        guard faccessat(AT_FDCWD, target, R_OK | W_OK | X_OK, AT_EACCESS) == 0 else {
            throw DesktopTemporaryDirectoryError.unavailable(reason: "not_writable")
        }
        return URL(fileURLWithPath: target, isDirectory: true)
    }

    static func sanitizedProcessEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        provider: () -> String? = systemUserTempPath
    ) throws -> [String: String] {
        var env = base
        env["TMPDIR"] = try resolve(provider: provider).path
        return env
    }

    @discardableResult
    static func ensureProcessEnvironment(provider: () -> String? = systemUserTempPath) throws -> URL {
        let directory = try resolve(provider: provider)
        guard setenv("TMPDIR", directory.path, 1) == 0 else {
            throw DesktopTemporaryDirectoryError.unavailable(reason: "setenv_failed")
        }
        return directory
    }
}

// Only the native host that owns a file can supply cleanup candidates.
struct DesktopStorageFile: Hashable, Sendable {
    let url: URL
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let bytes: Int64

    static func regularFile(_ url: URL) throws -> DesktopStorageFile? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        return DesktopStorageFile(url: url, device: info.st_dev, inode: info.st_ino, size: info.st_size,
                                  modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                                  bytes: info.st_blocks * 512)
    }
}

struct DesktopStorageCleanup: Sendable {
    var removed = 0
    var skipped = 0
    var failed = 0

    // Both lists come from the owning native component. A changed or newly arrived file is never selected.
    static func remove(_ confirmed: [DesktopStorageFile], eligible: [DesktopStorageFile]) -> Self {
        let current = Set(eligible)
        var result = Self()
        for file in confirmed {
            guard current.contains(file) else { result.skipped += 1; continue }
            if unlink(file.url.path) == 0 { result.removed += 1 }
            else if errno == ENOENT { result.skipped += 1 }
            else { result.failed += 1 }
        }
        return result
    }

    var payload: [String: Int] { ["removed": removed, "skipped": skipped, "failed": failed] }
}

enum DesktopStorage {
    private static let keys: Set<URLResourceKey> = [
        .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
    ]

    static func usage(in directory: URL) throws -> [String: Int64] {
        let root = directory.resolvingSymlinksInPath()
        var scanError: Error?
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { _, error in
                if fileDisappeared(error) { return true }
                scanError = error
                return false
            }
        ) else { throw CocoaError(.fileReadUnknown) }
        var totals: [String: Int64] = ["data": 0, "runtime": 0, "history": 0, "cache": 0, "logs": 0, "other": 0]
        var top = ""
        var nested: String?
        for case let file as URL in files {
            // Foundation can add /private to enumerated paths under /var or /tmp.
            // The enumerator level gives the relative depth independently of those aliases.
            if files.level == 1 {
                top = file.lastPathComponent
                nested = nil
            } else if files.level == 2 {
                nested = file.lastPathComponent
            }
            do {
                let values = try file.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true { continue }
                if top == "backups" {
                    if values.isDirectory == true { files.skipDescendants() }
                    continue
                }
                guard values.isRegularFile == true else { continue }
                guard let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize else {
                    throw CocoaError(.fileReadUnknown)
                }
                totals[category(top, nested), default: 0] += Int64(bytes)
            } catch {
                if !fileDisappeared(error) { throw error }
            }
        }
        if let scanError { throw scanError }
        return totals
    }

    private static func category(_ top: String, _ nested: String?) -> String {
        if let category = DesktopEdition.storageCategory(top, nested) { return category }
        switch top {
        case "data": return "data"
        case "codex-cli", "HH Helper", "harnesses": return "runtime"
        case "desktop-update": return "cache"
        case "monitoring", "runtime.log": return "logs"
        case "codex-home":
            switch nested {
            case ".tmp", "cache", "models_cache.json": return "cache"
            case "logs_2.sqlite", "logs_2.sqlite-wal", "logs_2.sqlite-shm": return "logs"
            default: return "history"
            }
        default: return RuntimeLog.isArchiveName(top) ? "logs" : "other"
        }
    }

    private static func fileDisappeared(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError) ||
            (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }
}
