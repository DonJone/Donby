import Foundation

/// Machine-bound AES-256-GCM encrypted credential vault for external plugins.
/// Stored at `Application Support/Donby/plugins_credentials.vault` (POSIX `0600`), isolated per `pluginId`,
/// and automatically honoring `DONBY_HOME`.
public final class DonbyPluginVault: @unchecked Sendable {
    public static let shared = DonbyPluginVault()

    private let backend: any ServerCredentialVaultBackend
    private let lock = NSLock()
    private var cache: [String: [String: String]]?

    public init(backend: (any ServerCredentialVaultBackend)? = nil) {
        if let backend {
            self.backend = backend
        } else {
            let url = DonbyStoragePaths.applicationSupportDirectoryURL
                .appendingPathComponent("Donby", isDirectory: true)
                .appendingPathComponent("plugins_credentials.vault")
            self.backend = EncryptedFileVaultBackend(fileURL: url)
        }
    }

    public func values(for pluginId: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()[pluginId] ?? [:]
    }

    public func value(for key: String, pluginId: String) -> String? {
        values(for: pluginId)[key]
    }

    public func setValues(_ values: [String: String], for pluginId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = loadLocked()
        let cleaned = values.filter { !$0.value.isEmpty }
        if cleaned.isEmpty {
            map.removeValue(forKey: pluginId)
        } else {
            map[pluginId] = cleaned
        }
        try persistLocked(map)
        cache = map
    }

    public func removeValues(for pluginId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = loadLocked()
        guard map.removeValue(forKey: pluginId) != nil else { return }
        try persistLocked(map)
        cache = map
    }

    private func loadLocked() -> [String: [String: String]] {
        if let cache { return cache }
        switch backend.readVaultData() {
        case .found(let data):
            if let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
                cache = decoded
                return decoded
            }
            return [:]
        case .notFound:
            cache = [:]
            return [:]
        case .failure:
            return [:]
        }
    }

    private func persistLocked(_ map: [String: [String: String]]) throws {
        let data = try JSONEncoder().encode(map)
        let status = backend.writeVaultData(data)
        guard status == 0 else {
            throw DonbyPluginError.runtimeError("Failed to write plugin credential vault (status \(status)).")
        }
    }
}
