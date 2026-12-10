import AppKit
import CoreServices
import Foundation
import os

@MainActor final class EgoLiteInstaller {
    static let shared = EgoLiteInstaller()
    private nonisolated static let name = "ego lite.app"
    private static let bundleID = "com.citrolabs.ego.lite"
    private let applications = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
    private var installing: Task<Void, Error>?
    private var downloadPercent: Int?
    private var downloading = false
    private init() {}

    private func installedApp() -> URL? {
        let candidates = [
            applications.appendingPathComponent(Self.name, isDirectory: true),
            URL(fileURLWithPath: "/Applications", isDirectory: true).appendingPathComponent(Self.name, isDirectory: true),
        ]
        return candidates.first { Bundle(url: $0)?.bundleIdentifier == Self.bundleID }
    }

    func status() -> [String: Any] {
        if isInstalling {
            var result: [String: Any] = ["state": "installing", "phase": downloading ? "downloading" : "installing"]
            if downloading, let downloadPercent { result["percent"] = downloadPercent }
            return result
        }
        guard installedApp() != nil else { return ["state": "notInstalled"] }
        let files = FileManager.default
        let command = files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ego-browser")
        if files.isExecutableFile(atPath: command.path) { return ["state": "ready"] }
        if (try? files.destinationOfSymbolicLink(atPath: command.path)) != nil { return ["state": "needsOpen"] }
        return ["state": "needsSetup"]
    }

    func install() async throws {
        if let installing { return try await installing.value }
        if installedApp() != nil { return }
        let destination = applications
        downloadPercent = nil
        downloading = true
        let report: @Sendable (Int) -> Void = { [weak self] percent in
            Task { @MainActor [weak self] in
                guard let self, self.downloading else { return }
                self.downloadPercent = max(self.downloadPercent ?? 0, percent)
            }
        }
        let task = Task {
            let image = try await Self.download(report: report)
            downloading = false
            try await Task.detached(priority: .utility) {
                defer { try? FileManager.default.removeItem(at: image) }
                try Self.install(diskImage: image, in: destination)
            }.value
        }
        installing = task
        defer {
            installing = nil
            downloading = false
            downloadPercent = nil
        }
        try await task.value
    }

    func waitForInstallation() async {
        _ = await installing?.result
    }

    var isInstalling: Bool { installing != nil }

    func open() async throws {
        guard let app = installedApp() else { throw BridgeError(code: "ego_not_installed") }
        try await Task.detached(priority: .utility) { try Self.verify(app) }.value
        _ = try await NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
        private struct State {
            var lastPercent = -1
            var result: Result<URL, Error>?
        }

        private let source: URL
        private let report: @Sendable (Int) -> Void
        private let completion: CheckedContinuation<URL, Error>
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(source: URL, report: @escaping @Sendable (Int) -> Void, completion: CheckedContinuation<URL, Error>) {
            self.source = source
            self.report = report
            self.completion = completion
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let result = Result {
                guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.scheme == source.scheme, http.url?.host == source.host else {
                    throw BridgeError(code: "ego_download_failed")
                }
                // Foundation removes the download file when this callback returns.
                let file = try DesktopTemporaryDirectory.resolve().appendingPathComponent("hh-ego-\(UUID().uuidString).dmg")
                try FileManager.default.moveItem(at: location, to: file)
                return file
            }
            state.withLock { $0.result = result }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let result = state.withLock { $0.result }
            if let error {
                if let file = try? result?.get() { try? FileManager.default.removeItem(at: file) }
                completion.resume(throwing: error)
            } else {
                completion.resume(with: result ?? .failure(BridgeError(code: "ego_download_failed")))
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard totalBytesExpectedToWrite > 0 else { return }
            let percent = Int(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) * 100)
            let changed = state.withLock { current in
                guard percent > current.lastPercent else { return false }
                current.lastPercent = percent
                return true
            }
            if changed { report(percent) }
        }
    }

    private nonisolated static func download(report: @escaping @Sendable (Int) -> Void) async throws -> URL {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x64"
        #endif
        let url = URL(string: "https://cdn.ego.app/setup/macos/\(architecture)/egolite-fHoqgZ74bOEM.dmg")!
        return try await download(from: url, report: report)
    }

    private nonisolated static func download(from url: URL, report: @escaping @Sendable (Int) -> Void) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 300
        return try await withCheckedThrowingContinuation { completion in
            let delegate = DownloadProgress(source: url, report: report, completion: completion)
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            session.downloadTask(with: url).resume()
            session.finishTasksAndInvalidate()
        }
    }

    private nonisolated static func install(diskImage: URL, in applications: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        let staging = applications.appendingPathComponent(".hh-ego-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var mounted = false
        defer {
            if !mounted { try? files.removeItem(at: staging) }
        }
        let mount = staging.appendingPathComponent("mount", isDirectory: true)
        try files.createDirectory(at: mount, withIntermediateDirectories: false)
        try run("/usr/bin/hdiutil", [
            "attach", diskImage.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path,
        ], error: "ego_image_failed")
        mounted = true
        let source = mount.appendingPathComponent(Self.name, isDirectory: true)
        let stagedApp = staging.appendingPathComponent(Self.name, isDirectory: true)
        // Finder metadata on the mounted bundle can fail strict signature verification.
        // Omit that metadata while retaining any quarantine information.
        let copy = Result {
            try run("/usr/bin/ditto", ["--norsrc", "--qtn", source.path, stagedApp.path], error: "ego_copy_failed")
        }
        try run("/usr/bin/hdiutil", ["detach", mount.path, "-quiet"], error: "ego_image_failed")
        mounted = false
        try copy.get()
        var quarantinedApp = stagedApp
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
            kLSQuarantineAgentNameKey as String: "hi harness",
        ]
        try quarantinedApp.setResourceValues(values)
        try verify(stagedApp)
        // The same-volume move publishes a complete bundle and never replaces an existing install.
        try files.moveItem(at: stagedApp, to: applications.appendingPathComponent(Self.name, isDirectory: true))
    }

    private nonisolated static func verify(_ app: URL) throws {
        let requirement = #"=anchor apple generic and identifier "com.citrolabs.ego.lite" and certificate leaf[subject.OU] = "JGQLC6YQYJ""#
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R", requirement, app.path], error: "ego_signature_failed")
        try run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path], error: "ego_signature_failed")
    }

    private nonisolated static func run(_ executable: String, _ arguments: [String], error: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.environment = try DesktopTemporaryDirectory.sanitizedProcessEnvironment()
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BridgeError(code: error) }
    }
}
