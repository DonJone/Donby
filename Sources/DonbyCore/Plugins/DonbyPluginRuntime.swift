@preconcurrency import Dispatch
import Foundation
import JavaScriptCore

public struct DonbyPluginMediaItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var type: String
    public var overview: String?
    public var year: Int?
    public var imageURL: String?
    public var backdropURL: String?
    public var rating: Double?

    public init(
        id: String,
        name: String,
        type: String = "Movie",
        overview: String? = nil,
        year: Int? = nil,
        imageURL: String? = nil,
        backdropURL: String? = nil,
        rating: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.overview = overview
        self.year = year
        self.imageURL = imageURL
        self.backdropURL = backdropURL
        self.rating = rating
    }
}

public struct DonbyPluginStreamResult: Codable, Equatable, Sendable {
    public var url: String
    public var headers: [String: String]
    public var title: String?

    public init(url: String, headers: [String: String] = [:], title: String? = nil) {
        self.url = url
        self.headers = headers
        self.title = title
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decode(String.self, forKey: .url)
        self.headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
    }
}

/// Sandboxed `JavaScriptCore` runtime for executing external Donby plugins (`apiVersion: 1`).
/// Zero direct filesystem, shell, or process access; all network I/O passes through `donby.http.fetch`
/// with strict `manifest.permissions.hosts` enforcement.
public final class DonbyPluginRuntime: @unchecked Sendable {
    private static let maxHTTPResponseBytes = 8 * 1024 * 1024

    public let manifest: DonbyPluginManifest
    private let scriptSource: String
    private let configProvider: @Sendable () -> [String: String]
    private let urlSession: URLSession

    public init(
        manifest: DonbyPluginManifest,
        scriptSource: String,
        configProvider: @escaping @Sendable () -> [String: String],
        urlSession: URLSession? = nil
    ) {
        self.manifest = manifest
        self.scriptSource = scriptSource
        self.configProvider = configProvider
        if let urlSession {
            self.urlSession = urlSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            self.urlSession = URLSession(configuration: config)
        }
    }

    public func testConnection(timeoutSeconds: Double = 15) async throws -> String {
        let raw = try await invoke(method: "testConnection", arguments: [], allowMissingMethod: true, timeoutSeconds: timeoutSeconds)
        if raw == nil {
            return L10n.f("plugins.test.loaded_ok", "插件加载正常（%@ v%@）", manifest.name, manifest.version)
        }
        if let dict = raw as? [String: Any] {
            let ok = (dict["ok"] as? Bool) ?? true
            let message = (dict["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if ok {
                return (message?.isEmpty == false ? message! : L10n.t("plugins.test.success", "连接正常"))
            }
            throw DonbyPluginError.runtimeError(message?.isEmpty == false ? message! : "Plugin reported connection failure.")
        }
        if let str = raw as? String, !str.isEmpty {
            return str
        }
        return L10n.t("plugins.test.success", "连接正常")
    }

    public func listLibraries(timeoutSeconds: Double = 15) async throws -> [DonbyPluginMediaItem] {
        let raw = try await invoke(method: "listLibraries", arguments: [], allowMissingMethod: false, timeoutSeconds: timeoutSeconds)
        return try decodeJSONValue(raw, as: [DonbyPluginMediaItem].self)
    }

    public func search(query: String, limit: Int = 30, timeoutSeconds: Double = 15) async throws -> [DonbyPluginMediaItem] {
        let raw = try await invoke(method: "search", arguments: [query, limit], allowMissingMethod: false, timeoutSeconds: timeoutSeconds)
        return try decodeJSONValue(raw, as: [DonbyPluginMediaItem].self)
    }

    public func resolveStream(itemId: String, sourceId: String? = nil, timeoutSeconds: Double = 15) async throws -> DonbyPluginStreamResult {
        let args: [Any] = sourceId.map { [itemId, $0] } ?? [itemId]
        let raw = try await invoke(method: "resolveStream", arguments: args, allowMissingMethod: false, timeoutSeconds: timeoutSeconds)
        let result = try decodeJSONValue(raw, as: DonbyPluginStreamResult.self)
        guard let url = URL(string: result.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw DonbyPluginError.runtimeError("resolveStream returned an invalid stream URL.")
        }
        return result
    }

    public func invoke(
        method: String,
        arguments: [Any] = [],
        allowMissingMethod: Bool = false,
        timeoutSeconds: Double = 15
    ) async throws -> Any? {
        let clampedTimeout = max(1.0, min(timeoutSeconds, 30.0))
        return try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "com.don.Donby.plugin.\(manifest.id)", qos: .userInitiated)
            let stateLock = NSLock()
            var didResume = false

            let finish: (Result<Any?, Error>) -> Void = { result in
                stateLock.lock()
                defer { stateLock.unlock() }
                guard !didResume else { return }
                didResume = true
                continuation.resume(with: result)
            }

            let timeoutItem = DispatchWorkItem {
                finish(.failure(DonbyPluginError.executionTimeout(clampedTimeout)))
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + clampedTimeout, execute: timeoutItem)

            queue.async {
                defer { timeoutItem.cancel() }
                do {
                    let result = try self.executeSync(
                        method: method,
                        arguments: arguments,
                        allowMissingMethod: allowMissingMethod,
                        defaultHTTPTimeout: clampedTimeout
                    )
                    finish(.success(result))
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }

    // MARK: - Sandboxed JSContext Execution

    private func executeSync(
        method: String,
        arguments: [Any],
        allowMissingMethod: Bool,
        defaultHTTPTimeout: Double
    ) throws -> Any? {
        guard let vm = JSVirtualMachine(), let context = JSContext(virtualMachine: vm) else {
            throw DonbyPluginError.runtimeError("Failed to initialize JavaScriptCore context.")
        }

        var capturedException: String?
        context.exceptionHandler = { _, exception in
            capturedException = exception?.toString() ?? "Unknown JavaScript exception."
        }

        installHostBridge(in: context, defaultHTTPTimeout: defaultHTTPTimeout)

        // Wrap script in CommonJS-compatible module scope
        context.evaluateScript("var module = { exports: {} }; var exports = module.exports;")
        context.evaluateScript(scriptSource, withSourceURL: URL(string: "donby-plugin://\(manifest.id)/\(manifest.entry)"))
        if let err = capturedException {
            throw DonbyPluginError.runtimeError(err)
        }

        guard let targetFn = resolveExportedFunction(named: method, in: context) else {
            if allowMissingMethod {
                return nil
            }
            throw DonbyPluginError.runtimeError("Plugin does not export method '\(method)'.")
        }

        let jsReturn = targetFn.call(withArguments: arguments)
        if let err = capturedException {
            throw DonbyPluginError.runtimeError(err)
        }
        guard let jsReturn, !jsReturn.isUndefined, !jsReturn.isNull else {
            return nil
        }
        return jsReturn.toObject()
    }

    private func resolveExportedFunction(named name: String, in context: JSContext) -> JSValue? {
        if let moduleExports = context.objectForKeyedSubscript("module")?.objectForKeyedSubscript("exports"),
           !moduleExports.isUndefined, !moduleExports.isNull,
           let fn = moduleExports.objectForKeyedSubscript(name),
           !fn.isUndefined, !fn.isNull {
            return fn
        }
        if let globalPlugin = context.objectForKeyedSubscript("DonbyPlugin"),
           !globalPlugin.isUndefined, !globalPlugin.isNull,
           let fn = globalPlugin.objectForKeyedSubscript(name),
           !fn.isUndefined, !fn.isNull {
            return fn
        }
        if let topLevel = context.objectForKeyedSubscript(name),
           !topLevel.isUndefined, !topLevel.isNull {
            return topLevel
        }
        return nil
    }

    private func installHostBridge(in context: JSContext, defaultHTTPTimeout: Double) {
        let pluginId = manifest.id
        let permissions = manifest.permissions
        let configProvider = self.configProvider
        let session = self.urlSession

        let configGet: @convention(block) (String) -> String? = { key in
            configProvider()[key]
        }

        let logInfo: @convention(block) (String) -> Void = { message in
            let safe = PlaybackDiagnosticsRedactor.redact(message)
            DonbyLogger.shared.log("[Plugin:\(pluginId)] \(safe)", level: .info, subsystem: "Plugin")
        }
        let logWarn: @convention(block) (String) -> Void = { message in
            let safe = PlaybackDiagnosticsRedactor.redact(message)
            DonbyLogger.shared.log("[Plugin:\(pluginId)] \(safe)", level: .warning, subsystem: "Plugin")
        }
        let logError: @convention(block) (String) -> Void = { message in
            let safe = PlaybackDiagnosticsRedactor.redact(message)
            DonbyLogger.shared.log("[Plugin:\(pluginId)] \(safe)", level: .error, subsystem: "Plugin")
        }

        let httpFetch: @convention(block) ([String: Any]) -> [String: Any] = { options in
            Self.performBridgedFetch(
                options: options,
                permissions: permissions,
                session: session,
                defaultTimeout: defaultHTTPTimeout
            )
        }

        let donbyObj = JSValue(newObjectIn: context)
        donbyObj?.setObject(pluginId, forKeyedSubscript: "pluginId" as NSString)
        donbyObj?.setObject(DonbyPluginManifest.supportedAPIVersion, forKeyedSubscript: "apiVersion" as NSString)

        let configObj = JSValue(newObjectIn: context)
        configObj?.setObject(unsafeBitCast(configGet, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        donbyObj?.setObject(configObj, forKeyedSubscript: "config" as NSString)

        let logObj = JSValue(newObjectIn: context)
        logObj?.setObject(unsafeBitCast(logInfo, to: AnyObject.self), forKeyedSubscript: "info" as NSString)
        logObj?.setObject(unsafeBitCast(logWarn, to: AnyObject.self), forKeyedSubscript: "warn" as NSString)
        logObj?.setObject(unsafeBitCast(logError, to: AnyObject.self), forKeyedSubscript: "error" as NSString)
        donbyObj?.setObject(logObj, forKeyedSubscript: "log" as NSString)

        let httpObj = JSValue(newObjectIn: context)
        httpObj?.setObject(unsafeBitCast(httpFetch, to: AnyObject.self), forKeyedSubscript: "fetch" as NSString)
        donbyObj?.setObject(httpObj, forKeyedSubscript: "http" as NSString)

        context.setObject(donbyObj, forKeyedSubscript: "donby" as NSString)
    }

    private static func performBridgedFetch(
        options: [String: Any],
        permissions: DonbyPluginPermissions,
        session: URLSession,
        defaultTimeout: Double
    ) -> [String: Any] {
        guard let urlStr = options["url"] as? String,
              let url = URL(string: urlStr) else {
            return ["ok": false, "status": 0, "error": "Invalid URL", "text": "", "headers": [String: String]()]
        }
        guard permissions.allows(url: url) else {
            let host = url.host ?? urlStr
            return ["ok": false, "status": 0, "error": "Host not allowed by manifest permissions: \(host)", "text": "", "headers": [String: String]()]
        }

        let method = ((options["method"] as? String) ?? "GET").uppercased()
        let allowedMethods: Set<String> = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD"]
        guard allowedMethods.contains(method) else {
            return ["ok": false, "status": 0, "error": "Unsupported HTTP method: \(method)", "text": "", "headers": [String: String]()]
        }

        let timeout = max(1.0, min((options["timeout"] as? Double) ?? defaultTimeout, 30.0))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Donby/\(DonbyAppInfo.version)", forHTTPHeaderField: "User-Agent")

        if let headers = options["headers"] as? [String: Any] {
            for (k, v) in headers {
                request.setValue(String(describing: v), forHTTPHeaderField: k)
            }
        }
        if let bodyStr = options["body"] as? String {
            request.httpBody = Data(bodyStr.utf8)
        } else if let bodyObj = options["body"], JSONSerialization.isValidJSONObject(bodyObj),
                  let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) {
            request.httpBody = bodyData
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        var outData: Data?
        var outResponse: URLResponse?
        var outError: Error?

        let task = session.dataTask(with: request) { data, response, error in
            outData = data
            outResponse = response
            outError = error
            semaphore.signal()
        }
        task.resume()

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            return ["ok": false, "status": 0, "error": "HTTP request timed out", "text": "", "headers": [String: String]()]
        }
        if let outError {
            return ["ok": false, "status": 0, "error": outError.localizedDescription, "text": "", "headers": [String: String]()]
        }
        guard let http = outResponse as? HTTPURLResponse else {
            return ["ok": false, "status": 0, "error": "Invalid HTTP response", "text": "", "headers": [String: String]()]
        }
        // Re-verify final redirected URL against host allowlist
        if let finalURL = http.url, !permissions.allows(url: finalURL) {
            return ["ok": false, "status": 0, "error": "Redirected host not allowed: \(finalURL.host ?? "")", "text": "", "headers": [String: String]()]
        }

        let payload = outData ?? Data()
        guard payload.count <= maxHTTPResponseBytes else {
            return ["ok": false, "status": http.statusCode, "error": "Response exceeds 8 MiB limit", "text": "", "headers": [String: String]()]
        }

        var responseHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            responseHeaders[String(describing: k).lowercased()] = String(describing: v)
        }
        let text = String(data: payload, encoding: .utf8) ?? ""
        var result: [String: Any] = [
            "ok": (200...299).contains(http.statusCode),
            "status": http.statusCode,
            "headers": responseHeaders,
            "text": text
        ]
        if let jsonObj = try? JSONSerialization.jsonObject(with: payload) {
            result["json"] = jsonObj
        }
        return result
    }

    private func decodeJSONValue<T: Decodable>(_ raw: Any?, as type: T.Type) throws -> T {
        guard let raw, JSONSerialization.isValidJSONObject(raw) else {
            throw DonbyPluginError.runtimeError("Plugin returned non-JSON payload.")
        }
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
