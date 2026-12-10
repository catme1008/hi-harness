import CryptoKit
import Foundation

@MainActor final class DingTalkConnector {
    private let directory: URL
    private let environment: @MainActor () throws -> [String: String]
    private static let downloadTimeout = 300

    enum Phase: String {
        case downloading, installing
    }

    struct Progress {
        let phase: Phase
        let startedAt = Date()
        let limit: Int?
        var percent: Int?

        var payload: [String: Any] {
            var info: [String: Any] = ["phase": phase.rawValue, "startedAt": startedAt.timeIntervalSince1970 * 1000]
            if let percent { info["percent"] = percent }
            if let limit { info["limit"] = limit }
            return info
        }
    }

    private struct Waiter {
        let identity: String
        let report: (Progress) -> Void
        let completion: CheckedContinuation<Bool, Error>
    }

    private var installProgress = Progress(phase: .downloading, limit: downloadTimeout)
    private var installation: Task<String, Error>?
    private var installGeneration = UUID()
    private var installWaiters: [UUID: Waiter] = [:]

    init(directory: URL, environment: @escaping @MainActor () throws -> [String: String]) {
        self.directory = directory
        self.environment = environment
    }

    private var managedCLI: URL { directory.appendingPathComponent("bin/dws") }

    func install(id: UUID, identity: String, report: @escaping (Progress) -> Void) async throws -> Bool {
        if FileManager.default.isExecutableFile(atPath: managedCLI.path) { return true }
        guard installWaiters[id] == nil else { throw BridgeError(code: "conflict") }
        if installation == nil {
            let env = try environment()
            installProgress = Progress(phase: .downloading, limit: Self.downloadTimeout)
            beginInstall(env: env)
        }
        return try await withCheckedThrowingContinuation { completion in
            installWaiters[id] = Waiter(identity: identity, report: report, completion: completion)
            report(installProgress)
        }
    }

    func cancel(id: UUID, identity: String) {
        guard let waiter = installWaiters[id], waiter.identity == identity else { return }
        installWaiters.removeValue(forKey: id)
        waiter.completion.resume(returning: false)
        if installWaiters.isEmpty {
            installGeneration = UUID()
            installation?.cancel()
            installation = nil
        }
    }

    private func updateInstall(_ generation: UUID, percent: Int? = nil) {
        guard generation == installGeneration, installProgress.phase == .downloading else { return }
        if let percent {
            guard percent > (installProgress.percent ?? -1) else { return }
            installProgress.percent = percent
        } else {
            installProgress = Progress(phase: .installing, limit: nil)
        }
        for waiter in installWaiters.values { waiter.report(installProgress) }
    }

    // URLSession 在串行委托队列调用这些方法；归档须在临时下载文件回收前移入安装目录。
    private final class ArchiveDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let target: URL
        let report: @Sendable (Int) -> Void
        let completion: CheckedContinuation<Void, Error>
        var moveResult: Result<Void, Error>?
        var lastPercent = -1

        init(target: URL, report: @escaping @Sendable (Int) -> Void, completion: CheckedContinuation<Void, Error>) {
            self.target = target
            self.report = report
            self.completion = completion
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard totalBytesExpectedToWrite > 0 else { return }
            let percent = Int(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) * 100)
            if percent > lastPercent {
                lastPercent = percent
                report(percent)
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            moveResult = Result {
                guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { throw BridgeError(code: "dingtalk_install_failed") }
                try FileManager.default.moveItem(at: location, to: target)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { completion.resume(throwing: error) }
            else { completion.resume(with: moveResult ?? .failure(BridgeError(code: "dingtalk_install_failed"))) }
        }
    }

    private func beginInstall(env: [String: String]) {
        let generation = UUID()
        installGeneration = generation
        let target = managedCLI, downloadTimeout = Self.downloadTimeout
        let task = Task.detached(priority: .utility) {
            do {
                #if arch(arm64)
                let arch = "arm64", checksum = "f517d980bdaf18bfc8b1ae92707419d8ddcbb876b4565bbf7ef235d7db79a0fb"
                #else
                let arch = "amd64", checksum = "92e49a50147d2295c129962db709ed906b88294d5975b963203eb5f72fd78c75"
                #endif
                let source = URL(string: "https://github.com/DingTalk-Real-AI/dingtalk-workspace-cli/releases/download/v1.0.68/dws-darwin-\(arch).tar.gz")!
                let files = FileManager.default
                let staging = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                defer { try? files.removeItem(at: staging) }
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForResource = TimeInterval(downloadTimeout)
                let downloader = URLSession(configuration: configuration)
                defer { downloader.finishTasksAndInvalidate() }
                let archive = staging.appendingPathComponent("dws.tar.gz")
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { completion in
                        let download = downloader.downloadTask(with: source)
                        download.delegate = ArchiveDownload(target: archive, report: { percent in
                            Task { await self.updateInstall(generation, percent: percent) }
                        }, completion: completion)
                        download.resume()
                        if Task.isCancelled { download.cancel() }
                    }
                } onCancel: { downloader.getAllTasks { $0.forEach { $0.cancel() } } }
                try Task.checkCancellation()
                await self.updateInstall(generation)
                guard SHA256.hash(data: try Data(contentsOf: archive, options: .mappedIfSafe)).map({ String(format: "%02x", $0) }).joined() == checksum else {
                    throw BridgeError(code: "dingtalk_install_failed")
                }
                let extract = try await DesktopCommand.command("/usr/bin/tar", ["-xzf", archive.path, "-C", staging.path, "./dws"], env: env, cancellable: true)
                try Task.checkCancellation()
                guard extract.code == 0 else { throw BridgeError(code: "dingtalk_install_failed") }
                try files.moveItem(at: staging.appendingPathComponent("dws"), to: target)
                return target.path
            } catch let error as URLError where error.code == .timedOut {
                throw BridgeError(code: "dingtalk_download_timeout")
            } catch { throw BridgeError(code: "dingtalk_install_failed") }
        }
        installation = task
        Task {
            let result = await task.result
            guard generation == installGeneration else { return }
            installation = nil
            let waiters = installWaiters
            installWaiters.removeAll()
            for waiter in waiters.values { waiter.completion.resume(with: result.map { _ in true }) }
        }
    }
}

@MainActor func dingTalkChannelActions(_ config: CollectorConfig) -> DesktopChannelAction {
    let directory = config.channelDirectories?["dingtalk"].map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: config.queuePath).deletingLastPathComponent().appendingPathComponent("dingtalk")
    let environment: @MainActor () throws -> [String: String] = {
        #if !HH_STANDALONE_CLIENT
        if let installed = CollectorApp.installed { return try installed.runtime.commandEnvironment() }
        #endif
        return try DesktopCommand.commandEnvironment(
            resources: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources"),
            shellPath: ProcessInfo.processInfo.environment["PATH"] ?? "")
    }
    let dingTalk = DingTalkConnector(directory: directory, environment: environment)
    return { host, method, input in
        let revision = host.identity.revision
        guard let rawId = input["attemptId"] as? String, let id = UUID(uuidString: rawId) else {
            throw BridgeError(code: "invalid_request")
        }
        if method == "cancelInstall" {
            dingTalk.cancel(id: id, identity: revision)
            return NSNull()
        }
        guard method == "install" else { throw BridgeError(code: "unsupported") }
        let installed = try await dingTalk.install(id: id, identity: revision) { [weak host] progress in
            var payload = progress.payload
            payload["cancelId"] = rawId
            host?.channelProgress(payload, connection: "dingtalk", revision: revision)
        }
        guard host.identity.revision == revision else { throw BridgeError(code: "identity_changed") }
        return installed
    }
}
