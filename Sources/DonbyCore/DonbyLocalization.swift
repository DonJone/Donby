import Foundation
import Combine

// MARK: - DonbyLanguage

/// All UI languages supported by Donby, plus `.system` (follow macOS preferred languages).
public enum DonbyLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case ja = "ja"
    case ko = "ko"
    case de = "de"
    case fr = "fr"
    case es = "es"
    case ptBR = "pt-BR"
    case it = "it"
    case ru = "ru"
    case nl = "nl"
    case tr = "tr"
    case ar = "ar"
    case vi = "vi"
    case th = "th"
    case uk = "uk"
    case be = "be"
    case kk = "kk"
    case uz = "uz"
    case az = "az"
    case hy = "hy"
    case ka = "ka"
    case ky = "ky"
    case tg = "tg"
    case tk = "tk"
    case ro = "ro"

    public var id: String { rawValue }

    /// Native autonym shown in the language picker (never translated, except `.system`).
    public var nativeDisplayName: String {
        switch self {
        case .system: return L10n.t("settings.language.system", "跟随系统")
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .en: return "English"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .de: return "Deutsch"
        case .fr: return "Français"
        case .es: return "Español"
        case .ptBR: return "Português (Brasil)"
        case .it: return "Italiano"
        case .ru: return "Русский"
        case .nl: return "Nederlands"
        case .tr: return "Türkçe"
        case .ar: return "العربية"
        case .vi: return "Tiếng Việt"
        case .th: return "ภาษาไทย"
        case .uk: return "Українська"
        case .be: return "Беларуская"
        case .kk: return "Қазақ тілі"
        case .uz: return "Oʻzbekcha"
        case .az: return "Azərbaycan dili"
        case .hy: return "Հայերեն"
        case .ka: return "ქართული"
        case .ky: return "Кыргызча"
        case .tg: return "Тоҷикӣ"
        case .tk: return "Türkmençe"
        case .ro: return "Română"
        }
    }

    public var isRTL: Bool { self == .ar }

    /// The 27 concrete locale codes (everything except `.system`), in declaration order.
    public static var supportedLocaleCodes: [String] {
        allCases.filter { $0 != .system }.map(\.rawValue)
    }
}

// MARK: - DonbyLocaleManager

/// Runtime language state + thread-safe string catalog lookup.
///
/// Catalogs are plain `<code>.lproj/Localizable.strings` files. In the packaged app they live in
/// `Donby.app/Contents/Resources/` (copied by build_app.sh); in `swift run` / `swift test` they are
/// read from the SPM resource bundle (`Bundle.module/Localizations`).
public final class DonbyLocaleManager: ObservableObject, @unchecked Sendable {
    public static let shared = DonbyLocaleManager()
    public static let defaultsKey = "donby.appLanguage.v1"
    /// Codes consulted after the active language, in order.
    public static let fallbackLanguageCodes: [String] = [DonbyLanguage.en.rawValue, DonbyLanguage.zhHans.rawValue]
    public static let catalogFileName = "Localizable.strings"

    /// User selection. Setting it persists to UserDefaults, reloads the active catalog and bumps `revision`.
    @Published public var selectedLanguage: DonbyLanguage {
        didSet { handleSelectionChange(from: oldValue) }
    }

    /// Monotonic counter; bump forces SwiftUI trees keyed on it to re-render with new strings.
    @Published public private(set) var revision: Int = 0

    private let defaults: UserDefaults
    private let catalogDirectoryOverride: [URL]?
    private let preferredLanguagesProvider: () -> [String]
    private let lock = NSLock()
    private var catalogCache: [String: [String: String]] = [:]
    private var cachedSearchDirectories: [URL]?
    private var activeCode: String = DonbyLanguage.en.rawValue
    private var localeObserver: NSObjectProtocol?

    /// - Parameters:
    ///   - defaults: persistence store (inject a suite in tests).
    ///   - catalogDirectories: directories containing `<code>.lproj` folders; `nil` = app/module bundles.
    ///   - preferredLanguages: system language list provider; `nil` = `Locale.preferredLanguages`.
    public init(
        defaults: UserDefaults = .standard,
        catalogDirectories: [URL]? = nil,
        preferredLanguages: (() -> [String])? = nil
    ) {
        let provider: () -> [String] = preferredLanguages ?? { Locale.preferredLanguages }
        let stored = defaults.string(forKey: Self.defaultsKey).flatMap(DonbyLanguage.init(rawValue:)) ?? .system
        self.defaults = defaults
        self.catalogDirectoryOverride = catalogDirectories
        self.preferredLanguagesProvider = provider
        self._selectedLanguage = Published(initialValue: stored)
        self.activeCode = Self.languageCode(for: stored, preferredLanguages: provider())
        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemLocaleChange()
        }
    }

    deinit {
        if let observer = localeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Resolved state

    /// Concrete catalog code in use (`.system` already mapped to one of `supportedLocaleCodes`).
    public var resolvedLanguageCode: String {
        locked { activeCode }
    }

    public var currentLocale: Locale {
        Locale(identifier: resolvedLanguageCode)
    }

    public var isRTL: Bool {
        Self.isRTLCode(resolvedLanguageCode)
    }

    // MARK: Mutation

    public func setLanguage(_ language: DonbyLanguage) {
        if Thread.isMainThread {
            selectedLanguage = language
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.selectedLanguage = language
            }
        }
    }

    /// Drops every cached catalog and search path so the next lookup re-reads from disk.
    public func reloadCatalogs() {
        locked {
            catalogCache.removeAll()
            cachedSearchDirectories = nil
        }
        revision &+= 1
    }

    // MARK: Lookup

    /// Fallback chain: active language -> en -> zh-Hans -> non-empty `defaultValue` -> `key`.
    public func localizedString(forKey key: String, defaultValue: String = "") -> String {
        var chain = [resolvedLanguageCode]
        for code in Self.fallbackLanguageCodes where !chain.contains(code) {
            chain.append(code)
        }
        for code in chain {
            if let value = catalog(for: code)[key], !value.isEmpty {
                return value
            }
        }
        return defaultValue.isEmpty ? key : defaultValue
    }

    /// Looks up `key` and formats it with `args` using `currentLocale`.
    public func localizedFormat(forKey key: String, defaultValue: String = "", arguments args: [CVarArg]) -> String {
        let template = localizedString(forKey: key, defaultValue: defaultValue)
        guard !args.isEmpty else { return template }
        return String(format: template, locale: currentLocale, arguments: args)
    }

    // MARK: System language resolution

    public static func languageCode(for language: DonbyLanguage, preferredLanguages: [String]) -> String {
        language == .system ? resolveSystemLanguageCode(preferredLanguages: preferredLanguages) : language.rawValue
    }

    /// First preferred language that maps to a supported code, else `en`.
    public static func resolveSystemLanguageCode(preferredLanguages: [String]) -> String {
        for identifier in preferredLanguages {
            if let code = matchSupportedCode(identifier) {
                return code
            }
        }
        return DonbyLanguage.en.rawValue
    }

    /// Maps a BCP-47 / POSIX identifier (`zh-Hant-TW`, `zh_HK`, `pt-PT`, `de-AT`) to a supported code.
    public static func matchSupportedCode(_ identifier: String) -> String? {
        let base = identifier.split(separator: "@").first.map(String.init) ?? identifier
        let normalized = base.replacingOccurrences(of: "_", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()
        let supported = DonbyLanguage.supportedLocaleCodes
        if let exact = supported.first(where: { $0.lowercased() == lower }) {
            return exact
        }
        let parts = lower.split(separator: "-").map(String.init)
        guard let language = parts.first else { return nil }
        let subtags = Set(parts.dropFirst())
        switch language {
        case "zh":
            if subtags.contains("hans") { return DonbyLanguage.zhHans.rawValue }
            if subtags.contains("hant") || !subtags.isDisjoint(with: ["tw", "hk", "mo"]) {
                return DonbyLanguage.zhHant.rawValue
            }
            return DonbyLanguage.zhHans.rawValue
        case "pt":
            return DonbyLanguage.ptBR.rawValue
        case "mo":
            // Legacy Moldovan tag (`mo`, `mo-MD`) is Romanian.
            return DonbyLanguage.ro.rawValue
        default:
            return supported.first(where: { $0.lowercased() == language })
        }
    }

    public static func isRTLCode(_ code: String) -> Bool {
        let language = code.lowercased().split(separator: "-").first.map(String.init) ?? ""
        return ["ar", "he", "fa", "ur"].contains(language)
    }

    // MARK: Private

    private func handleSelectionChange(from oldValue: DonbyLanguage) {
        defaults.set(selectedLanguage.rawValue, forKey: Self.defaultsKey)
        guard oldValue != selectedLanguage else { return }
        applyResolvedCode()
        revision &+= 1
    }

    private func handleSystemLocaleChange() {
        guard selectedLanguage == .system else { return }
        let previous = resolvedLanguageCode
        applyResolvedCode()
        if resolvedLanguageCode != previous {
            revision &+= 1
        }
    }

    private func applyResolvedCode() {
        let code = Self.languageCode(for: selectedLanguage, preferredLanguages: preferredLanguagesProvider())
        locked {
            activeCode = code
            catalogCache.removeValue(forKey: code)
        }
        _ = catalog(for: code)
    }

    private func catalog(for code: String) -> [String: String] {
        locked {
            if let cached = catalogCache[code] {
                return cached
            }
            let loaded = loadCatalogLocked(code)
            catalogCache[code] = loaded
            return loaded
        }
    }

    /// Must be called with `lock` held.
    private func loadCatalogLocked(_ code: String) -> [String: String] {
        let directories: [URL]
        if let cached = cachedSearchDirectories {
            directories = cached
        } else {
            directories = resolveSearchDirectories()
            cachedSearchDirectories = directories
        }
        for directory in directories {
            let url = directory
                .appendingPathComponent("\(code).lproj", isDirectory: true)
                .appendingPathComponent(Self.catalogFileName, isDirectory: false)
            guard FileManager.default.fileExists(atPath: url.path),
                  let raw = NSDictionary(contentsOf: url) else { continue }
            var table: [String: String] = [:]
            table.reserveCapacity(raw.count)
            for (key, value) in raw {
                if let k = key as? String, let v = value as? String {
                    table[k] = v
                }
            }
            return table
        }
        return [:]
    }

    private func resolveSearchDirectories() -> [URL] {
        if let override = catalogDirectoryOverride {
            return override
        }
        var directories: [URL] = []
        if let mainResources = Bundle.main.resourceURL {
            directories.append(mainResources)
        }
        // The packaged .app ships catalogs in Contents/Resources and does not carry the SPM resource
        // bundle; touching Bundle.module there would trap, so only consult it when main has none.
        let mainHasCatalogs = directories.first.map(Self.directoryContainsCatalogs) ?? false
        if !mainHasCatalogs,
           let moduleDir = Bundle.module.resourceURL?.appendingPathComponent("Localizations", isDirectory: true) {
            directories.append(moduleDir)
        }
        return directories
    }

    private static func directoryContainsCatalogs(_ directory: URL) -> Bool {
        DonbyLanguage.supportedLocaleCodes.contains { code in
            let path = directory
                .appendingPathComponent("\(code).lproj", isDirectory: true)
                .appendingPathComponent(catalogFileName, isDirectory: false)
                .path
            return FileManager.default.fileExists(atPath: path)
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

// MARK: - L10n

/// Short call-site helpers. `defaultValue` is the zh-Hans source literal used as last-resort text.
public enum L10n {
    public static func t(_ key: String, _ defaultValue: String = "") -> String {
        DonbyLocaleManager.shared.localizedString(forKey: key, defaultValue: defaultValue)
    }

    public static func f(_ key: String, _ defaultValue: String = "", _ args: CVarArg...) -> String {
        let template = DonbyLocaleManager.shared.localizedString(forKey: key, defaultValue: defaultValue)
        guard !args.isEmpty else { return template }
        return String(format: template, locale: DonbyLocaleManager.shared.currentLocale, arguments: args)
    }
}
