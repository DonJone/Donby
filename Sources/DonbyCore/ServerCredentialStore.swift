import Foundation
import CryptoKit
import IOKit
import Security

public struct ServerCredentialSecret: Codable, Equatable, Sendable {
    public var password: String
    public var accessToken: String

    public init(password: String = "", accessToken: String = "") {
        self.password = password
        self.accessToken = accessToken
    }

    public var isEmpty: Bool {
        password.isEmpty && accessToken.isEmpty
    }
}

public enum VaultReadResult: Equatable, Sendable {
    case found(Data)
    case notFound
    case failure(Int32)
}

public protocol ServerCredentialVaultBackend: AnyObject {
    func readVaultData() -> VaultReadResult
    func writeVaultData(_ data: Data) -> Int32
    func deleteVaultData() -> Int32
}

/// Machine-bound AES-256-GCM encrypted vault stored at `Application Support/Donby/credentials.vault` (POSIX `0600`).
/// Avoids macOS Login Keychain per-update password prompts on ad-hoc signed builds while keeping credentials
/// encrypted at rest and out of plaintext `UserDefaults`, and honors `DONBY_HOME` isolation automatically.
public final class EncryptedFileVaultBackend: ServerCredentialVaultBackend {
    private static let magicHeader = Data("DBV1".utf8)
    private let fileURL: URL
    private let key: SymmetricKey

    public init(fileURL: URL? = nil, machineSalt: String? = nil) {
        self.fileURL = fileURL ?? DonbyStoragePaths.applicationSupportDirectoryURL
            .appendingPathComponent("Donby", isDirectory: true)
            .appendingPathComponent("credentials.vault")
        let hardwareId: String = {
            if let salt = machineSalt?.trimmingCharacters(in: .whitespacesAndNewlines), !salt.isEmpty {
                return salt
            }
            return Self.hardwarePlatformUUID() ?? "donby-fallback-host"
        }()
        let ikm = SymmetricKey(data: Data("com.don.Donby.vault.v1|\(hardwareId)".utf8))
        self.key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("DonbyVaultSalt2026".utf8),
            info: Data("server-credentials-aes256gcm".utf8),
            outputByteCount: 32
        )
    }

    public var vaultFileURL: URL { fileURL }

    public func readVaultData() -> VaultReadResult {
        do {
            let raw = try Data(contentsOf: fileURL)
            guard raw.starts(with: Self.magicHeader) else {
                return .failure(errSecDecode)
            }
            let combined = raw.dropFirst(Self.magicHeader.count)
            let box = try AES.GCM.SealedBox(combined: combined)
            let plaintext = try AES.GCM.open(box, using: key)
            return .found(plaintext)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .notFound
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return .notFound
        } catch is CryptoKitError {
            return .failure(errSecDecode)
        } catch {
            return .failure(errSecIO)
        }
    }

    public func writeVaultData(_ data: Data) -> Int32 {
        do {
            let sealed = try AES.GCM.seal(data, using: key)
            guard let combined = sealed.combined else {
                return errSecInternalError
            }
            var payload = Data(capacity: Self.magicHeader.count + combined.count)
            payload.append(Self.magicHeader)
            payload.append(combined)

            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tempURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)")
            let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                return errSecIO
            }
            var writeSucceeded = false
            defer {
                if !writeSucceeded {
                    Darwin.unlink(tempURL.path)
                }
            }
            let wroteAll = payload.withUnsafeBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return rawBuffer.isEmpty
                }
                var remaining = rawBuffer.count
                var offset = 0
                while remaining > 0 {
                    let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if written == 0 {
                        return false
                    }
                    offset += written
                    remaining -= written
                }
                return true
            }
            guard wroteAll, Darwin.fsync(fd) == 0 else {
                _ = Darwin.close(fd)
                return errSecIO
            }
            guard Darwin.close(fd) == 0 else {
                return errSecIO
            }
            guard Darwin.rename(tempURL.path, fileURL.path) == 0 else {
                return errSecIO
            }
            writeSucceeded = true
            return errSecSuccess
        } catch {
            return errSecIO
        }
    }

    public func deleteVaultData() -> Int32 {
        do {
            try FileManager.default.removeItem(at: fileURL)
            return errSecSuccess
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return errSecSuccess
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return errSecSuccess
        } catch {
            return errSecIO
        }
    }

    private static func hardwarePlatformUUID() -> String? {
        let matching = IOServiceMatching("IOPlatformExpertDevice")
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        for key in ["IOPlatformUUID", "IOPlatformSerialNumber"] {
            if let raw = IORegistryEntryCreateCFProperty(
                service,
                key as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }
}

/// Manages encrypted local persistence for `EmbyServerConfig` secrets (`password` & `accessToken`),
/// with automatic one-time migration from legacy plaintext `UserDefaults` or `v1.4.13–v1.4.15` Keychain entries.
public final class ServerCredentialStore {
    public static let shared = ServerCredentialStore()

    private static let legacyKeychainMigratedFlagKey = "donby.didMigrateOutOfKeychain.v1"
    private let backend: ServerCredentialVaultBackend
    private let allowLegacyKeychainRescue: Bool
    private let lock = NSLock()
    private var vaultReadBlocked: Bool = false
    private var lastPersistedSecrets: [String: ServerCredentialSecret] = [:]
    private var preservedVaultSecrets: [String: ServerCredentialSecret] = [:]

    public init(backend: ServerCredentialVaultBackend? = nil, allowLegacyKeychainRescue: Bool? = nil) {
        self.backend = backend ?? EncryptedFileVaultBackend()
        self.allowLegacyKeychainRescue = allowLegacyKeychainRescue ?? (backend == nil && !DonbyStoragePaths.isIsolatedHome)
    }

    /// Hydrates `password` and `accessToken` from the encrypted local vault.
    /// Returns `needsMigration = true` when servers should be re-persisted to the vault and scrubbed from `UserDefaults`.
    public func hydrate(_ servers: [EmbyServerConfig]) -> (servers: [EmbyServerConfig], needsMigration: Bool) {
        lock.lock()
        defer { lock.unlock() }

        var vault: [String: ServerCredentialSecret] = [:]
        var rescuedFromLegacyKeychain = false

        switch backend.readVaultData() {
        case .found(let data):
            do {
                let decoded = try JSONDecoder().decode([String: ServerCredentialSecret].self, from: data)
                vaultReadBlocked = false
                preservedVaultSecrets = [:]
                vault = decoded
                lastPersistedSecrets = decoded
            } catch {
                vaultReadBlocked = true
                DonbyLogger.shared.log(
                    "解码本地加密凭证库失败，已保留现有存储以防数据丢失",
                    level: .warning,
                    subsystem: "Credentials"
                )
                return (servers, false)
            }
        case .notFound:
            vaultReadBlocked = false
            preservedVaultSecrets = [:]
            lastPersistedSecrets = [:]
            let hasAnyPlaintext = servers.contains { !$0.password.isEmpty || !$0.accessToken.isEmpty }
            if allowLegacyKeychainRescue && !servers.isEmpty && !hasAnyPlaintext,
               let legacySecrets = Self.readLegacyKeychainSecrets(), !legacySecrets.isEmpty {
                vault = legacySecrets
                rescuedFromLegacyKeychain = true
            }
        case .failure(let status):
            vaultReadBlocked = true
            DonbyLogger.shared.log(
                "读取本地加密凭证库失败 (code: \(status))，已保留现有存储以防数据丢失",
                level: .warning,
                subsystem: "Credentials"
            )
            return (servers, false)
        }

        if rescuedFromLegacyKeychain {
            var toPersist: [String: ServerCredentialSecret] = [:]
            for server in servers where server.keepSignedIn {
                if let secret = vault[server.id.uuidString], !secret.isEmpty {
                    toPersist[server.id.uuidString] = secret
                }
            }
            if toPersist.isEmpty {
                Self.finalizeLegacyKeychainMigration()
                rescuedFromLegacyKeychain = false
            } else if let encoded = try? JSONEncoder().encode(toPersist),
                      backend.writeVaultData(encoded) == errSecSuccess {
                lastPersistedSecrets = toPersist
                Self.finalizeLegacyKeychainMigration()
                rescuedFromLegacyKeychain = false
            } else {
                DonbyLogger.shared.log(
                    "写入迁移后的本地加密凭证库失败，已保留旧 Keychain 条目待下次重试",
                    level: .warning,
                    subsystem: "Credentials"
                )
            }
        }

        var needsMigration = rescuedFromLegacyKeychain
        var hydrated = servers
        for idx in hydrated.indices {
            let key = hydrated[idx].id.uuidString
            let hasPlaintext = !hydrated[idx].password.isEmpty || !hydrated[idx].accessToken.isEmpty
            if hasPlaintext {
                needsMigration = true
                if hydrated[idx].keepSignedIn, let saved = vault[key] {
                    if hydrated[idx].password.isEmpty { hydrated[idx].password = saved.password }
                    if hydrated[idx].accessToken.isEmpty { hydrated[idx].accessToken = saved.accessToken }
                }
            } else if hydrated[idx].keepSignedIn, let saved = vault[key] {
                hydrated[idx].password = saved.password
                hydrated[idx].accessToken = saved.accessToken
            }
        }
        return (hydrated, needsMigration)
    }

    /// Persists all server secrets into the encrypted local vault and always returns sanitized copies
    /// (`password`/`accessToken` cleared) for `UserDefaults` so credentials never fall back to plaintext on disk.
    public func persistSecretsAndSanitizeForDefaults(_ servers: [EmbyServerConfig]) -> [EmbyServerConfig] {
        lock.lock()
        defer { lock.unlock() }

        var desired: [String: ServerCredentialSecret] = [:]
        var ephemeralIds: Set<String> = []
        for server in servers {
            let key = server.id.uuidString
            guard server.keepSignedIn else {
                ephemeralIds.insert(key)
                continue
            }
            let secret = ServerCredentialSecret(password: server.password, accessToken: server.accessToken)
            if !secret.isEmpty {
                desired[key] = secret
            }
        }

        if vaultReadBlocked {
            guard !desired.isEmpty else {
                return sanitize(servers)
            }
            switch backend.readVaultData() {
            case .found(let data):
                do {
                    var merged = try JSONDecoder().decode([String: ServerCredentialSecret].self, from: data)
                    vaultReadBlocked = false
                    for id in ephemeralIds { merged.removeValue(forKey: id) }
                    preservedVaultSecrets = [:]
                    for (k, v) in merged where desired[k] == nil {
                        preservedVaultSecrets[k] = v
                    }
                    for (k, v) in desired { merged[k] = v }
                    desired = merged
                    lastPersistedSecrets = [:]
                } catch {
                    DonbyLogger.shared.log(
                        "本地加密凭证库仍无法解码，已阻止写入并拒绝明文回退至 UserDefaults",
                        level: .warning,
                        subsystem: "Credentials"
                    )
                    return sanitize(servers)
                }
            case .notFound:
                vaultReadBlocked = false
                preservedVaultSecrets = [:]
                lastPersistedSecrets = [:]
            case .failure(let status):
                DonbyLogger.shared.log(
                    "本地加密凭证库仍不可读 (code: \(status))，已阻止写入并拒绝明文回退至 UserDefaults",
                    level: .warning,
                    subsystem: "Credentials"
                )
                return sanitize(servers)
            }
        } else if !preservedVaultSecrets.isEmpty {
            for id in ephemeralIds {
                preservedVaultSecrets.removeValue(forKey: id)
            }
            for k in desired.keys {
                preservedVaultSecrets.removeValue(forKey: k)
            }
            for (k, v) in preservedVaultSecrets where desired[k] == nil {
                desired[k] = v
            }
        }

        if desired == lastPersistedSecrets {
            return sanitize(servers)
        }

        let status: Int32
        if desired.isEmpty {
            status = backend.deleteVaultData()
        } else {
            guard let encoded = try? JSONEncoder().encode(desired) else {
                DonbyLogger.shared.log(
                    "编码本地加密凭证库失败，已拒绝明文回退至 UserDefaults",
                    level: .error,
                    subsystem: "Credentials"
                )
                return sanitize(servers)
            }
            status = backend.writeVaultData(encoded)
        }

        guard status == errSecSuccess else {
            DonbyLogger.shared.log(
                "写入本地加密凭证库失败 (code: \(status))，仅保留内存凭证并拒绝明文回退至 UserDefaults",
                level: .error,
                subsystem: "Credentials"
            )
            return sanitize(servers)
        }

        lastPersistedSecrets = desired
        return sanitize(servers)
    }

    private func sanitize(_ servers: [EmbyServerConfig]) -> [EmbyServerConfig] {
        servers.map { item in
            var copy = item
            copy.password = ""
            copy.accessToken = ""
            return copy
        }
    }

    private static let legacyKeychainQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.don.Donby.credentials",
        kSecAttrAccount as String: "server-credentials.v1"
    ]

    /// Reads legacy Keychain credentials without setting the migration flag or deleting the entry.
    /// Marks migration complete immediately only when the legacy item definitely does not exist (`errSecItemNotFound`).
    private static func readLegacyKeychainSecrets() -> [String: ServerCredentialSecret]? {
        guard !UserDefaults.standard.bool(forKey: legacyKeychainMigratedFlagKey) else {
            return nil
        }

        var readQuery = legacyKeychainQuery
        readQuery[kSecReturnData as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &result)
        if status == errSecItemNotFound {
            UserDefaults.standard.set(true, forKey: legacyKeychainMigratedFlagKey)
            return nil
        }
        guard status == errSecSuccess,
              let data = result as? Data,
              let decoded = try? JSONDecoder().decode([String: ServerCredentialSecret].self, from: data) else {
            DonbyLogger.shared.log(
                "读取旧 Keychain 凭证失败 (code: \(status))，保留旧条目待下次重试",
                level: .warning,
                subsystem: "Credentials"
            )
            return nil
        }
        return decoded
    }

    /// Deletes the legacy Keychain entry after the new encrypted vault write has succeeded,
    /// then marks the one-time migration complete.
    private static func finalizeLegacyKeychainMigration() {
        let deleteStatus = SecItemDelete(legacyKeychainQuery as CFDictionary)
        if deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound {
            UserDefaults.standard.set(true, forKey: legacyKeychainMigratedFlagKey)
        } else {
            DonbyLogger.shared.log(
                "删除旧 Keychain 凭证失败 (code: \(deleteStatus))，将在下次启动时重试清理",
                level: .warning,
                subsystem: "Credentials"
            )
        }
    }
}

/// Serializes persistence commits across background tasks and synchronous flushes
/// so stale snapshots can never overwrite newer snapshots in `UserDefaults` or vaults.
public final class PersistenceGenerationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var latestGeneration: UInt64 = 0

    public init() {}

    /// Advances and returns the next monotonically increasing generation token.
    public func nextGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        latestGeneration &+= 1
        return latestGeneration
    }

    /// Returns the most recently allocated generation token.
    public var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return latestGeneration
    }

    /// Atomically checks whether `generation` is still the latest generation and,
    /// if so, executes `write` while holding the gate lock to prevent TOCTOU rollbacks.
    /// Returns `true` when `write` ran, or `false` when skipped as stale.
    @discardableResult
    public func commitIfLatest(_ generation: UInt64, write: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == latestGeneration else { return false }
        write()
        return true
    }
}

/// Encrypted local persistence for the MDBList API key.
/// Reuses `EncryptedFileVaultBackend` (`Application Support/Donby/mdblist.vault`, AES-256-GCM, POSIX `0600`)
/// so the key is never stored in plaintext `UserDefaults`, while honoring `DONBY_HOME` isolation.
public final class MDBListCredentialStore: @unchecked Sendable {
    public static let shared = MDBListCredentialStore()
    public static let legacyUserDefaultsKey = "donby.mdblistAPIKey"

    private struct Payload: Codable, Equatable {
        var apiKey: String
    }

    private let backend: ServerCredentialVaultBackend
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cached: String?

    public init(backend: ServerCredentialVaultBackend? = nil, defaults: UserDefaults = .standard) {
        if let backend {
            self.backend = backend
        } else {
            let vaultURL = DonbyStoragePaths.applicationSupportDirectoryURL
                .appendingPathComponent("Donby", isDirectory: true)
                .appendingPathComponent("mdblist.vault")
            self.backend = EncryptedFileVaultBackend(fileURL: vaultURL)
        }
        self.defaults = defaults
    }

    /// Loads the API key from the encrypted vault.
    /// Migrates a non-empty legacy plaintext `UserDefaults` entry into the vault and removes the plaintext key.
    public func load() -> String {
        lock.lock()
        defer { lock.unlock() }

        let legacyRaw = defaults.string(forKey: Self.legacyUserDefaultsKey) ?? ""
        let legacyTrimmed = legacyRaw.trimmingCharacters(in: .whitespacesAndNewlines)

        if !legacyTrimmed.isEmpty {
            let vaultKey = readVaultKeyLocked()
            if let vaultKey, !vaultKey.isEmpty {
                defaults.removeObject(forKey: Self.legacyUserDefaultsKey)
                cached = vaultKey
                return vaultKey
            }
            if vaultKey == "", writeVaultKeyLocked(legacyTrimmed) {
                defaults.removeObject(forKey: Self.legacyUserDefaultsKey)
                cached = legacyTrimmed
                return legacyTrimmed
            }
            // Vault unreadable or write failed: preserve both files and return legacy value in memory.
            return legacyTrimmed
        }

        if let cached {
            return cached
        }

        guard let vaultKey = readVaultKeyLocked() else {
            // Do not cache read/decode failures as empty so subsequent loads can retry.
            return ""
        }
        if vaultKey.isEmpty && defaults.object(forKey: Self.legacyUserDefaultsKey) != nil {
            defaults.removeObject(forKey: Self.legacyUserDefaultsKey)
        }
        cached = vaultKey
        return vaultKey
    }

    @discardableResult
    public func save(_ apiKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let status = backend.deleteVaultData()
            if status == errSecSuccess {
                defaults.removeObject(forKey: Self.legacyUserDefaultsKey)
                cached = ""
                return true
            }
            return false
        }
        if writeVaultKeyLocked(trimmed) {
            defaults.removeObject(forKey: Self.legacyUserDefaultsKey)
            cached = trimmed
            return true
        }
        return false
    }

    private func readVaultKeyLocked() -> String? {
        switch backend.readVaultData() {
        case .found(let data):
            guard let decoded = try? JSONDecoder().decode(Payload.self, from: data) else {
                DonbyLogger.shared.log(
                    "MDBList 凭证保险库解码失败，保留原文件",
                    level: .warning,
                    subsystem: "Credentials"
                )
                return nil
            }
            return decoded.apiKey
        case .notFound:
            return ""
        case .failure(let status):
            DonbyLogger.shared.log(
                "读取 MDBList 凭证保险库失败 (code: \(status))",
                level: .warning,
                subsystem: "Credentials"
            )
            return nil
        }
    }

    private func writeVaultKeyLocked(_ apiKey: String) -> Bool {
        guard let encoded = try? JSONEncoder().encode(Payload(apiKey: apiKey)) else {
            return false
        }
        let status = backend.writeVaultData(encoded)
        if status != errSecSuccess {
            DonbyLogger.shared.log(
                "写入 MDBList 凭证保险库失败 (code: \(status))",
                level: .error,
                subsystem: "Credentials"
            )
            return false
        }
        return true
    }
}
