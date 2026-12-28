import Foundation
import Security
import DonbyCore

// MARK: - Non-Secret External Source Config Models

public struct MTVSubsonicAccountConfig: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var serverURL: String
    public var username: String
    public var isEnabled: Bool
    public var useLegacyPlaintextAuth: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        serverURL: String,
        username: String,
        isEnabled: Bool = true,
        useLegacyPlaintextAuth: Bool = false
    ) {
        self.id = id
        self.name = name
        self.serverURL = serverURL
        self.username = username
        self.isEnabled = isEnabled
        self.useLegacyPlaintextAuth = useLegacyPlaintextAuth
    }

    public var sourceId: String {
        "subsonic:\(id.uuidString)"
    }

    public var vaultKey: String {
        sourceId
    }
}

public enum MTVWebDAVAuthMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case none = "none"
    case basic = "basic"
    case bearer = "bearer"

    public var id: String { rawValue }
}

public struct MTVWebDAVAccountConfig: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var baseURL: String
    public var rootPath: String
    public var username: String
    public var authMode: MTVWebDAVAuthMode
    public var isEnabled: Bool
    public var maxScanDepth: Int

    public init(
        id: UUID = UUID(),
        name: String,
        baseURL: String,
        rootPath: String = "/",
        username: String = "",
        authMode: MTVWebDAVAuthMode = .basic,
        isEnabled: Bool = true,
        maxScanDepth: Int = 2
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.rootPath = rootPath.isEmpty ? "/" : rootPath
        self.username = username
        self.authMode = authMode
        self.isEnabled = isEnabled
        self.maxScanDepth = min(max(1, maxScanDepth), 4)
    }

    public var sourceId: String {
        "webdav:\(id.uuidString)"
    }

    public var vaultKey: String {
        sourceId
    }
}

public enum MTVM3USourceFormat: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case auto = "auto"
    case m3u = "m3u"
    case json = "json"
    case strm = "strm"

    public var id: String { rawValue }
}

public struct MTVM3USourceConfig: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var location: String
    public var format: MTVM3USourceFormat
    public var isEnabled: Bool
    public var defaultContentKind: MTVContentKind?

    public init(
        id: UUID = UUID(),
        name: String,
        location: String,
        format: MTVM3USourceFormat = .auto,
        isEnabled: Bool = true,
        defaultContentKind: MTVContentKind? = nil
    ) {
        self.id = id
        self.name = name
        self.location = location
        self.format = format
        self.isEnabled = isEnabled
        self.defaultContentKind = defaultContentKind
    }

    public var sourceId: String {
        "m3u:\(id.uuidString)"
    }

    public var isRemoteURL: Bool {
        let lower = location.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }
}

public struct MTVAppleMusicRouteAConfig: Codable, Equatable, Hashable, Sendable {
    public var isEnabled: Bool
    public var countryCode: String
    public var defaultSearchTerm: String
    public var includeMusicVideos: Bool
    public var includeSongs: Bool
    public var searchLimit: Int

    public init(
        isEnabled: Bool = false,
        countryCode: String = "CN",
        defaultSearchTerm: String = "Live Concert",
        includeMusicVideos: Bool = true,
        includeSongs: Bool = true,
        searchLimit: Int = 25
    ) {
        self.isEnabled = isEnabled
        let trimmedCountry = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.countryCode = trimmedCountry.count == 2 ? trimmedCountry : "US"
        self.defaultSearchTerm = defaultSearchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        self.includeMusicVideos = includeMusicVideos
        self.includeSongs = includeSongs
        self.searchLimit = min(max(1, searchLimit), 100)
    }

    public static let sourceId = "appleMusic:routeA"
}

// MARK: - Encrypted Credential Vault (AES-256-GCM, POSIX 0600)

public struct MTVExternalCredentialSecret: Codable, Equatable, Sendable {
    public var password: String
    public var bearerToken: String
    public var apiToken: String

    public init(
        password: String = "",
        bearerToken: String = "",
        apiToken: String = ""
    ) {
        self.password = password
        self.bearerToken = bearerToken
        self.apiToken = apiToken
    }

    public var isEmpty: Bool {
        password.isEmpty && bearerToken.isEmpty && apiToken.isEmpty
    }
}

/// Encrypted credential vault for external MTV sources (OpenSubsonic / WebDAV).
/// Stores all secrets inside `Application Support/Donby/mtv_credentials.vault` (AES-256-GCM, POSIX `0600`)
/// using `EncryptedFileVaultBackend` so passwords and tokens never touch `UserDefaults` or plaintext JSON.
public final class MTVCredentialVault: @unchecked Sendable {
    public static let shared = MTVCredentialVault()

    public static var defaultVaultURL: URL {
        DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
            .appendingPathComponent("mtv_credentials.vault")
    }

    private struct VaultEnvelope: Codable {
        var version: Int = 1
        var entries: [String: MTVExternalCredentialSecret]
    }

    private let backend: ServerCredentialVaultBackend
    private let lock = NSLock()
    private var cachedEntries: [String: MTVExternalCredentialSecret]?

    public init(fileURL: URL? = nil, machineSalt: String? = nil) {
        let targetURL = fileURL ?? Self.defaultVaultURL
        self.backend = EncryptedFileVaultBackend(fileURL: targetURL, machineSalt: machineSalt)
    }

    public init(backend: ServerCredentialVaultBackend) {
        self.backend = backend
    }

    public func secret(forKey key: String) -> MTVExternalCredentialSecret? {
        lock.lock()
        defer { lock.unlock() }
        guard let entries = loadEntriesLocked() else { return nil }
        return entries[key]
    }

    @discardableResult
    public func setSecret(_ secret: MTVExternalCredentialSecret, forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        var entries = loadEntriesLocked() ?? [:]
        if secret.isEmpty {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = secret
        }
        return persistEntriesLocked(entries)
    }

    @discardableResult
    public func removeSecret(forKey key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        var entries = loadEntriesLocked() ?? [:]
        guard entries.removeValue(forKey: key) != nil else {
            return true
        }
        return persistEntriesLocked(entries)
    }

    @discardableResult
    public func clearAll() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let status = backend.deleteVaultData()
        if status == errSecSuccess {
            cachedEntries = [:]
            return true
        }
        DonbyLogger.shared.log(
            "Failed to delete MTV credential vault (OSStatus=\(status))",
            level: .warning,
            subsystem: "MTV"
        )
        return false
    }

    public func allKeys() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set((loadEntriesLocked() ?? [:]).keys)
    }

    private func loadEntriesLocked() -> [String: MTVExternalCredentialSecret]? {
        if let cachedEntries {
            return cachedEntries
        }
        switch backend.readVaultData() {
        case .found(let data):
            if let envelope = try? JSONDecoder().decode(VaultEnvelope.self, from: data) {
                cachedEntries = envelope.entries
                return envelope.entries
            }
            DonbyLogger.shared.log(
                "MTV credential vault decode failed; preserving file on disk",
                level: .warning,
                subsystem: "MTV"
            )
            return nil
        case .notFound:
            cachedEntries = [:]
            return [:]
        case .failure(let status):
            DonbyLogger.shared.log(
                "MTV credential vault read failed (OSStatus=\(status))",
                level: .warning,
                subsystem: "MTV"
            )
            return nil
        }
    }

    private func persistEntriesLocked(_ entries: [String: MTVExternalCredentialSecret]) -> Bool {
        if entries.isEmpty {
            let status = backend.deleteVaultData()
            if status == errSecSuccess {
                cachedEntries = [:]
                return true
            }
            DonbyLogger.shared.log(
                "MTV credential vault clear failed (OSStatus=\(status))",
                level: .error,
                subsystem: "MTV"
            )
            return false
        }
        let envelope = VaultEnvelope(version: 1, entries: entries)
        guard let encoded = try? JSONEncoder().encode(envelope) else {
            return false
        }
        let status = backend.writeVaultData(encoded)
        if status == errSecSuccess {
            cachedEntries = entries
            return true
        }
        DonbyLogger.shared.log(
            "MTV credential vault write failed (OSStatus=\(status))",
            level: .error,
            subsystem: "MTV"
        )
        return false
    }
}

// MARK: - External Source Config & Secret Coordinator

/// Persists non-secret external MTV source configurations in `UserDefaults` while routing
/// all passwords and tokens strictly through `MTVCredentialVault`.
public final class MTVExternalSourceStore: @unchecked Sendable {
    public static let shared = MTVExternalSourceStore()

    public enum DefaultsKey {
        public static let subsonicAccounts = "donby.mtv.subsonicAccounts.v1"
        public static let webdavAccounts = "donby.mtv.webdavAccounts.v1"
        public static let m3uSources = "donby.mtv.m3uSources.v1"
        public static let appleMusicRouteA = "donby.mtv.appleMusicRouteA.v1"
    }

    private let userDefaults: UserDefaults
    private let vault: MTVCredentialVault
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        vault: MTVCredentialVault = .shared
    ) {
        self.userDefaults = userDefaults
        self.vault = vault
    }

    public convenience init(
        userDefaults: UserDefaults,
        vaultFileURL: URL,
        machineSalt: String? = nil
    ) {
        self.init(
            userDefaults: userDefaults,
            vault: MTVCredentialVault(fileURL: vaultFileURL, machineSalt: machineSalt)
        )
    }

    // MARK: Subsonic

    public func loadSubsonicAccounts() -> [MTVSubsonicAccountConfig] {
        lock.lock()
        defer { lock.unlock() }
        return decodeArray(MTVSubsonicAccountConfig.self, forKey: DefaultsKey.subsonicAccounts)
    }

    public func subsonicAccount(forSourceId sourceId: String) -> MTVSubsonicAccountConfig? {
        loadSubsonicAccounts().first { $0.sourceId == sourceId }
    }

    @discardableResult
    public func saveSubsonicAccount(
        _ config: MTVSubsonicAccountConfig,
        password: String? = nil
    ) -> Bool {
        lock.lock()
        var list = decodeArray(MTVSubsonicAccountConfig.self, forKey: DefaultsKey.subsonicAccounts)
        if let idx = list.firstIndex(where: { $0.id == config.id }) {
            list[idx] = config
        } else {
            list.append(config)
        }
        encodeArray(list, forKey: DefaultsKey.subsonicAccounts)
        lock.unlock()

        if let password {
            let trimmed = password
            if trimmed.isEmpty {
                return vault.removeSecret(forKey: config.vaultKey)
            }
            var secret = vault.secret(forKey: config.vaultKey) ?? MTVExternalCredentialSecret()
            secret.password = trimmed
            return vault.setSecret(secret, forKey: config.vaultKey)
        }
        return true
    }

    @discardableResult
    public func deleteSubsonicAccount(id: UUID) -> Bool {
        let vaultKey = "subsonic:\(id.uuidString)"
        lock.lock()
        var list = decodeArray(MTVSubsonicAccountConfig.self, forKey: DefaultsKey.subsonicAccounts)
        list.removeAll { $0.id == id }
        encodeArray(list, forKey: DefaultsKey.subsonicAccounts)
        lock.unlock()
        return vault.removeSecret(forKey: vaultKey)
    }

    public func subsonicPassword(for id: UUID) -> String? {
        let password = vault.secret(forKey: "subsonic:\(id.uuidString)")?.password
        return (password?.isEmpty == false) ? password : nil
    }

    // MARK: WebDAV

    public func loadWebDAVAccounts() -> [MTVWebDAVAccountConfig] {
        lock.lock()
        defer { lock.unlock() }
        return decodeArray(MTVWebDAVAccountConfig.self, forKey: DefaultsKey.webdavAccounts)
    }

    public func webDAVAccount(forSourceId sourceId: String) -> MTVWebDAVAccountConfig? {
        loadWebDAVAccounts().first { $0.sourceId == sourceId }
    }

    @discardableResult
    public func saveWebDAVAccount(
        _ config: MTVWebDAVAccountConfig,
        password: String? = nil,
        bearerToken: String? = nil
    ) -> Bool {
        lock.lock()
        var list = decodeArray(MTVWebDAVAccountConfig.self, forKey: DefaultsKey.webdavAccounts)
        if let idx = list.firstIndex(where: { $0.id == config.id }) {
            list[idx] = config
        } else {
            list.append(config)
        }
        encodeArray(list, forKey: DefaultsKey.webdavAccounts)
        lock.unlock()

        if password != nil || bearerToken != nil {
            var secret = vault.secret(forKey: config.vaultKey) ?? MTVExternalCredentialSecret()
            if let password {
                secret.password = password
            }
            if let bearerToken {
                secret.bearerToken = bearerToken
            }
            return vault.setSecret(secret, forKey: config.vaultKey)
        }
        return true
    }

    @discardableResult
    public func deleteWebDAVAccount(id: UUID) -> Bool {
        let vaultKey = "webdav:\(id.uuidString)"
        lock.lock()
        var list = decodeArray(MTVWebDAVAccountConfig.self, forKey: DefaultsKey.webdavAccounts)
        list.removeAll { $0.id == id }
        encodeArray(list, forKey: DefaultsKey.webdavAccounts)
        lock.unlock()
        return vault.removeSecret(forKey: vaultKey)
    }

    public func webDAVSecret(for id: UUID) -> MTVExternalCredentialSecret? {
        vault.secret(forKey: "webdav:\(id.uuidString)")
    }

    // MARK: M3U / JSON / STRM

    public func loadM3USources() -> [MTVM3USourceConfig] {
        lock.lock()
        defer { lock.unlock() }
        return decodeArray(MTVM3USourceConfig.self, forKey: DefaultsKey.m3uSources)
    }

    public func m3uSource(forSourceId sourceId: String) -> MTVM3USourceConfig? {
        loadM3USources().first { $0.sourceId == sourceId }
    }

    public func saveM3USource(_ config: MTVM3USourceConfig) {
        lock.lock()
        defer { lock.unlock() }
        var list = decodeArray(MTVM3USourceConfig.self, forKey: DefaultsKey.m3uSources)
        if let idx = list.firstIndex(where: { $0.id == config.id }) {
            list[idx] = config
        } else {
            list.append(config)
        }
        encodeArray(list, forKey: DefaultsKey.m3uSources)
    }

    public func deleteM3USource(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var list = decodeArray(MTVM3USourceConfig.self, forKey: DefaultsKey.m3uSources)
        list.removeAll { $0.id == id }
        encodeArray(list, forKey: DefaultsKey.m3uSources)
    }

    // MARK: Apple Music Route A

    public func loadAppleMusicConfig() -> MTVAppleMusicRouteAConfig {
        lock.lock()
        defer { lock.unlock() }
        guard let data = userDefaults.data(forKey: DefaultsKey.appleMusicRouteA),
              let decoded = try? JSONDecoder().decode(MTVAppleMusicRouteAConfig.self, from: data) else {
            return MTVAppleMusicRouteAConfig()
        }
        return decoded
    }

    public func saveAppleMusicConfig(_ config: MTVAppleMusicRouteAConfig) {
        lock.lock()
        defer { lock.unlock() }
        if let encoded = try? JSONEncoder().encode(config) {
            userDefaults.set(encoded, forKey: DefaultsKey.appleMusicRouteA)
        }
    }

    // MARK: Private Helpers

    private func decodeArray<T: Decodable>(_ type: T.Type, forKey key: String) -> [T] {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([T].self, from: data) else {
            return []
        }
        return decoded
    }

    private func encodeArray<T: Encodable>(_ value: [T], forKey key: String) {
        if let encoded = try? JSONEncoder().encode(value) {
            userDefaults.set(encoded, forKey: key)
        }
    }
}
