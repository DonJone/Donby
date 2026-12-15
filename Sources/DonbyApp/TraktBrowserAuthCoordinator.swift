import Foundation
import AppKit
import AuthenticationServices
import CryptoKit
import Security
import DonbyCore

public struct TraktBrowserAuthResult: Equatable, Sendable {
    public let code: String
    public let codeVerifier: String

    public init(code: String, codeVerifier: String) {
        self.code = code
        self.codeVerifier = codeVerifier
    }
}

public enum TraktBrowserAuthError: LocalizedError, Equatable, Sendable {
    case invalidProxyURL
    case canceled
    case accessDenied
    case stateMismatch
    case missingAuthorizationCode
    case providerError(String)
    case sessionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyURL:
            return L10n.t("trakt.auth.text.001", "Trakt 登录代理地址无效")
        case .canceled:
            return L10n.t("trakt.auth.text.002", "已取消 Trakt 登录")
        case .accessDenied:
            return L10n.t("trakt.auth.text.003", "已在 Trakt 页面拒绝授权")
        case .stateMismatch:
            return L10n.t("trakt.auth.text.004", "授权回调校验失败（state 不匹配），请重试")
        case .missingAuthorizationCode:
            return L10n.t("trakt.auth.text.005", "未收到 Trakt 授权码，请重试")
        case .providerError(let message):
            return L10n.f("trakt.auth.text.006", "Trakt 授权失败：%@", "\(message)")
        case .sessionFailed(let message):
            return L10n.f("trakt.auth.text.007", "无法启动浏览器授权：%@", "\(message)")
        }
    }
}

/// Runs one-click Trakt OAuth via `ASWebAuthenticationSession` against the thin OAuth proxy,
/// intercepting `donby://trakt/callback?code=...&state=...` with cryptographic CSRF state verification.
@MainActor
public final class TraktBrowserAuthCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?
    private var activeContinuation: CheckedContinuation<TraktBrowserAuthResult, Error>?
    private var pendingState: String?
    private var pendingCodeVerifier: String?

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
    }

    public func startAuthorization(proxyBaseURL: URL) async throws -> TraktBrowserAuthResult {
        cancel()

        let state = Self.generateRandomBase64URL(byteCount: 32)
        let codeVerifier = Self.generateRandomBase64URL(byteCount: 48)
        let codeChallenge = Self.makePKCEChallenge(for: codeVerifier)
        guard var comps = URLComponents(
            url: proxyBaseURL.appendingPathComponent("oauth/start"),
            resolvingAgainstBaseURL: false
        ) else {
            throw TraktBrowserAuthError.invalidProxyURL
        }
        comps.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let startURL = comps.url else {
            throw TraktBrowserAuthError.invalidProxyURL
        }

        pendingState = state
        pendingCodeVerifier = codeVerifier

        return try await withCheckedThrowingContinuation { continuation in
            self.activeContinuation = continuation
            let session = ASWebAuthenticationSession(
                url: startURL,
                callbackURLScheme: TraktOAuthDefaults.callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.finishSession(callbackURL: callbackURL, error: error)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session

            if !session.start() {
                self.complete(with: .failure(TraktBrowserAuthError.sessionFailed(L10n.t("trakt.auth.text.008", "系统未能拉起浏览器登录窗口"))))
            }
        }
    }

    /// Fallback handler when macOS delivers `donby://trakt/callback?...` through `onOpenURL`.
    @discardableResult
    public func handleExternalCallbackURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == TraktOAuthDefaults.callbackScheme,
              url.host?.lowercased() == TraktOAuthDefaults.callbackHost else {
            return false
        }
        guard activeContinuation != nil else { return false }
        finishSession(callbackURL: url, error: nil)
        return true
    }

    public func cancel() {
        activeSession?.cancel()
        activeSession = nil
        pendingState = nil
        pendingCodeVerifier = nil
        if let continuation = activeContinuation {
            activeContinuation = nil
            continuation.resume(throwing: TraktBrowserAuthError.canceled)
        }
    }

    private func finishSession(callbackURL: URL?, error: Error?) {
        if let error {
            if let authErr = error as? ASWebAuthenticationSessionError,
               authErr.code == .canceledLogin {
                complete(with: .failure(TraktBrowserAuthError.canceled))
                return
            }
            let nsErr = error as NSError
            if nsErr.domain == ASWebAuthenticationSessionError.errorDomain,
               nsErr.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                complete(with: .failure(TraktBrowserAuthError.canceled))
                return
            }
            complete(with: .failure(TraktBrowserAuthError.sessionFailed(error.localizedDescription)))
            return
        }

        guard let callbackURL else {
            complete(with: .failure(TraktBrowserAuthError.missingAuthorizationCode))
            return
        }

        let expectedState = pendingState ?? ""
        let verifier = pendingCodeVerifier ?? ""
        do {
            let code = try Self.extractAuthorizationCode(from: callbackURL, expectedState: expectedState)
            complete(with: .success(TraktBrowserAuthResult(code: code, codeVerifier: verifier)))
        } catch {
            complete(with: .failure(error))
        }
    }

    private func complete(with result: Result<TraktBrowserAuthResult, Error>) {
        activeSession?.cancel()
        activeSession = nil
        pendingState = nil
        pendingCodeVerifier = nil
        guard let continuation = activeContinuation else { return }
        activeContinuation = nil
        continuation.resume(with: result)
    }

    public static func extractAuthorizationCode(from url: URL, expectedState: String) throws -> String {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw TraktBrowserAuthError.missingAuthorizationCode
        }
        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let errorCode = value("error"), !errorCode.isEmpty {
            if errorCode == "access_denied" {
                throw TraktBrowserAuthError.accessDenied
            }
            let desc = value("error_description")
            throw TraktBrowserAuthError.providerError(desc?.isEmpty == false ? desc! : errorCode)
        }

        let returnedState = value("state") ?? ""
        guard !expectedState.isEmpty && returnedState == expectedState else {
            throw TraktBrowserAuthError.stateMismatch
        }

        guard let code = value("code"), !code.isEmpty else {
            throw TraktBrowserAuthError.missingAuthorizationCode
        }
        return code
    }

    public static func makePKCEChallenge(for codeVerifier: String) -> String {
        let digest = SHA256.hash(data: Data(codeVerifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func generateRandomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(32, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }
}
