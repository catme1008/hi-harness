import AppKit
import Foundation
import CryptoKit
import Security

struct DesktopReleaseConfig: Decodable {
    let version: String
    let build: Int
    let manifestURL: URL?
    var testVersion: String?
    var previewVersion: String?
    var manualUpdates: Bool?

    func validatedURL() throws -> URL {
        guard let manifestURL else { throw ReleaseCheckError.invalidConfiguration }
        let local = manifestURL.scheme == "http" && ["127.0.0.1", "localhost"].contains(manifestURL.host ?? "")
        guard (manifestURL.scheme == "https" || local), manifestURL.host != nil,
              manifestURL.user == nil, manifestURL.password == nil, manifestURL.fragment == nil,
              ReleaseVersion(version) != nil, build > 0 else { throw ReleaseCheckError.invalidConfiguration }
        return manifestURL
    }
}

private struct ReleaseVersion: Comparable {
    let parts: [Int]
    let isDevelopment: Bool

    init?(_ text: String) {
        guard text.range(of: #"^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-dev([0-9]{0,9}|-[a-f0-9]{7,40}))?\z"#, options: .regularExpression) != nil else { return nil }
        let components = text.split(separator: "-", maxSplits: 1)
        parts = components[0].split(separator: ".").compactMap { Int($0) }
        isDevelopment = components.count == 2
    }

    init?(bundle: Bundle) {
        guard let shortVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              let base = ReleaseVersion(shortVersion), !base.isDevelopment else { return nil }
        if let display = bundle.infoDictionary?["CFBundleGetInfoString"] as? String,
           let development = ReleaseVersion(display), development.isDevelopment, development.parts == base.parts {
            self = development
        } else {
            self = base
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.parts != rhs.parts { return lhs.parts.lexicographicallyPrecedes(rhs.parts) }
        return lhs.isDevelopment && !rhs.isDevelopment
    }
}

private struct ReleaseManifest: Decodable {
    struct Release: Decodable {
        let version: String
        let tag: String
        let url: URL
        let sha256: String
        let size: Int64
        let notes: String
        let publishedAt: String
    }
    let release: Release?
    enum CodingKeys: String, CodingKey { case release }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.release) else { throw ReleaseCheckError.invalidResponse }
        release = try container.decodeIfPresent(Release.self, forKey: .release)
    }
}

enum ReleaseCheckError: String, Error {
    case invalidConfiguration, authenticationRequired, invalidResponse, networkFailure, serverFailure
}

struct ReleaseCheckResult: Encodable {
    let state: String
    let currentVersion: String
    let latestVersion: String?
    let downloadURL: URL?
    let notes: String?
    let sha256: String?
    let size: Int64?
}

struct DesktopReleaseChecker {
    let config: DesktopReleaseConfig

    func check(session: URLSession = URLSession(configuration: .ephemeral)) async throws -> ReleaseCheckResult {
        if config.manualUpdates == true {
            guard config.manifestURL == nil, config.previewVersion == nil, config.testVersion == nil,
                  ReleaseVersion(config.version) != nil, config.build > 0 else { throw ReleaseCheckError.invalidConfiguration }
            return ReleaseCheckResult(state: "manual_install", currentVersion: config.version,
                latestVersion: nil, downloadURL: nil, notes: nil, sha256: nil, size: nil)
        }
        if let previewVersion = config.previewVersion {
            guard config.testVersion == nil, ReleaseVersion(config.version) != nil, config.build > 0,
                  previewVersion.hasPrefix(config.version + "-prod."),
                  previewVersion.range(of: #"^\d+\.\d+\.\d+-prod\.\d{8}\.[1-9]\d*$"#, options: .regularExpression) != nil else { throw ReleaseCheckError.invalidConfiguration }
            return ReleaseCheckResult(state: "production_preview", currentVersion: previewVersion,
                latestVersion: nil, downloadURL: nil, notes: nil, sha256: nil, size: nil)
        }
        if let testVersion = config.testVersion {
            if config.manifestURL != nil { _ = try config.validatedURL() }
            guard ReleaseVersion(config.version) != nil, config.build > 0,
                  testVersion.hasPrefix(config.version + "-sit."),
                  testVersion.range(of: #"^\d+\.\d+\.\d+-sit\.\d{8}\.[1-9]\d*$"#, options: .regularExpression) != nil else { throw ReleaseCheckError.invalidConfiguration }
            return ReleaseCheckResult(state: "test_build", currentVersion: testVersion,
                latestVersion: nil, downloadURL: nil, notes: nil, sha256: nil, size: nil)
        }
        let url = try config.validatedURL()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw ReleaseCheckError.networkFailure }
        guard let http = response as? HTTPURLResponse else { throw ReleaseCheckError.invalidResponse }
        if [401, 403].contains(http.statusCode) { throw ReleaseCheckError.authenticationRequired }
        guard http.statusCode == 200 else { throw ReleaseCheckError.serverFailure }
        guard http.url == url, http.mimeType == "application/json" else { throw ReleaseCheckError.invalidResponse }
        return try evaluate(data)
    }

    func evaluate(_ response: Data) throws -> ReleaseCheckResult {
        _ = try config.validatedURL()
        guard response.count <= 65536 else { throw ReleaseCheckError.invalidResponse }
        let manifest: ReleaseManifest
        do { manifest = try JSONDecoder().decode(ReleaseManifest.self, from: response) }
        catch { throw ReleaseCheckError.invalidResponse }
        guard let release = manifest.release else {
            return ReleaseCheckResult(state: "no_release", currentVersion: config.version,
                latestVersion: nil, downloadURL: nil, notes: nil, sha256: nil, size: nil)
        }
        let dates = ISO8601DateFormatter()
        let fractionalDates = ISO8601DateFormatter(); fractionalDates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let version = ReleaseVersion(release.version), !version.isDevelopment,
              let current = ReleaseVersion(config.version),
              release.url.scheme == "https", release.url.host != nil, release.url.user == nil, release.url.password == nil,
              release.url.path.hasSuffix(".dmg"), release.url.fragment == nil,
              release.sha256.range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil,
              release.size > 0, release.size <= 512 * 1024 * 1024, release.notes.count <= 8000,
              release.tag.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil,
              dates.date(from: release.publishedAt) != nil || fractionalDates.date(from: release.publishedAt) != nil else {
            throw ReleaseCheckError.invalidResponse
        }
        return ReleaseCheckResult(state: version > current ? "update_available" : "up_to_date",
            currentVersion: config.version, latestVersion: release.version, downloadURL: release.url,
            notes: release.notes, sha256: release.sha256, size: release.size)
    }
}

@MainActor private final class UpdateReminderMenu: NSObject {
    private let menu = NSMenu()
    private let alert: NSAlert
    private(set) var selectedDate: Date?

    init(alert: NSAlert, button: NSButton) {
        self.alert = alert
        super.init()
        menu.autoenablesItems = false
        for (title, hour) in [
            (DesktopLanguage.text("2小时后", "In 2 hours"), -2),
            (DesktopLanguage.text("今天22:00", "Today at 22:00"), 22),
            (DesktopLanguage.text("明天00:00", "Tomorrow at 00:00"), 0),
            (DesktopLanguage.text("晚点再说", "Remind me later"), -1),
        ] {
            let item = menu.addItem(withTitle: title, action: #selector(selectReminder(_:)), keyEquivalent: "")
            item.target = self
            item.tag = hour
        }
        button.target = self
        button.action = #selector(showMenu(_:))
    }

    @objc private func showMenu(_ button: NSButton) {
        // Finish the button's mouse tracking before giving the menu its own tracking loop.
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self, weak button] in
            MainActor.assumeIsolated {
                guard let self, let button, button.window?.isVisible == true else { return }
                self.menu.minimumWidth = button.bounds.width + 12
                let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
                self.menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
                guard self.selectedDate != nil else { return }
                if let parent = self.alert.window.sheetParent {
                    parent.endSheet(self.alert.window, returnCode: .alertSecondButtonReturn)
                } else {
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                }
            }
        }
    }

    @objc private func selectReminder(_ item: NSMenuItem) {
        let now = Date()
        let fourHoursLater = now.addingTimeInterval(4 * 3600)
        selectedDate = item.tag < 0 ? now.addingTimeInterval(item.tag == -2 ? 7200 : 14400) : Calendar.current.nextDate(after: now,
            matching: DateComponents(hour: item.tag, minute: 0, second: 0),
            matchingPolicy: .nextTime) ?? fourHoursLater

    }
}

@MainActor final class DesktopUpdates: NSObject {
    private let resources: URL
    private let session: URLSession
    private let showResult: (@MainActor (ReleaseCheckResult) -> Void)?
    private let directory: URL
    private let snoozeFile: URL
    private var snoozedUntil: Date?
    private var reminder: Task<Void, Never>?
    private var deferredCheck = false
    private var busy = false
    private var phase: String?
    private var downloadID: UUID?
    private var downloadPercent: Int?
    private var updateError: String?
    private var pendingInstall: URL?
    // Controls button availability. The installer validates both apps before replacement.
    private let canInstall = Bundle.main.object(forInfoDictionaryKey: "HHSupportsInAppUpdates") as? Bool == true
    private var supportsAutoDownload: Bool { canInstall && DesktopEdition.autoDownloadPreference != nil }
    private var autoDownloadEnabled: Bool {
        guard canInstall, let key = DesktopEdition.autoDownloadPreference else { return false }
        return UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
    var canNotify: () -> Bool = { true }
    var onInstallReady: (() async throws -> Void)?
    private var checking = false
    private var polling: Task<Void, Never>?
    private var notifiedVersions: Set<String> = []
    private var result: ReleaseCheckResult?
    private var failure: ReleaseCheckError?
    private var checkedAt: Date?
    var onChange: (() -> Void)?
    init(resources: URL, directory: URL? = nil, session: URLSession = URLSession(configuration: .ephemeral),
         showResult: (@MainActor (ReleaseCheckResult) -> Void)? = nil) {
        self.resources = resources
        self.session = session
        self.showResult = showResult
        self.directory = (directory ?? resources).appendingPathComponent("desktop-update", isDirectory: true)
        snoozeFile = self.directory.appendingPathComponent("snoozed-until")
        if let text = try? String(contentsOf: snoozeFile, encoding: .utf8), let seconds = Double(text), seconds.isFinite {
            snoozedUntil = Date(timeIntervalSince1970: seconds)
        }
    }

    func start(interval: Duration = .seconds(3600)) {
        guard polling == nil else { return }
        scheduleReminder()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.checkAutomatically(windowOpened: false)
                do { try await Task.sleep(for: interval) }
                catch { return }
            }
        }
    }
    func stop() {
        polling?.cancel()
        polling = nil
        reminder?.cancel()
        reminder = nil
    }

    func windowOpened() {
        guard (snoozedUntil.map { $0 <= Date() } ?? false) || deferredCheck || checkedAt == nil else { return }
        Task { await checkAutomatically(windowOpened: true) }
    }

    private func checkAutomatically(windowOpened: Bool) async {
        guard !busy, !checking else { return }
        if let until = snoozedUntil {
            guard windowOpened, until <= Date() else { return }
            snoozedUntil = nil
            do { try FileManager.default.removeItem(at: snoozeFile) }
            catch { NSLog("Unable to clear desktop update reminder: %@", error.localizedDescription) }
        }
        if windowOpened { deferredCheck = false }
        await check(notify: true)
    }

    private func scheduleReminder() {
        reminder?.cancel()
        guard let until = snoozedUntil, until > Date() else { return }
        reminder = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) }
            catch { return }
            guard let self, self.canNotify() else { return }
            await self.checkAutomatically(windowOpened: true)
        }
    }

    private func remindLater(until: Date) {
        snoozedUntil = until
        scheduleReminder()
        do {
            try prepareDirectory()
            try String(until.timeIntervalSince1970).write(to: snoozeFile, atomically: true, encoding: .utf8)
        } catch { NSLog("Unable to save desktop update reminder: %@", error.localizedDescription) }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func cachedDMG(_ release: ReleaseCheckResult) -> URL? {
        guard release.state == "update_available", let hash = release.sha256 else { return nil }
        return directory.appendingPathComponent("update-\(hash.lowercased()).dmg")
    }

    private func isDownloaded(_ release: ReleaseCheckResult) -> Bool {
        guard let file = cachedDMG(release) else { return false }
        return FileManager.default.fileExists(atPath: file.path)
    }

    func cleanablePackages() throws -> [DesktopStorageFile] {
        guard !busy, !checking, pendingInstall == nil, failure == nil, let result,
              result.state == "up_to_date" || result.state == "update_available",
              FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let parent = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard parent.isDirectory == true, parent.isSymbolicLink == false else { return [] }
        let needed = cachedDMG(result)?.lastPathComponent
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter {
                let name = $0.lastPathComponent
                return name != needed && name.range(of: #"^update-[0-9a-f]{64}\.dmg$"#, options: .regularExpression) != nil
            }
            .compactMap(DesktopStorageFile.regularFile)
    }

    func cleanPackages(confirmed: [DesktopStorageFile]) throws -> DesktopStorageCleanup {
        try DesktopStorageCleanup.remove(confirmed, eligible: cleanablePackages())
    }


    func status() throws -> [String: Any] {
        var value: [String: Any] = ["supported": true, "checking": checking, "canInstall": canInstall,
                                    "downloaded": result.map(isDownloaded) ?? false, "busy": busy]
        if supportsAutoDownload { value["autoDownloadEnabled"] = autoDownloadEnabled }
        value["phase"] = phase
        value["downloadPercent"] = downloadPercent
        value["updateError"] = updateError
        if let result { value["result"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) }
        if let failure { value["error"] = failure.rawValue }
        if let checkedAt { value["checkedAt"] = ISO8601DateFormatter().string(from: checkedAt) }
        return value
    }

    func setAutoDownloadEnabled(_ enabled: Bool) throws {
        guard canInstall, let autoDownloadPreference = DesktopEdition.autoDownloadPreference else { throw DesktopUpdateError(DesktopLanguage.text("当前版本不支持自动预下载。", "This build does not support automatic predownloads.")) }
        UserDefaults.standard.set(enabled, forKey: autoDownloadPreference)
        onChange?()
        if enabled { Task { await downloadIfEnabled() } }
    }

    private func downloadIfEnabled() async {
        guard !Task.isCancelled, autoDownloadEnabled, let result,
              result.state == "update_available", !isDownloaded(result) else { return }
        await perform(install: false)
    }

    func perform(install: Bool) async {
        guard !busy, !checking, let release = result, let file = cachedDMG(release),
              let url = release.downloadURL, let size = release.size, let hash = release.sha256,
              let version = release.latestVersion else { return }
        busy = true
        updateError = nil
        defer {
            downloadID = nil; downloadPercent = nil
            if pendingInstall == nil { busy = false; phase = nil }
            onChange?()
        }
        do {
            guard !install || canInstall else { throw DesktopUpdateError(DesktopLanguage.text("请打开安装包手动更新。", "Open the installer to update manually.")) }
            try prepareDirectory()
            if !isDownloaded(release) {
                let id = UUID()
                downloadID = id; downloadPercent = 0
                phase = "downloading"; onChange?()
                var request = URLRequest(url: url, timeoutInterval: 60)
                request.httpShouldHandleCookies = false
                let temp = try DesktopTemporaryDirectory.resolve().appendingPathComponent("hh-update-" + id.uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                let delegate = UpdateDownload(size: size, destination: temp) { [weak self] percent in
                    Task { @MainActor [weak self] in
                        guard let self, self.downloadID == id, percent > (self.downloadPercent ?? 0) else { return }
                        self.downloadPercent = percent
                        self.onChange?()
                    }
                }
                let response = try await delegate.start(request, configuration: session.configuration)
                downloadID = nil; downloadPercent = nil
                phase = "verifying"; onChange?()
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url?.scheme == "https" else {
                    throw DesktopUpdateError(DesktopLanguage.text("下载地址返回了无效响应。", "The download server returned an invalid response."))
                }
                try await Task.detached { try DesktopUpdateInstaller.verifyDMG(temp, size: size, sha256: hash) }.value
                for old in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    where old.lastPathComponent.hasPrefix("update-") && old.pathExtension == "dmg" && old != file {
                    try FileManager.default.removeItem(at: old)
                }
                try FileManager.default.moveItem(at: temp, to: file)
            }
            guard install else { return }
            guard let onInstallReady else { throw DesktopUpdateError(DesktopLanguage.text("此窗口无法重启 hi harness。", "hi harness cannot restart from this window.")) }
            phase = "preparing"; onChange?()
            let target = Bundle.main.bundleURL.resolvingSymlinksInPath()
            pendingInstall = try await Task.detached {
                do { try DesktopUpdateInstaller.verifyDMG(file, size: size, sha256: hash) }
                catch {
                    try FileManager.default.removeItem(at: file)
                    throw error
                }
                return try DesktopUpdateInstaller.stage(file, version: version, beside: target)
            }.value
            try await onInstallReady()
        } catch {
            cancelInstall(error)
            updateError = DesktopUpdateError.display(error)
            NSLog("Desktop update failed: %@", error.localizedDescription)
        }
    }

    func openDownloaded() {
        guard let result, let file = cachedDMG(result), isDownloaded(result) else { return }
        updateError = NSWorkspace.shared.open(file) ? nil : DesktopLanguage.text("无法打开已下载的安装包。", "Could not open the downloaded installer.")
        onChange?()
    }

    func launchInstaller() throws {
        guard let staged = pendingInstall else { return }
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.environment = try DesktopTemporaryDirectory.sanitizedProcessEnvironment()
        process.arguments = ["--finish-desktop-update", staged.path, String(getpid())] + Array(CommandLine.arguments.dropFirst())
        try process.run()
    }

    func cancelInstall(_ error: Error) {
        guard let staged = pendingInstall else { return }
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
        pendingInstall = nil
        busy = false; phase = nil; updateError = DesktopUpdateError.display(error)
        onChange?()
    }

    private func checker() throws -> DesktopReleaseChecker {
        do { return DesktopReleaseChecker(config: try JSONDecoder().decode(DesktopReleaseConfig.self, from: Data(contentsOf: resources.appendingPathComponent("release-config.json")))) }
        catch { throw ReleaseCheckError.invalidConfiguration }
    }
    @objc func checkManually() {
        Task {
            guard await check() else { return }
            if let failure {
                let alert = NSAlert(); alert.messageText = DesktopLanguage.text("暂时无法检查更新", "Could not check for updates")
                alert.informativeText = failure == .networkFailure ? DesktopLanguage.text("请检查网络连接后重试。", "Check your network connection and try again.") : DesktopLanguage.text("更新信息暂时不可用，请稍后重试。", "Update information is unavailable. Try again later.")
                alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close")); alert.runModal()
            } else if let result { await present(result) }
        }
    }
    @discardableResult func check(notify: Bool = false) async -> Bool {
        guard !checking, !busy else { return false }
        checking = true; onChange?()
        let next: ReleaseCheckResult
        do {
            defer { checking = false; onChange?() }
            do {
                next = try await checker().check(session: session)
                try Task.checkCancellation()
                result = next; failure = nil; checkedAt = Date()
            } catch {
                if Task.isCancelled { return false }
                let code = (error as? ReleaseCheckError) ?? .invalidResponse
                failure = code; checkedAt = Date()
                FileHandle.standardError.write(Data("release_check_failed: \(code.rawValue)\n".utf8))
                return true
            }
        }
        await downloadIfEnabled()
        let downloaded = isDownloaded(next)
        if notify, !Task.isCancelled, snoozedUntil == nil, next.state == "update_available",
           let version = next.latestVersion, !notifiedVersions.contains(version),
           supportsAutoDownload ? (downloaded || !autoDownloadEnabled) : !downloaded {
            if canNotify() {
                deferredCheck = false
                notifiedVersions.insert(version)
                await present(next)
            } else { deferredCheck = true }
        }
        return true
    }

    private func present(_ result: ReleaseCheckResult) async {
        if let showResult { showResult(result); return }
        let alert = NSAlert()
        switch result.state {
        case "manual_install":
            alert.messageText = "hi harness"
            alert.informativeText = DesktopLanguage.text("请使用单独分发的安装文件更新。", "Use the separately distributed installer to update.")
            alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
            alert.runModal()
        case "production_preview":
            alert.messageText = DesktopLanguage.text("hi harness 正式环境验证版本", "hi harness production verification build"); alert.informativeText = DesktopLanguage.text("当前版本为 \(result.currentVersion)。请使用单独分发的安装文件更新。", "Current version: \(result.currentVersion). Use the separately distributed installer to update.")
            alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
            alert.runModal()
        case "test_build":
            alert.messageText = DesktopLanguage.text("hi harness SIT 测试版本", "hi harness SIT test build"); alert.informativeText = DesktopLanguage.text("当前版本为 \(result.currentVersion)。测试包请使用单独分发的安装文件更新。", "Current version: \(result.currentVersion). Use the separately distributed test installer to update.")
            alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
            alert.runModal()
        case "update_available":
            alert.messageText = DesktopLanguage.text("hi harness \(result.latestVersion!) 可更新", "hi harness \(result.latestVersion!) is available")
            let downloaded = isDownloaded(result)
            alert.informativeText = downloaded ? DesktopLanguage.text("已下载安装包。", "The installer has been downloaded.") : DesktopLanguage.text("当前版本为 \(result.currentVersion)。", "Current version: \(result.currentVersion).")
            if let notes = result.notes, !notes.isEmpty { alert.informativeText += "\n\n" + notes }
            let download = !downloaded
            let actionTitle = download
                ? (canInstall ? DesktopLanguage.text("下载并安装", "Download and Install") : DesktopLanguage.text("立即下载", "Download Now"))
                : canInstall
                    ? DesktopLanguage.text("立即更新", "Update Now")
                    : DesktopLanguage.text("打开安装包", "Open Installer")
            let primary = alert.addButton(withTitle: actionTitle)
            primary.keyEquivalent = "\r"
            primary.bezelColor = .systemBlue
            let later = alert.addButton(withTitle: DesktopLanguage.text("稍后", "Later"))
            later.keyEquivalent = "\u{1b}"
            let reminderMenu = UpdateReminderMenu(alert: alert, button: later)
            let choice: NSApplication.ModalResponse
            if let window = NSApp.keyWindow, window.attachedSheet == nil { choice = await alert.beginSheetModal(for: window) }
            else if NSApp.keyWindow?.attachedSheet != nil {
                notifiedVersions.remove(result.latestVersion!)
                deferredCheck = true
                return
            } else { choice = alert.runModal() }
            if choice == .alertSecondButtonReturn, let until = reminderMenu.selectedDate {
                notifiedVersions.remove(result.latestVersion!)
                remindLater(until: until)
            } else if choice == .alertFirstButtonReturn && downloaded && !canInstall {
                openDownloaded()
            } else if choice == .alertFirstButtonReturn {
                Task {
                    await perform(install: canInstall)
                    guard let message = updateError ?? (!canInstall && download && isDownloaded(result) ? DesktopLanguage.text("可以在「设置 → 通用 → 版本」继续安装。", "Continue installation in Settings → General → Version.") : nil) else { return }
                    let completion = NSAlert()
                    completion.messageText = updateError == nil ? DesktopLanguage.text("更新已下载", "Update downloaded") : DesktopLanguage.text("更新未完成", "Update incomplete")
                    completion.informativeText = message
                    completion.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
                    if let window = NSApp.keyWindow, window.attachedSheet == nil {
                        _ = await completion.beginSheetModal(for: window)
                    }
                }
            }
        case "no_release":
            alert.messageText = DesktopLanguage.text("暂无可用发布版本", "No release is available"); alert.informativeText = DesktopLanguage.text("当前版本为 \(result.currentVersion)。", "Current version: \(result.currentVersion).")
            alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
            alert.runModal()
        default:
            alert.messageText = DesktopLanguage.text("hi harness 已是最新版本", "hi harness is up to date"); alert.informativeText = DesktopLanguage.text("当前版本为 \(result.currentVersion)。", "Current version: \(result.currentVersion).")
            alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
            alert.runModal()
        }
    }

    static func commandLine(resources: URL) async -> Int32 {
        do {
            let result = try await DesktopUpdates(resources: resources).checker().check()
            print(String(data: try JSONEncoder().encode(result), encoding: .utf8)!)
            return 0
        } catch {
            let code = (error as? ReleaseCheckError)?.rawValue ?? "invalidResponse"
            print("{\"state\":\"check_failed\",\"reason\":\"\(code)\"}")
            return 1
        }
    }
}

private struct DesktopUpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    static func display(_ error: Error) -> String {
        if error is DesktopTemporaryDirectoryError {
            return DesktopLanguage.text("无法访问系统用户临时目录，请检查系统权限后重试。", "The system user temporary directory is unavailable. Check system permissions and try again.")
        }
        return (error as? Self)?.errorDescription
            ?? DesktopLanguage.text("更新失败，请稍后重试。", "Could not complete the update. Try again later.")
    }
}

private final class UpdateDownload: NSObject, URLSessionDownloadDelegate {
    private let size: Int64
    private let destination: URL
    private let onProgress: @Sendable (Int) -> Void
    private let response = AsyncThrowingStream<URLResponse, Error>.makeStream()
    private var result: Result<URLResponse, Error>?

    init(size: Int64, destination: URL, onProgress: @escaping @Sendable (Int) -> Void) {
        self.size = size
        self.destination = destination
        self.onProgress = onProgress
    }

    func start(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> URLResponse {
        // The download delegate owns the temporary file and byte callbacks.
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: request)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            task.resume()
            var iterator = response.stream.makeAsyncIterator()
            guard let value = try await iterator.next() else { throw CancellationError() }
            return value
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        result = Result {
            guard let response = downloadTask.response else { throw URLError(.badServerResponse) }
            try FileManager.default.moveItem(at: location, to: destination)
            return response
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            response.continuation.finish(throwing: error)
            return
        }
        switch result {
        case .success(let value):
            response.continuation.yield(value)
            response.continuation.finish()
        case .failure(let error):
            response.continuation.finish(throwing: error)
        case nil:
            response.continuation.finish(throwing: URLError(.badServerResponse))
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= size, totalBytesExpectedToWrite <= size else { downloadTask.cancel(); return }
        onProgress(Int(Double(totalBytesWritten) / Double(size) * 100))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme == "https", request.url?.user == nil, request.url?.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum DesktopUpdateInstaller {
    private static let stagingPrefix = ".hh-update-"

    static func verifyDMG(_ file: URL, size: Int64, sha256: String) throws {
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == size else {
            throw DesktopUpdateError(DesktopLanguage.text("安装包大小不匹配，请重新下载。", "The installer size did not match. Download it again."))
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256.lowercased() else {
            throw DesktopUpdateError(DesktopLanguage.text("安装包校验失败，请重新下载。", "Installer verification failed. Download it again."))
        }
    }

    private static func staticCode(_ url: URL) -> SecStaticCode? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static let developerID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    private static func isDeveloperID(_ url: URL) -> Bool {
        guard let code = staticCode(url) else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func team(_ code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func validate(_ candidate: URL, replacing target: URL) throws {
        guard let current = Bundle(url: target), let next = Bundle(url: candidate),
              let identifier = current.bundleIdentifier, next.bundleIdentifier == identifier,
              let installed = ReleaseVersion(bundle: current),
              let replacement = ReleaseVersion(bundle: next), !replacement.isDevelopment,
              replacement > installed,
              let oldCode = staticCode(target), let nextCode = staticCode(candidate),
              let signer = team(oldCode), team(nextCode) == signer,
              isDeveloperID(target), isDeveloperID(candidate),
              SecStaticCodeCheckValidity(nextCode, SecCSFlags(rawValue: kSecCSCheckNestedCode), nil) == errSecSuccess else {
            throw DesktopUpdateError(DesktopLanguage.text("安装包的应用版本或签名与当前 hi harness 不匹配。", "The installer’s app version or signature does not match the current hi harness installation."))
        }
    }

    static func stage(_ dmg: URL, version: String, beside target: URL) throws -> URL {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: target.path),
              !target.path.hasPrefix("/Volumes/") else {
            throw DesktopUpdateError(DesktopLanguage.text("无法替换此位置的 hi harness。请打开已下载的安装包，手动更新。", "hi harness cannot be replaced in this location. Open the downloaded installer to update manually."))
        }
        guard let code = staticCode(target), let signer = team(code),
              signer.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil else {
            throw DesktopUpdateError(DesktopLanguage.text("无法确认当前 hi harness 的签名团队。", "Could not verify the current hi harness signing team."))
        }
        try command("/usr/bin/codesign", ["--verify", "--strict", "-R",
                    "=" + developerID + " and certificate leaf[subject.OU] = \"\(signer)\"", dmg.path],
                    failure: DesktopLanguage.text("安装镜像的签名与当前 hi harness 不匹配。", "The disk image signature does not match the current hi harness installation."))
        let directory = parent.appendingPathComponent(stagingPrefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let mount = directory.appendingPathComponent("image", isDirectory: true)
        let staged = directory.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        do {
            try command("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, dmg.path],
                        failure: DesktopLanguage.text("无法打开安装镜像。", "Could not open the installer disk image."))
            do {
                let apps = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: [.isSymbolicLinkKey])
                    .filter { $0.pathExtension == "app" }
                guard apps.count == 1, let app = apps.first,
                      try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                    throw DesktopUpdateError(DesktopLanguage.text("安装包内没有唯一的 hi harness 应用。", "The installer must contain exactly one hi harness app."))
                }
                try fm.copyItem(at: app, to: staged)
            } catch {
                try? command("/usr/bin/hdiutil", ["detach", mount.path], failure: DesktopLanguage.text("无法卸载安装镜像。", "Could not eject the installer disk image."))
                throw error
            }
            try command("/usr/bin/hdiutil", ["detach", mount.path], failure: DesktopLanguage.text("无法卸载安装镜像。", "Could not eject the installer disk image."))
            guard Bundle(url: staged)?.infoDictionary?["CFBundleShortVersionString"] as? String == version else {
                throw DesktopUpdateError(DesktopLanguage.text("安装包版本与更新清单不匹配。", "The installer version does not match the update manifest."))
            }
            try validate(staged, replacing: target)
            try command("/usr/sbin/spctl", ["--assess", "--type", "execute", staged.path],
                        failure: DesktopLanguage.text("macOS 未通过此安装包的安全检查。", "This installer did not pass the macOS security check."))
            return staged
        } catch {
            // Never remove a staging directory while its disk image may still be mounted.
            if !fm.fileExists(atPath: mount.path) { try? fm.removeItem(at: directory) }
            throw error
        }
    }

    @MainActor static func finish(arguments: [String]) async -> Int32 {
        let target = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard arguments.count >= 2, let pid = Int32(arguments[1]), pid > 1 else { return 1 }
        let staged = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
        let directory = staged.deletingLastPathComponent()
        guard directory.deletingLastPathComponent() == target.deletingLastPathComponent(),
              directory.lastPathComponent.hasPrefix(stagingPrefix),
              staged.lastPathComponent == target.lastPathComponent else { return 1 }
        let launch = NSWorkspace.OpenConfiguration()
        launch.arguments = Array(arguments.dropFirst(2))
        launch.createsNewApplicationInstance = true
        var swapped = false
        do {
            let deadline = ContinuousClock.now + .seconds(30)
            while kill(pid, 0) == 0 {
                guard ContinuousClock.now < deadline else { throw DesktopUpdateError(DesktopLanguage.text("hi harness 未退出，请重新检查更新。", "hi harness did not quit. Check for updates again.")) }
                try await Task.sleep(for: .milliseconds(100))
            }
            try validate(staged, replacing: target)
            try swap(target, staged)
            swapped = true
            _ = try await NSWorkspace.shared.openApplication(at: target, configuration: launch)
            // The helper is still executing the original binary, which now lives in staging.
            try? FileManager.default.removeItem(at: directory)
            return 0
        } catch {
            NSLog("Desktop update installation failed: %@", error.localizedDescription)
            if swapped {
                do { try swap(target, staged) }
                catch {
                    NSLog("Desktop update rollback failed: %@", error.localizedDescription)
                    let alert = NSAlert()
                    alert.messageText = DesktopLanguage.text("无法恢复原来的 hi harness", "Could not restore the previous hi harness installation")
                    alert.informativeText = DesktopLanguage.text("旧版保留在 \(staged.path)。", "The previous version is saved at \(staged.path).")
                    alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
                    alert.runModal()
                    return 1
                }
            }
            try? FileManager.default.removeItem(at: directory)
            let alert = NSAlert()
            alert.messageText = DesktopLanguage.text("未能安装更新", "Could not install the update")
            alert.informativeText = DesktopUpdateError.display(error)
            alert.addButton(withTitle: DesktopLanguage.text("关闭", "Close"))
            alert.runModal()
            if kill(pid, 0) != 0 { _ = try? await NSWorkspace.shared.openApplication(at: target, configuration: launch) }
            return 1
        }
    }

    private static func swap(_ target: URL, _ staged: URL) throws {
        guard renameatx_np(AT_FDCWD, target.path, AT_FDCWD, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            throw DesktopUpdateError(DesktopLanguage.text("无法替换 hi harness，请打开已下载的安装包手动更新。", "Could not replace hi harness. Open the downloaded installer to update manually."))
        }
    }

    private static func command(_ executable: String, _ arguments: [String], failure: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.environment = try DesktopTemporaryDirectory.sanitizedProcessEnvironment()
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DesktopUpdateError(failure) }
    }
}
