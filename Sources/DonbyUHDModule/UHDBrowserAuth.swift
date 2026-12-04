import Foundation
import Security
import DonbyCore

public struct UHDBrowserAuthPendingRequest: Codable, Equatable, Sendable {
    public let state: String
    public let callbackURL: String
    public let customEndpoint: String?
    public let createdAt: Date

    public init(
        state: String,
        callbackURL: String = UHDBrowserAuth.defaultCallbackURL,
        customEndpoint: String? = nil,
        createdAt: Date = Date()
    ) {
        self.state = state
        self.callbackURL = callbackURL
        self.customEndpoint = customEndpoint
        self.createdAt = createdAt
    }
}

public enum UHDBrowserAuthCallbackResult: Equatable, Sendable {
    case code(String)
    case accessDenied
    case error(String)
    case ignored
}

/// Protocol helper for UHDNow browser OAuth-style authorization (`/authorize` + `uhdnow://` callback).
public enum UHDBrowserAuth {
    public static let callbackScheme = "uhdnow"
    public static let defaultCallbackURL = "uhdnow://donby/auth"
    public static let defaultClientName = "Donby"
    public static let pendingStorageKey = "donby.uhd.browserAuth.pending"

    /// Generates >= 16 bytes of CSPRNG data encoded as 32 lowercase hex characters.
    public static func generateState() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        // Fallback only if SecRandomCopyBytes unexpectedly fails
        return (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
            .prefix(32)
            .description
    }

    public static func resolveWebBaseURL(customBaseURL: String?) -> String? {
        let trimmed = customBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return UHDModuleEndpoints.defaultWebBaseURL
        }
        return UHDModuleEndpoints.normalizedBaseURL(trimmed)
    }

    public static func buildAuthorizeURL(
        webBase: String,
        callbackURL: String = defaultCallbackURL,
        state: String,
        clientName: String = defaultClientName
    ) -> URL? {
        let trimmedState = state.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedState.isEmpty else { return nil }
        let trimmedWebBase = webBase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWebBase.isEmpty,
              let normalizedBase = UHDModuleEndpoints.normalizedBaseURL(trimmedWebBase),
              var comps = URLComponents(string: normalizedBase) else { return nil }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = "\(basePath)/authorize"

        var items = [
            URLQueryItem(name: "callback", value: callbackURL),
            URLQueryItem(name: "state", value: trimmedState)
        ]
        let cleanClient = String(clientName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if !cleanClient.isEmpty {
            items.append(URLQueryItem(name: "client", value: cleanClient))
        }
        comps.queryItems = items
        return comps.url
    }

    /// Validates callback scheme/host/path, single `state` match, and extracts either `error` or 8-digit `code`.
    public static func parseCallbackURL(
        _ url: URL,
        pending: UHDBrowserAuthPendingRequest
    ) -> UHDBrowserAuthCallbackResult {
        guard let expected = URLComponents(string: pending.callbackURL),
              let incoming = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .ignored
        }

        let expectedScheme = (expected.scheme ?? "").lowercased()
        let incomingScheme = (incoming.scheme ?? "").lowercased()
        guard !expectedScheme.isEmpty, expectedScheme == "uhdnow", incomingScheme == expectedScheme else {
            return .ignored
        }

        let expectedHost = (expected.host ?? "").lowercased()
        let incomingHost = (incoming.host ?? "").lowercased()
        guard expectedHost == incomingHost, expected.path == incoming.path else {
            return .ignored
        }

        let queryItems = incoming.queryItems ?? []
        let stateValues = queryItems.filter { $0.name == "state" }.compactMap(\.value)
        guard stateValues.count == 1, stateValues[0] == pending.state else {
            return .ignored
        }

        let errorValues = queryItems.filter { $0.name == "error" }.compactMap(\.value).filter { !$0.isEmpty }
        if let firstError = errorValues.first {
            if firstError == "access_denied" {
                return .accessDenied
            }
            return .error(firstError)
        }

        let codeValues = queryItems.filter { $0.name == "code" }.compactMap(\.value)
        guard codeValues.count == 1 else {
            return .ignored
        }
        let rawCode = codeValues[0]
        guard rawCode.count == 8, rawCode.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return .ignored
        }
        return .code(rawCode)
    }

    public static func savePending(_ request: UHDBrowserAuthPendingRequest, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(request) {
            defaults.set(data, forKey: pendingStorageKey)
        }
    }

    public static func loadPending(defaults: UserDefaults = .standard) -> UHDBrowserAuthPendingRequest? {
        guard let data = defaults.data(forKey: pendingStorageKey) else { return nil }
        return try? JSONDecoder().decode(UHDBrowserAuthPendingRequest.self, from: data)
    }

    public static func clearPending(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: pendingStorageKey)
    }
}

/// Determines initial UHDNow extension activation state on startup:
/// fresh installs default OFF, while existing explicit preferences or saved UHDNow servers stay enabled.
public enum UHDModuleActivationPolicy {
    public static let enabledKey = "donby.module.uhd.enabled"
    public static let savedServersKey = "donby.savedServers"

    public static func resolveInitialEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: enabledKey) != nil {
            return defaults.bool(forKey: enabledKey)
        }
        if let data = defaults.data(forKey: savedServersKey),
           let servers = try? JSONDecoder().decode([EmbyServerConfig].self, from: data),
           servers.contains(where: { !$0.isDemoServer && ($0.type == .uhdNative || $0.usesUHDLogo) }) {
            return true
        }
        return false
    }
}
