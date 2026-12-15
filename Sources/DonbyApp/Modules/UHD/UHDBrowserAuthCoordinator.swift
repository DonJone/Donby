#if canImport(DonbyUHDModule)
import Foundation
import AppKit
import AuthenticationServices
import DonbyCore
import DonbyUHDModule

private final class WebAuthPresentationContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            NSApp.keyWindow
                ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible })
                ?? ASPresentationAnchor()
        }
    }
}

@MainActor
final class UHDBrowserAuthCoordinator {
    static let shared = UHDBrowserAuthCoordinator()

    private var activePending: UHDBrowserAuthPendingRequest?
    private var statusHandler: (@MainActor (DonbyBrowserAuthEvent) -> Void)?
    private var activeSession: ASWebAuthenticationSession?
    private var presentationContextProvider: WebAuthPresentationContextProvider?
    private var isExchanging = false

    private init() {}

    func startAuthorization(
        customEndpoint: String?,
        webBaseOverride: String? = nil,
        onStatus: @escaping @MainActor (DonbyBrowserAuthEvent) -> Void
    ) -> Bool {
        if activeSession != nil {
            cancelAuthorization()
        }

        let trimmedEndpoint = customEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedApiBase: String?
        if trimmedEndpoint.isEmpty {
            normalizedApiBase = nil
        } else if let valid = UHDModuleEndpoints.normalizedBaseURL(trimmedEndpoint) {
            normalizedApiBase = valid
        } else {
            onStatus(.failed(L10n.t("uhd.auth.error.invalid_custom_server", "自定义服务器地址无效，请检查格式")))
            return false
        }

        let trimmedWeb = webBaseOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let webBaseInput: String? = !trimmedWeb.isEmpty ? trimmedWeb : normalizedApiBase
        guard let webBase = UHDBrowserAuth.resolveWebBaseURL(customBaseURL: webBaseInput) else {
            onStatus(.failed(L10n.t("uhd.auth.error.invalid_web_auth_url", "网页授权地址无效，请检查格式")))
            return false
        }
        let state = UHDBrowserAuth.generateState()
        guard let authorizeURL = UHDBrowserAuth.buildAuthorizeURL(webBase: webBase, state: state) else {
            onStatus(.failed(L10n.t("uhd.auth.error.cannot_build_url", "无法构建浏览器授权地址")))
            return false
        }

        let pending = UHDBrowserAuthPendingRequest(
            state: state,
            callbackURL: UHDBrowserAuth.defaultCallbackURL,
            customEndpoint: normalizedApiBase
        )
        activePending = pending
        isExchanging = false
        statusHandler = onStatus
        UHDBrowserAuth.savePending(pending)

        let contextProvider = WebAuthPresentationContextProvider()
        let session = ASWebAuthenticationSession(
            url: authorizeURL,
            callbackURLScheme: UHDBrowserAuth.callbackScheme
        ) { [weak self] callbackURL, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeSession = nil
                self.presentationContextProvider = nil

                if let callbackURL {
                    if let appState = AppState.sharedInstance {
                        _ = self.processCallbackURL(callbackURL, appState: appState)
                    } else {
                        let handler = self.statusHandler
                        self.clearPendingState()
                        handler?(.failed(L10n.t("uhd.auth.error.app_not_ready", "应用状态尚未就绪，请重试")))
                    }
                    return
                }

                let handler = self.statusHandler
                self.clearPendingState()
                if let authError = error as? ASWebAuthenticationSessionError,
                   authError.code == .canceledLogin {
                    handler?(.cancelled)
                } else if let nsErr = error as NSError?,
                          nsErr.domain == ASWebAuthenticationSessionError.errorDomain,
                          nsErr.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                    handler?(.cancelled)
                } else if let error {
                    handler?(.failed(error.localizedDescription))
                } else {
                    handler?(.cancelled)
                }
            }
        }
        session.presentationContextProvider = contextProvider
        session.prefersEphemeralWebBrowserSession = false

        self.presentationContextProvider = contextProvider
        self.activeSession = session

        guard session.start() else {
            self.activeSession = nil
            self.presentationContextProvider = nil
            clearPendingState()
            onStatus(.failed(L10n.t("uhd.auth.error.cannot_start_session", "无法启动系统授权会话，请改用 8 位登录码")))
            return false
        }
        onStatus(.waiting)
        return true
    }

    func cancelAuthorization() {
        let handler = statusHandler
        let session = activeSession
        activeSession = nil
        presentationContextProvider = nil
        activePending = nil
        isExchanging = false
        statusHandler = nil
        UHDBrowserAuth.clearPending()
        session?.cancel()
        handler?(.cancelled)
    }

    func handleIncomingURL(_ url: URL, appState: AppState) -> Bool {
        processCallbackURL(url, appState: appState)
    }

    private func processCallbackURL(_ url: URL, appState: AppState) -> Bool {
        guard url.scheme?.lowercased() == UHDBrowserAuth.callbackScheme else { return false }
        guard !isExchanging else { return true }
        guard let pending = activePending ?? UHDBrowserAuth.loadPending() else {
            return true
        }

        let result = UHDBrowserAuth.parseCallbackURL(url, pending: pending)
        switch result {
        case .ignored:
            return true
        case .accessDenied:
            let handler = statusHandler
            clearPendingState()
            handler?(.failed(L10n.t("uhd.auth.error.cancelled", "已在浏览器中取消授权登录")))
            return true
        case .error(let err):
            let handler = statusHandler
            clearPendingState()
            handler?(.failed(L10n.f("uhd.auth.error.browser_failed", "浏览器授权失败：%@", String(describing: err))))
            return true
        case .code(let code):
            let handler = statusHandler
            clearPendingState()
            isExchanging = true
            if !UHDModuleManager.shared.isEnabled {
                UHDModuleManager.shared.isEnabled = true
            }
            handler?(.exchanging)

            let draft = EmbyServerConfig(
                name: "UHDNow",
                type: .uhdNative,
                host: "",
                port: 443,
                isHttps: true,
                username: "",
                password: "",
                iconURL: "uhd",
                keepSignedIn: true
            )
            Task { @MainActor [weak self] in
                defer { self?.isExchanging = false }
                do {
                    try await appState.connectAndSaveServer(
                        draft,
                        uhdLoginCode: code,
                        customEndpointOverride: pending.customEndpoint
                    )
                    handler?(.succeeded)
                } catch {
                    handler?(.failed(error.localizedDescription))
                }
            }
            return true
        }
    }

    private func clearPendingState() {
        activePending = nil
        statusHandler = nil
        UHDBrowserAuth.clearPending()
    }
}

extension UHDAppExtensionPlugin {
    public func setExtensionEnabled(_ enabled: Bool) {
        UHDModuleManager.shared.isEnabled = enabled
    }

    public func startBrowserAuthorization(
        customEndpoint: String?,
        webBaseOverride: String? = nil,
        onStatus: @escaping @MainActor (DonbyBrowserAuthEvent) -> Void
    ) -> Bool {
        UHDBrowserAuthCoordinator.shared.startAuthorization(
            customEndpoint: customEndpoint,
            webBaseOverride: webBaseOverride,
            onStatus: onStatus
        )
    }

    public func cancelBrowserAuthorization() {
        UHDBrowserAuthCoordinator.shared.cancelAuthorization()
    }

    public func handleIncomingExtensionURL(_ url: URL, appState: AppState) -> Bool {
        UHDBrowserAuthCoordinator.shared.handleIncomingURL(url, appState: appState)
    }
}
#endif
