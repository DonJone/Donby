import Foundation
import Security

/// Encrypted local persistence for Trakt API credentials (`clientId`, `clientSecret`, OAuth tokens).
/// Reuses `EncryptedFileVaultBackend` (`Application Support/Donby/trakt.vault`, AES-256-GCM, POSIX `0600`)
/// so credentials never touch macOS Login Keychain or plaintext `UserDefaults`, while honoring `DONBY_HOME`.
public final class TraktCredentialStore: @unchecked Sendable {
    public static let shared = TraktCredentialStore()

    private enum CacheState {
        case unloaded
        case empty
        case loaded(TraktAuthCredentials)
    }

    private let backend: ServerCredentialVaultBackend
    private let lock = NSLock()
    private var cacheState: CacheState = .unloaded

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

    /// Fine-grained load outcome that lets callers distinguish "truly logged out" (.empty)
    /// from "transient read/decode failure" (.failure) so a decode hiccup never masquerades
    /// as a disconnect and triggers a spurious re-auth (which would mint an extra Trakt
    /// "Connected App" slot on re-login).
    public enum TraktCredentialLoadResult: Equatable, Sendable {
        case loaded(TraktAuthCredentials)
        case empty
        case failure(String)
    }

    public func loadResult() -> TraktCredentialLoadResult {
        lock.lock()
        defer { lock.unlock() }
        return loadResultLocked()
    }

    private func loadResultLocked() -> TraktCredentialLoadResult {
        switch cacheState {
        case .loaded(let cached):
            return .loaded(cached)
        case .empty:
            return .empty
        case .unloaded:
            break
        }
        switch backend.readVaultData() {
        case .found(let data):
            if let decoded = try? JSONDecoder().decode(TraktAuthCredentials.self, from: data) {
                cacheState = .loaded(decoded)
                return .loaded(decoded)
            }
            DonbyLogger.shared.log("Trakt 凭证保险库解码失败，保留原文件，本次读取视为瞬时失败", level: .warning, subsystem: "Trakt")
            return .failure("decode_failed")
        case .notFound:
            cacheState = .empty
            return .empty
        case .failure(let status):
            DonbyLogger.shared.log("读取 Trakt 凭证保险库失败 (OSStatus=\(status))", level: .warning, subsystem: "Trakt")
            return .failure("read_failed_\(status)")
        }
    }

    /// Backward-compatible accessor. On a transient failure this returns the last known-good
    /// in-memory `cacheState` value rather than a fresh empty credentials struct, so it never
    /// clobbers a valid connected state with an empty one.
    public func load() -> TraktAuthCredentials {
        lock.lock()
        defer { lock.unlock() }
        switch loadResultLocked() {
        case .loaded(let creds):
            return creds
        case .empty:
            return TraktAuthCredentials()
        case .failure:
            if case .loaded(let cached) = cacheState {
                return cached
            }
            return TraktAuthCredentials()
        }
    }

    @discardableResult
    public func save(_ credentials: TraktAuthCredentials) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return saveLocked(credentials)
    }

    private func saveLocked(_ credentials: TraktAuthCredentials) -> Bool {
        guard let encoded = try? JSONEncoder().encode(credentials) else {
            return false
        }
        let status = backend.writeVaultData(encoded)
        if status == errSecSuccess {
            cacheState = .loaded(credentials)
            return true
        }
        DonbyLogger.shared.log("写入 Trakt 凭证保险库失败 (OSStatus=\(status))", level: .error, subsystem: "Trakt")
        return false
    }

    @discardableResult
    public func clearTokensKeepingAppCredentials() -> TraktAuthCredentials {
        lock.lock()
        defer { lock.unlock() }

        switch loadResultLocked() {
        case .loaded(let current):
            let next = current.clearedTokens()
            if saveLocked(next) {
                return next
            }
            return current
        case .empty:
            return TraktAuthCredentials()
        case .failure:
            DonbyLogger.shared.log("读取 Trakt 凭证保险库失败，已中止清除令牌操作以防止覆盖现有保险库", level: .warning, subsystem: "Trakt")
            if case .loaded(let cached) = cacheState {
                return cached
            }
            return TraktAuthCredentials()
        }
    }

    @discardableResult
    public func clearAll() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let status = backend.deleteVaultData()
        if status == errSecSuccess {
            cacheState = .empty
            return true
        }
        return false
    }
}
