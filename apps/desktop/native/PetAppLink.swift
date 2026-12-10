import AppKit
import Foundation

enum PetAppLinkSource {
    case directory(String)
    case release(String, String)

    static var registeredScheme: String? {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        return (types?.first?["CFBundleURLSchemes"] as? [String])?.first
    }

    // Chat uses the public URL in both production and development apps.
    static func chatImportURL(_ value: URL, registered scheme: String? = registeredScheme) -> URL? {
        guard let scheme, let source = try? parse(value, scheme: "hiharness"),
              case .directory = source,
              var url = URLComponents(url: value, resolvingAgainstBaseURL: false) else { return nil }
        url.scheme = scheme
        return url.url
    }

    static func parse(_ value: URL, scheme: String? = registeredScheme) throws -> PetAppLinkSource? {
        guard let scheme, value.absoluteString.utf8.count <= 16384,
              var url = URLComponents(url: value, resolvingAgainstBaseURL: false),
              url.scheme?.lowercased() == scheme, url.host == "pets", url.path == "/import",
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else {
            throw BridgeError(code: "invalid_request")
        }
        // URLSearchParams uses form encoding: '+' is a space, '%2B' is a literal plus.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        let items = url.queryItems ?? []
        if items.isEmpty { return nil }
        guard Set(items.map(\.name)).count == items.count else { throw BridgeError(code: "invalid_request") }
        if items.count == 1, items[0].name == "path", let path = items[0].value,
           path.hasPrefix("/"), !path.hasPrefix("//"), path.utf8.count <= 4096,
           !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return .directory(path)
        }
        guard items.count == 2, let pet = items.first(where: { $0.name == "petId" })?.value,
              let release = items.first(where: { $0.name == "releaseId" })?.value,
              UUID(uuidString: pet) != nil, UUID(uuidString: release) != nil else {
            throw BridgeError(code: "invalid_request")
        }
        return .release(pet.lowercased(), release.lowercased())
    }

    // Only the explicit directory and its Pet exchange files are read. No recursive ZIP or links.
    static func archiveDirectory(_ path: String) throws -> Data {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: path, isDirectory: true)
        for directory in [root, root.appendingPathComponent("assets")] {
            guard try manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw BridgeError(code: "invalid_request")
            }
        }
        let assets = try manager.contentsOfDirectory(atPath: root.appendingPathComponent("assets").path)
        guard !assets.isEmpty, assets.count <= 32, assets.allSatisfy({
            $0.range(of: #"^[a-zA-Z0-9_-]+\.(png|svg|gif)$"#, options: .regularExpression) != nil
        }) else { throw BridgeError(code: "invalid_request") }
        let files = ["pet.json"] + assets.sorted().map { "assets/" + $0 }
        var total = 0
        for file in files {
            let attributes = try manager.attributesOfItem(atPath: root.appendingPathComponent(file).path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? Int, size > 0,
                  size <= (file == "pet.json" ? 65536 : PetFileLimits.assetBytes) else {
                throw BridgeError(code: "invalid_request")
            }
            total += size
        }
        guard total <= PetFileLimits.assetBytes + 65536 else { throw BridgeError(code: "too_large") }
        let temporary = try DesktopTemporaryDirectory.resolve().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temporary) }
        let archive = temporary.appendingPathComponent("pet.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = root
        process.environment = try DesktopTemporaryDirectory.sanitizedProcessEnvironment()
        process.arguments = ["-q", "-X", archive.path] + files
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0,
              let size = try manager.attributesOfItem(atPath: archive.path)[.size] as? Int,
              size <= PetFileLimits.archiveBytes else { throw BridgeError(code: "invalid_request") }
        return try Data(contentsOf: archive)
    }
}
