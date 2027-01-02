import Foundation

public enum DonbyPluginCapability: String, Codable, Hashable, CaseIterable, Sendable {
    case catalog
    case detail
    case stream
    case lines
    case danmaku
    case subtitles

    public var displayTitle: String {
        switch self {
        case .catalog: return L10n.t("plugins.capability.catalog", "片库目录")
        case .detail: return L10n.t("plugins.capability.detail", "详情元数据")
        case .stream: return L10n.t("plugins.capability.stream", "播放流解析")
        case .lines: return L10n.t("plugins.capability.lines", "多线路")
        case .danmaku: return L10n.t("plugins.capability.danmaku", "弹幕源")
        case .subtitles: return L10n.t("plugins.capability.subtitles", "外挂字幕")
        }
    }
}

public struct DonbyPluginPermissions: Codable, Equatable, Sendable {
    public var hosts: [String]

    public init(hosts: [String] = []) {
        self.hosts = hosts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hosts = try container.decodeIfPresent([String].self, forKey: .hosts) ?? []
    }

    /// Strictly checks whether a target URL is permitted by `permissions.hosts`.
    /// Only HTTPS URLs (or localhost HTTP for local development) are allowed.
    public func allows(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        let isLocalhost = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && isLocalhost) else {
            return false
        }
        for rawPattern in hosts {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !pattern.isEmpty else { continue }
            if pattern == host {
                return true
            }
            if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(2))
                if !suffix.isEmpty, host.hasSuffix(".\(suffix)"), host.count > suffix.count + 1 {
                    return true
                }
            }
        }
        return false
    }
}

public enum DonbyPluginAuthFieldKind: String, Codable, Equatable, Sendable {
    case text
    case secret
    case url
    case toggle
}

public struct DonbyPluginAuthField: Codable, Equatable, Identifiable, Sendable {
    public var id: String { key }
    public var key: String
    public var label: String
    public var kind: DonbyPluginAuthFieldKind
    public var placeholder: String?
    public var required: Bool
    public var defaultValue: String?

    public init(
        key: String,
        label: String,
        kind: DonbyPluginAuthFieldKind = .text,
        placeholder: String? = nil,
        required: Bool = false,
        defaultValue: String? = nil
    ) {
        self.key = key
        self.label = label
        self.kind = kind
        self.placeholder = placeholder
        self.required = required
        self.defaultValue = defaultValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.key = try container.decode(String.self, forKey: .key)
        self.label = try container.decode(String.self, forKey: .label)
        self.kind = try container.decodeIfPresent(DonbyPluginAuthFieldKind.self, forKey: .kind) ?? .text
        self.placeholder = try container.decodeIfPresent(String.self, forKey: .placeholder)
        self.required = try container.decodeIfPresent(Bool.self, forKey: .required) ?? false
        self.defaultValue = try container.decodeIfPresent(String.self, forKey: .defaultValue)
    }
}

public struct DonbyPluginManifest: Codable, Equatable, Sendable {
    public static let supportedAPIVersion = 1

    public var id: String
    public var name: String
    public var version: String
    public var apiVersion: Int
    public var description: String?
    public var author: String?
    public var homepage: String?
    public var entry: String
    public var entrySha256: String?
    public var icon: String?
    public var capabilities: [DonbyPluginCapability]
    public var permissions: DonbyPluginPermissions
    public var authSchema: [DonbyPluginAuthField]

    public init(
        id: String,
        name: String,
        version: String,
        apiVersion: Int = DonbyPluginManifest.supportedAPIVersion,
        description: String? = nil,
        author: String? = nil,
        homepage: String? = nil,
        entry: String = "entry.js",
        entrySha256: String? = nil,
        icon: String? = nil,
        capabilities: [DonbyPluginCapability] = [],
        permissions: DonbyPluginPermissions = DonbyPluginPermissions(),
        authSchema: [DonbyPluginAuthField] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
        self.description = description
        self.author = author
        self.homepage = homepage
        self.entry = entry
        self.entrySha256 = entrySha256
        self.icon = icon
        self.capabilities = capabilities
        self.permissions = permissions
        self.authSchema = authSchema
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decode(String.self, forKey: .version)
        self.apiVersion = try container.decodeIfPresent(Int.self, forKey: .apiVersion) ?? Self.supportedAPIVersion
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.author = try container.decodeIfPresent(String.self, forKey: .author)
        self.homepage = try container.decodeIfPresent(String.self, forKey: .homepage)
        self.entry = try container.decodeIfPresent(String.self, forKey: .entry) ?? "entry.js"
        self.entrySha256 = try container.decodeIfPresent(String.self, forKey: .entrySha256)
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon)
        self.capabilities = try container.decodeIfPresent([DonbyPluginCapability].self, forKey: .capabilities) ?? []
        self.permissions = try container.decodeIfPresent(DonbyPluginPermissions.self, forKey: .permissions) ?? DonbyPluginPermissions()
        self.authSchema = try container.decodeIfPresent([DonbyPluginAuthField].self, forKey: .authSchema) ?? []
    }

    public func validate() throws {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidPluginID(trimmedId) else {
            throw DonbyPluginError.invalidPluginID(id)
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DonbyPluginError.invalidManifest("Plugin name cannot be empty.")
        }
        guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DonbyPluginError.invalidManifest("Plugin version cannot be empty.")
        }
        guard apiVersion == Self.supportedAPIVersion else {
            throw DonbyPluginError.unsupportedAPIVersion(apiVersion)
        }
        guard Self.isSafeRelativePath(entry) else {
            throw DonbyPluginError.unsafeEntryPath(entry)
        }
        if let icon, !icon.isEmpty, !Self.isSafeRelativePath(icon) {
            throw DonbyPluginError.unsafeEntryPath(icon)
        }
    }

    public static func isValidPluginID(_ raw: String) -> Bool {
        guard raw.count >= 2 && raw.count <= 64 else { return false }
        let pattern = #"^[a-z0-9][a-z0-9._-]{1,63}$"#
        return raw.range(of: pattern, options: .regularExpression) != nil && !raw.contains("..")
    }

    public static func isSafeRelativePath(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.contains("\\") else {
            return false
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }
}

public struct DonbyInstalledPlugin: Codable, Equatable, Identifiable, Sendable {
    public var id: String { manifest.id }
    public var manifest: DonbyPluginManifest
    public var sourceURL: String?
    public var isEnabled: Bool
    public var installedAt: Date
    public var updatedAt: Date

    public init(
        manifest: DonbyPluginManifest,
        sourceURL: String? = nil,
        isEnabled: Bool = true,
        installedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.manifest = manifest
        self.sourceURL = sourceURL
        self.isEnabled = isEnabled
        self.installedAt = installedAt
        self.updatedAt = updatedAt
    }
}

public enum DonbyPluginError: LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case insecureURL(String)
    case invalidManifest(String)
    case unsupportedAPIVersion(Int)
    case invalidPluginID(String)
    case unsafeEntryPath(String)
    case checksumMismatch(expected: String, actual: String)
    case networkFailure(String)
    case hostNotAllowed(String)
    case pluginNotFound(String)
    case pluginDisabled(String)
    case runtimeError(String)
    case executionTimeout(Double)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return L10n.f("plugins.error.invalid_url", "插件链接格式无效：%@", raw)
        case .insecureURL(let raw):
            return L10n.f("plugins.error.insecure_url", "为保障安全，仅支持 HTTPS 链接或本机调试地址：%@", raw)
        case .invalidManifest(let detail):
            return L10n.f("plugins.error.invalid_manifest", "插件配置文件无效：%@", detail)
        case .unsupportedAPIVersion(let ver):
            return L10n.f("plugins.error.unsupported_api", "当前版本的 Donby 暂不支持此插件（接口版本 v%d）", ver)
        case .invalidPluginID(let id):
            return L10n.f("plugins.error.invalid_id", "插件标识格式无效：%@", id)
        case .unsafeEntryPath(let path):
            return L10n.f("plugins.error.unsafe_path", "插件包含不安全的文件路径：%@", path)
        case .checksumMismatch:
            return L10n.t("plugins.error.checksum_mismatch", "插件文件校验未通过，已取消安装。")
        case .networkFailure(let detail):
            return L10n.f("plugins.error.network", "无法下载插件：%@", detail)
        case .hostNotAllowed(let host):
            return L10n.f("plugins.error.host_denied", "该插件未被授权访问此地址：%@", host)
        case .pluginNotFound(let id):
            return L10n.f("plugins.error.not_found", "未找到该插件：%@", id)
        case .pluginDisabled(let id):
            return L10n.f("plugins.error.disabled", "请先启用该插件：%@", id)
        case .runtimeError(let detail):
            return L10n.f("plugins.error.runtime", "插件运行异常：%@", detail)
        case .executionTimeout(let seconds):
            return L10n.f("plugins.error.timeout", "插件响应超时（%.0f 秒）。", seconds)
        }
    }
}

public enum DonbyPluginURLNormalizer {
    /// Normalizes a user-supplied remote plugin URL to a `manifest.json` URL.
    /// Accepts either a direct `.../manifest.json` URL or a directory base URL (auto-appends `manifest.json`).
    public static func resolveManifestURL(from rawInput: String) throws -> URL {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            throw DonbyPluginError.invalidURL(trimmed)
        }
        let isLocalhost = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && isLocalhost) else {
            throw DonbyPluginError.insecureURL(trimmed)
        }
        if url.path.lowercased().hasSuffix(".json") {
            return url
        }
        return url.appendingPathComponent("manifest.json")
    }

    public static func resolveRelativeAssetURL(manifestURL: URL, relativePath: String) throws -> URL {
        guard DonbyPluginManifest.isSafeRelativePath(relativePath) else {
            throw DonbyPluginError.unsafeEntryPath(relativePath)
        }
        let baseDir = manifestURL.deletingLastPathComponent()
        guard let resolved = URL(string: relativePath, relativeTo: baseDir)?.absoluteURL else {
            throw DonbyPluginError.unsafeEntryPath(relativePath)
        }
        return resolved
    }
}
