import Foundation
import Security

/// Encrypted local persistence for Trakt API credentials (`clientId`, `clientSecret`, OAuth tokens).
/// Reuses `EncryptedFileVaultBackend` (`Application Support/Donby/trakt.vault`, AES-256-GCM, POSIX `0600`)
/// so credentials never touch macOS Login Keychain or plaintext `UserDefaults`, while honoring `DONBY_HOME`.
public final class TraktCredentialStore: @unchecked Sendable {
    public static let shared = TraktCredentialStore()

    private let backend: ServerCredentialVaultBackend
    private let lock = NSLock()
    private var cached: TraktAuthCredentials?

    public init(backend: ServerCredentialVaultBackend? = nil) {
        if let backend {
            self.backend = backend
        } else {
            let vaultURL = DonbyStoragePaths.applicationSupportDirectoryURL
                .appendingPathComponent("Donby", isDirectory: true)
                .appendingPathComponent("trakt.vault")
            self.backend = EncryptedFileVaultBackend(fileURL: vaultURL)
        }
    }

    public func load() -> TraktAuthCredentials {
        lock.lock()
        defer { lock.unlock() }

        if let cached {
            return cached
        }
        switch backend.readVaultData() {
        case .found(let data):
            if let decoded = try? JSONDecoder().decode(TraktAuthCredentials.self, from: data) {
                cached = decoded
                return decoded
            }
            DonbyLogger.shared.log("Trakt 凭证保险库解码失败，保留原文件并返回空配置", level: .warning, subsystem: "Trakt")
            return TraktAuthCredentials()
        case .notFound:
            let empty = TraktAuthCredentials()
            cached = empty
            return empty
        case .failure(let status):
            DonbyLogger.shared.log("读取 Trakt 凭证保险库失败 (OSStatus=\(status))", level: .warning, subsystem: "Trakt")
            return TraktAuthCredentials()
        }
    }

    @discardableResult
    public func save(_ credentials: TraktAuthCredentials) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let encoded = try? JSONEncoder().encode(credentials) else {
            return false
        }
        let status = backend.writeVaultData(encoded)
        if status == errSecSuccess {
            cached = credentials
            return true
        }
        DonbyLogger.shared.log("写入 Trakt 凭证保险库失败 (OSStatus=\(status))", level: .error, subsystem: "Trakt")
        return false
    }

    @discardableResult
    public func clearTokensKeepingAppCredentials() -> TraktAuthCredentials {
        let current = load()
        let next = current.clearedTokens()
        _ = save(next)
        return next
    }

    @discardableResult
    public func clearAll() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let status = backend.deleteVaultData()
        if status == errSecSuccess {
            cached = TraktAuthCredentials()
            return true
        }
        return false
    }
}
