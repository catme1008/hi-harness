import AppKit
import Darwin
import os

struct HarnessSetupError: Error { let code: String }

struct CodexArchiveResult: Decodable { let archived: Int; let unconfirmed: Int }

enum CodexEnvironmentIssue: LocalizedError, Equatable {
    case missing, invalid, appServer, incomplete([String]), loginRequired

    var errorDescription: String? {
        switch self {
        case .missing: return DesktopLanguage.text("未找到 Codex CLI。请安装，或选择本机的 codex 可执行文件。", "Codex CLI was not found. Install it or choose a local Codex executable.")
        case .invalid: return DesktopLanguage.text("Codex CLI 无法启动。请更新，或选择另一个可执行文件。", "Could not start Codex CLI. Update it or choose another executable.")
        case .appServer: return DesktopLanguage.text("当前 Codex 无法启动 app-server，请更新 Codex CLI。", "Codex could not start app-server. Update Codex CLI.")
        case .incomplete: return DesktopLanguage.text("Codex 安装不完整，暂时无法使用。请修复后再试。", "The Codex installation is incomplete. Repair it and try again.")
        case .loginRequired: return DesktopLanguage.text("Codex 尚未登录 ChatGPT。", "Codex is not signed in to ChatGPT.")
        }
    }
}

struct CodexCliProgress: Decodable {
    enum Phase: String, Decodable { case checking, downloading, verifying, installing, activating }
    let phase: Phase
    var receivedBytes: Int? = nil
    var totalBytes: Int? = nil

    var payload: [String: Any] {
        var result: [String: Any] = ["phase": phase.rawValue]
        if let receivedBytes, let totalBytes {
            result["receivedBytes"] = receivedBytes; result["totalBytes"] = totalBytes
        }
        return result
    }
}

enum DesktopCommand {
    static func commandEnvironment(
        resources: URL,
        shellPath: String,
        temporaryDirectory: () throws -> URL = { try DesktopTemporaryDirectory.resolve() }
    ) throws -> [String: String] {
        let original = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        // Preserve OS/proxy configuration, not developer HH_*/API credentials, external TMPDIR, or Node injection flags.
        for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "all_proxy", "no_proxy", "SSL_CERT_FILE", "SSL_CERT_DIR"] {
            if let value = original[key] { env[key] = value }
        }
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        env["TMPDIR"] = try temporaryDirectory().path
        env["PATH"] = [resources.appendingPathComponent("bin").path, shellPath, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].filter { !$0.isEmpty }.joined(separator: ":")
        return env
    }
    nonisolated static func command(_ executable: String, _ args: [String], env: [String: String], input: Data? = nil, mergeError: Bool = true, cancellable: Bool = false, timeoutSeconds: Int = 40, onLaunch: (@MainActor () -> Void)? = nil, onOutputLine: (@MainActor (String) -> Void)? = nil) async throws -> (code: Int32, output: String, timedOut: Bool) {
        let process = Process()
        @Sendable func interrupt() {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            kill(getpgid(pid) == pid ? -pid : pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                guard process.isRunning else { return }
                kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
            }
        }
        let worker = Task.detached {
            try Task.checkCancellation()
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = args; process.environment = env
            let output = Pipe(); process.standardOutput = output
            // Small command responses contain no auth secrets; errors stay separate from the JSON protocol.
            process.standardError = mergeError ? output : FileHandle.nullDevice
            let source = Pipe(); process.standardInput = source
            try process.run()
            if let onLaunch { await onLaunch() }
            if Task.isCancelled { interrupt() }
            let timedOut = OSAllocatedUnfairLock(initialState: false)
            let timeout = DispatchWorkItem {
                guard process.isRunning else { return }
                let pid = process.processIdentifier
                timedOut.withLock { $0 = kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) == 0 }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeout)
            if let input { try source.fileHandleForWriting.write(contentsOf: input) }
            try source.fileHandleForWriting.close()
            let handle = output.fileHandleForReading
            let result: String
            if let onOutputLine {
                var pending = Data()
                var lastLine = ""
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    pending.append(chunk)
                    while let end = pending.firstIndex(of: 10) {
                        lastLine = String(decoding: pending[..<end], as: UTF8.self)
                        pending.removeSubrange(...end)
                        await onOutputLine(lastLine)
                    }
                }
                result = lastLine
            } else {
                result = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
            }
            process.waitUntilExit(); timeout.cancel()
            return (process.terminationStatus, result, timedOut.withLock { $0 })
        }
        if !cancellable { return try await worker.value }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
            interrupt()
        }
    }
}
