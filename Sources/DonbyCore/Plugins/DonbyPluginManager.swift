import Foundation
import CryptoKit
import Combine

/// Manages installation, URL-based updates, local import, enable/disable state,
/// and per-plugin encrypted config for external `.donbyplugin` packages.
@MainActor
public final class DonbyPluginManager: ObservableObject {
    public static let shared = DonbyPluginManager()

    private static let maxManifestBytes = 512 * 1024
    private static let maxEntryScriptBytes = 4 * 1024 * 1024
    private static let maxIconBytes = 1024 * 1024

    @Published public private(set) var plugins: [DonbyInstalledPlugin] = []
    @Published public private(set) var isBusy: Bool = false

    public let pluginsRootURL: URL
    public let vault: DonbyPluginVault
    private let session: URLSession
    private let fileManager = FileManager.default

    public init(
        pluginsRootURL: URL? = nil,
        vault: DonbyPluginVault? = nil,
        session: URLSession? = nil
    ) {
        self.pluginsRootURL = pluginsRootURL ?? DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
            .appendingPathComponent("Plugins", isDirectory: true)
        self.vault = vault ?? DonbyPluginVault.shared
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: config)
        }
        reloadFromDisk()
    }

    private var registryFileURL: URL {
        pluginsRootURL.appendingPathComponent("registry.json")
    }

    public func pluginDirectoryURL(for id: String) -> URL {
        pluginsRootURL.appendingPathComponent(id, isDirectory: true)
    }

    public func entryScriptURL(for id: String) -> URL? {
        guard let installed = plugins.first(where: { $0.id == id }) else { return nil }
        let url = pluginDirectoryURL(for: id).appendingPathComponent(installed.manifest.entry)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    public func iconURL(for id: String) -> URL? {
        guard let installed = plugins.first(where: { $0.id == id }),
              let icon = installed.manifest.icon, !icon.isEmpty else { return nil }
        let url = pluginDirectoryURL(for: id).appendingPathComponent(icon)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    public func reloadFromDisk() {
        guard let data = try? Data(contentsOf: registryFileURL) else {
            plugins = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([DonbyInstalledPlugin].self, from: data) {
            plugins = decoded.sorted { $0.manifest.name.localizedCaseInsensitiveCompare($1.manifest.name) == .orderedAscending }
        } else {
            plugins = []
        }
    }

    /// Installs or upgrades an external plugin from a remote `manifest.json` URL (or directory base URL).
    @discardableResult
    public func installFromURL(_ rawURL: String) async throws -> DonbyInstalledPlugin {
        let manifestURL = try DonbyPluginURLNormalizer.resolveManifestURL(from: rawURL)
        isBusy = true
        defer { isBusy = false }

        let manifestData = try await downloadBytes(from: manifestURL, maxBytes: Self.maxManifestBytes)
        let manifest = try decodeAndValidateManifest(manifestData)

        let entryURL = try DonbyPluginURLNormalizer.resolveRelativeAssetURL(manifestURL: manifestURL, relativePath: manifest.entry)
        let entryData = try await downloadBytes(from: entryURL, maxBytes: Self.maxEntryScriptBytes)
        try verifyChecksumIfNeeded(entryData, expectedHex: manifest.entrySha256)

        var iconData: Data?
        if let iconPath = manifest.icon, !iconPath.isEmpty,
           let iconURL = try? DonbyPluginURLNormalizer.resolveRelativeAssetURL(manifestURL: manifestURL, relativePath: iconPath) {
            iconData = try? await downloadBytes(from: iconURL, maxBytes: Self.maxIconBytes)
        }

        return try stageAndCommitPlugin(
            manifest: manifest,
            manifestData: manifestData,
            entryData: entryData,
            iconData: iconData,
            sourceURL: manifestURL.absoluteString
        )
    }

    /// Installs a plugin from a local directory containing `manifest.json` (or from `manifest.json` directly).
    @discardableResult
    public func installFromLocalURL(_ url: URL) throws -> DonbyInstalledPlugin {
        let directoryURL: URL
        let manifestFileURL: URL
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw DonbyPluginError.invalidManifest("Path does not exist.")
        }
        if isDir.boolValue {
            directoryURL = url
            manifestFileURL = url.appendingPathComponent("manifest.json")
        } else {
            directoryURL = url.deletingLastPathComponent()
            manifestFileURL = url
        }

        guard let manifestData = try? Data(contentsOf: manifestFileURL), manifestData.count <= Self.maxManifestBytes else {
            throw DonbyPluginError.invalidManifest("Cannot read manifest.json.")
        }
        let manifest = try decodeAndValidateManifest(manifestData)

        let entryFileURL = directoryURL.appendingPathComponent(manifest.entry)
        guard let entryData = try? Data(contentsOf: entryFileURL), entryData.count <= Self.maxEntryScriptBytes else {
            throw DonbyPluginError.invalidManifest("Cannot read entry script '\(manifest.entry)'.")
        }
        try verifyChecksumIfNeeded(entryData, expectedHex: manifest.entrySha256)

        var iconData: Data?
        if let iconPath = manifest.icon, !iconPath.isEmpty {
            let iconFileURL = directoryURL.appendingPathComponent(iconPath)
            if let data = try? Data(contentsOf: iconFileURL), data.count <= Self.maxIconBytes {
                iconData = data
            }
        }

        return try stageAndCommitPlugin(
            manifest: manifest,
            manifestData: manifestData,
            entryData: entryData,
            iconData: iconData,
            sourceURL: nil
        )
    }

    @discardableResult
    public func updatePlugin(id: String) async throws -> DonbyInstalledPlugin {
        guard let existing = plugins.first(where: { $0.id == id }) else {
            throw DonbyPluginError.pluginNotFound(id)
        }
        guard let sourceURL = existing.sourceURL, !sourceURL.isEmpty else {
            throw DonbyPluginError.invalidURL("Local plugin has no remote source URL.")
        }
        return try await installFromURL(sourceURL)
    }

    public func setEnabled(_ enabled: Bool, for id: String) {
        guard let idx = plugins.firstIndex(where: { $0.id == id }) else { return }
        plugins[idx].isEnabled = enabled
        plugins[idx].updatedAt = Date()
        persistRegistry()
    }

    public func uninstall(id: String) throws {
        guard let idx = plugins.firstIndex(where: { $0.id == id }) else {
            throw DonbyPluginError.pluginNotFound(id)
        }
        let dir = pluginDirectoryURL(for: id)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
        try? vault.removeValues(for: id)
        plugins.remove(at: idx)
        persistRegistry()
    }

    public func configValues(for id: String) -> [String: String] {
        vault.values(for: id)
    }

    public func saveConfigValues(_ values: [String: String], for id: String) throws {
        try vault.setValues(values, for: id)
        objectWillChange.send()
    }

    public func makeRuntime(for id: String) throws -> DonbyPluginRuntime {
        guard let installed = plugins.first(where: { $0.id == id }) else {
            throw DonbyPluginError.pluginNotFound(id)
        }
        guard installed.isEnabled else {
            throw DonbyPluginError.pluginDisabled(id)
        }
        guard let scriptURL = entryScriptURL(for: id),
              let source = try? String(contentsOf: scriptURL, encoding: .utf8) else {
            throw DonbyPluginError.runtimeError("Missing entry script for plugin '\(id)'.")
        }
        return DonbyPluginRuntime(
            manifest: installed.manifest,
            scriptSource: source,
            configProvider: { [vault] in vault.values(for: id) },
            urlSession: session
        )
    }

    public func testConnection(id: String) async throws -> String {
        let runtime = try makeRuntime(for: id)
        return try await runtime.testConnection()
    }

    // MARK: - Internal Helpers

    private func decodeAndValidateManifest(_ data: Data) throws -> DonbyPluginManifest {
        let manifest: DonbyPluginManifest
        do {
            manifest = try JSONDecoder().decode(DonbyPluginManifest.self, from: data)
        } catch {
            throw DonbyPluginError.invalidManifest(error.localizedDescription)
        }
        try manifest.validate()
        return manifest
    }

    private func verifyChecksumIfNeeded(_ data: Data, expectedHex: String?) throws {
        guard let rawExpected = expectedHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawExpected.isEmpty else { return }
        let digest = SHA256.hash(data: data)
        let actualHex = digest.map { String(format: "%02x", $0) }.joined()
        guard actualHex == rawExpected else {
            throw DonbyPluginError.checksumMismatch(expected: rawExpected, actual: actualHex)
        }
    }

    private func downloadBytes(from url: URL, maxBytes: Int) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Donby/\(DonbyAppInfo.version)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw DonbyPluginError.networkFailure(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw DonbyPluginError.networkFailure("Invalid HTTP response.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw DonbyPluginError.networkFailure("HTTP \(http.statusCode)")
        }
        guard data.count <= maxBytes else {
            throw DonbyPluginError.networkFailure("Payload exceeds limit (\(maxBytes) bytes).")
        }
        return data
    }

    private func stageAndCommitPlugin(
        manifest: DonbyPluginManifest,
        manifestData: Data,
        entryData: Data,
        iconData: Data?,
        sourceURL: String?
    ) throws -> DonbyInstalledPlugin {
        try fileManager.createDirectory(at: pluginsRootURL, withIntermediateDirectories: true)

        let stagingDir = pluginsRootURL.appendingPathComponent(".staging-\(manifest.id)-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            if fileManager.fileExists(atPath: stagingDir.path) {
                try? fileManager.removeItem(at: stagingDir)
            }
        }

        let stagedManifest = stagingDir.appendingPathComponent("manifest.json")
        try manifestData.write(to: stagedManifest, options: .atomic)

        let stagedEntry = stagingDir.appendingPathComponent(manifest.entry)
        try fileManager.createDirectory(at: stagedEntry.deletingLastPathComponent(), withIntermediateDirectories: true)
        try entryData.write(to: stagedEntry, options: .atomic)

        if let iconData, let iconPath = manifest.icon, !iconPath.isEmpty {
            let stagedIcon = stagingDir.appendingPathComponent(iconPath)
            try fileManager.createDirectory(at: stagedIcon.deletingLastPathComponent(), withIntermediateDirectories: true)
            try iconData.write(to: stagedIcon, options: .atomic)
        }

        let finalDir = pluginDirectoryURL(for: manifest.id)
        if fileManager.fileExists(atPath: finalDir.path) {
            try fileManager.removeItem(at: finalDir)
        }
        try fileManager.moveItem(at: stagingDir, to: finalDir)

        let now = Date()
        let existing = plugins.first(where: { $0.id == manifest.id })
        let record = DonbyInstalledPlugin(
            manifest: manifest,
            sourceURL: sourceURL ?? existing?.sourceURL,
            isEnabled: existing?.isEnabled ?? true,
            installedAt: existing?.installedAt ?? now,
            updatedAt: now
        )
        if let idx = plugins.firstIndex(where: { $0.id == manifest.id }) {
            plugins[idx] = record
        } else {
            plugins.append(record)
        }
        plugins.sort { $0.manifest.name.localizedCaseInsensitiveCompare($1.manifest.name) == .orderedAscending }
        persistRegistry()
        return record
    }

    private func persistRegistry() {
        do {
            try fileManager.createDirectory(at: pluginsRootURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(plugins)
            try data.write(to: registryFileURL, options: .atomic)
        } catch {
            DonbyLogger.shared.log("Failed to persist plugin registry: \(error.localizedDescription)", level: .error, subsystem: "Plugin")
        }
    }
}
