import Foundation
import Darwin

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("Assertion failed: \(message)\n", stderr)
        exit(1)
    }
}

func expectUnavailable(_ reason: String, _ body: () throws -> Any) {
    do {
        _ = try body()
        fputs("Expected DesktopTemporaryDirectoryError.unavailable(\(reason)), but succeeded\n", stderr)
        exit(1)
    } catch let error as DesktopTemporaryDirectoryError {
        expect(error == .unavailable(reason: reason), "expected \(reason), got \(error)")
    } catch {
        fputs("Expected DesktopTemporaryDirectoryError, got \(error)\n", stderr)
        exit(1)
    }
}

@main struct TempDirectoryCheck {
    static func main() async throws {
        let externalBadTemp = ProcessInfo.processInfo.environment["TMPDIR"] ?? ""
        expect(externalBadTemp.contains("hh-deleted-external-tmpdir"), "test must start with a deleted external TMPDIR")
        expect(!FileManager.default.fileExists(atPath: externalBadTemp), "external TMPDIR must not exist")

        // 1. System temp directory ignores external TMPDIR and resolves via confstr(_CS_DARWIN_USER_TEMP_DIR).
        let resolved = try DesktopTemporaryDirectory.resolve()
        expect(resolved.path != externalBadTemp, "resolved temp dir must not use external TMPDIR")
        expect(FileManager.default.fileExists(atPath: resolved.path), "resolved temp dir must exist")
        expect(faccessat(AT_FDCWD, resolved.path, R_OK | W_OK | X_OK, AT_EACCESS) == 0, "resolved temp dir must be writable")

        // 2. DesktopCommand.commandEnvironment ignores external TMPDIR and sets validated OS user temp dir.
        let resources = URL(fileURLWithPath: "/Applications/hi harness.app/Contents/Resources", isDirectory: true)
        let env = try DesktopCommand.commandEnvironment(resources: resources, shellPath: "/usr/bin")
        expect(env["TMPDIR"] == resolved.path, "commandEnvironment must set TMPDIR to OS user temp dir")
        expect(env["TMPDIR"] != externalBadTemp, "commandEnvironment must not forward external TMPDIR")

        // 3. sanitizedProcessEnvironment replaces deleted external TMPDIR while preserving other variables.
        let sanitized = try DesktopTemporaryDirectory.sanitizedProcessEnvironment(base: [
            "TMPDIR": externalBadTemp,
            "CUSTOM_FLAG": "keep",
        ])
        expect(sanitized["TMPDIR"] == resolved.path, "sanitizedProcessEnvironment must replace TMPDIR")
        expect(sanitized["CUSTOM_FLAG"] == "keep", "sanitizedProcessEnvironment must keep unrelated env vars")

        // 4. Failure cases report explicit errors instead of falling back silently.
        expectUnavailable("confstr_failed") { try DesktopTemporaryDirectory.resolve(provider: { nil }) }
        expectUnavailable("confstr_failed") { try DesktopTemporaryDirectory.resolve(provider: { "" }) }
        expectUnavailable("not_absolute") { try DesktopTemporaryDirectory.resolve(provider: { "relative/tmp" }) }
        expectUnavailable("missing_or_inaccessible") {
            try DesktopTemporaryDirectory.resolve(provider: { externalBadTemp })
        }

        let fixture = resolved.appendingPathComponent("hh-temp-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            _ = chmod(fixture.appendingPathComponent("readonly").path, 0o700)
            try? FileManager.default.removeItem(at: fixture)
        }

        let regularFile = fixture.appendingPathComponent("file")
        try Data("x".utf8).write(to: regularFile)
        expectUnavailable("not_directory") { try DesktopTemporaryDirectory.resolve(provider: { regularFile.path }) }

        let targetDir = fixture.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let symlinkDir = fixture.appendingPathComponent("symlink-dir")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: targetDir)
        expectUnavailable("not_directory") { try DesktopTemporaryDirectory.resolve(provider: { symlinkDir.path }) }

        let readOnlyDir = fixture.appendingPathComponent("readonly", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        if geteuid() != 0 {
            expectUnavailable("not_writable") { try DesktopTemporaryDirectory.resolve(provider: { readOnlyDir.path }) }
        }

        expectUnavailable("confstr_failed") {
            try DesktopCommand.commandEnvironment(resources: resources, shellPath: "", temporaryDirectory: {
                throw DesktopTemporaryDirectoryError.unavailable(reason: "confstr_failed")
            })
        }

        // 5. DesktopCommand.command passes the sanitized OS user temp dir to a real child process.
        let child = try await DesktopCommand.command("/usr/bin/printenv", ["TMPDIR"], env: env)
        let childTmpDir = child.output.trimmingCharacters(in: .whitespacesAndNewlines)
        expect(child.code == 0, "printenv TMPDIR should succeed, got exit \(child.code)")
        expect(childTmpDir == resolved.path, "child process TMPDIR should match OS temp dir, got '\(childTmpDir)'")
        expect(childTmpDir != externalBadTemp, "child process must not inherit deleted external TMPDIR")

        // 6. ensureProcessEnvironment updates the current process TMPDIR away from the deleted external value.
        let ensured = try DesktopTemporaryDirectory.ensureProcessEnvironment()
        expect(ensured.path == resolved.path, "ensureProcessEnvironment must return resolved directory")
        expect(ProcessInfo.processInfo.environment["TMPDIR"] == resolved.path, "ensureProcessEnvironment must set process TMPDIR")

        print("native temp directory checks passed")
    }
}
