import Foundation
import Testing
@testable import DonbyCore

@Suite("Donby Localization Runtime Tests")
final class DonbyLocalizationTests {
    private let suiteName: String
    private let defaults: UserDefaults
    private let catalogRoot: URL

    init() throws {
        suiteName = "donby.l10n.tests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        catalogRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DonbyL10nTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogRoot, withIntermediateDirectories: true)
        try writeCatalog("fr", [
            "only.fr": "Bonjour",
            "shared.key": "FR shared",
            "fmt.count": "%ld éléments",
            "empty.fr": ""
        ])
        try writeCatalog("en", [
            "only.en": "Hello",
            "shared.key": "EN shared",
            "fmt.count": "%ld items",
            "empty.fr": "EN for empty"
        ])
        try writeCatalog("zh-Hans", [
            "only.zh": "你好",
            "shared.key": "中文共享",
            "fmt.count": "%ld 项"
        ])
        try writeCatalog("ar", ["only.ar": "مرحبا"])
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: catalogRoot)
    }

    // MARK: Helpers

    private func writeCatalog(_ code: String, _ entries: [String: String]) throws {
        let dir = catalogRoot.appendingPathComponent("\(code).lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = entries.sorted { $0.key < $1.key }
            .map { "\"\(escape($0.key))\" = \"\(escape($0.value))\";" }
            .joined(separator: "\n")
        try body.write(to: dir.appendingPathComponent("Localizable.strings"), atomically: true, encoding: .utf8)
    }

    private func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func makeManager(preferred: [String] = ["en-US"]) -> DonbyLocaleManager {
        DonbyLocaleManager(defaults: defaults, catalogDirectories: [catalogRoot], preferredLanguages: { preferred })
    }

    // MARK: Language enum

    @Test("Language enum exposes 27 locales + system with unique autonyms")
    func languageEnumShape() throws {
        #expect(DonbyLanguage.allCases.count == 28)
        let codes = DonbyLanguage.supportedLocaleCodes
        #expect(codes.count == 27)
        #expect(!codes.contains("system"))
        #expect(Set(codes) == Set(["zh-Hans", "zh-Hant", "en", "ja", "ko", "de", "fr", "es",
                                   "pt-BR", "it", "ru", "nl", "tr", "ar", "vi", "th",
                                   "uk", "be", "kk", "uz", "az", "hy", "ka", "ky", "tg", "tk", "ro"]))
        for language in DonbyLanguage.allCases {
            #expect(language.id == language.rawValue)
            #expect(!language.nativeDisplayName.isEmpty)
        }
        let names = DonbyLanguage.allCases.filter { $0 != .system }.map(\.nativeDisplayName)
        #expect(Set(names).count == 27)
        #expect(DonbyLanguage.zhHant.nativeDisplayName == "繁體中文")
        #expect(DonbyLanguage.uk.nativeDisplayName == "Українська")
        #expect(DonbyLanguage.uz.nativeDisplayName == "Oʻzbekcha")
        #expect(DonbyLanguage.ka.nativeDisplayName == "ქართული")
        #expect(DonbyLanguage.ro.nativeDisplayName == "Română")
        #expect(DonbyLanguage.ptBR.nativeDisplayName == "Português (Brasil)")

        let encoded = try JSONEncoder().encode([DonbyLanguage.ptBR])
        #expect(String(data: encoded, encoding: .utf8) == "[\"pt-BR\"]")
        #expect(try JSONDecoder().decode([DonbyLanguage].self, from: encoded) == [.ptBR])
    }

    // MARK: Resolution

    @Test("System identifiers map to supported codes with script/region fallback")
    func systemLanguageCodeMatching() {
        let cases: [(String, String?)] = [
            ("zh-Hans-CN", "zh-Hans"), ("zh-CN", "zh-Hans"), ("zh", "zh-Hans"), ("zh_CN", "zh-Hans"),
            ("zh-Hant-TW", "zh-Hant"), ("zh-TW", "zh-Hant"), ("zh-HK", "zh-Hant"), ("zh_HK", "zh-Hant"),
            ("zh-MO", "zh-Hant"), ("zh-Hans-HK", "zh-Hans"),
            ("pt", "pt-BR"), ("pt-PT", "pt-BR"), ("pt-BR", "pt-BR"),
            ("en-GB", "en"), ("en_US@calendar=gregorian", "en"), ("de-AT", "de"), ("ja-JP", "ja"),
            ("ar-SA", "ar"), ("th-TH", "th"), ("FR-ca", "fr"),
            ("uk-UA", "uk"), ("be-BY", "be"), ("kk-KZ", "kk"),
            ("uz-Latn-UZ", "uz"), ("uz-Cyrl-UZ", "uz"), ("uz_Latn_UZ", "uz"),
            ("az-AZ", "az"), ("az-Latn-AZ", "az"), ("az-Cyrl-AZ", "az"),
            ("hy-AM", "hy"), ("ka-GE", "ka"), ("ky-KG", "ky"), ("tg-TJ", "tg"), ("tk-TM", "tk"),
            ("ro-MD", "ro"), ("ro-RO", "ro"), ("mo", "ro"), ("mo-MD", "ro"),
            ("xx-YY", nil), ("", nil), ("nb-NO", nil)
        ]
        for (input, expected) in cases {
            #expect(DonbyLocaleManager.matchSupportedCode(input) == expected, "input: \(input)")
        }
        #expect(DonbyLocaleManager.resolveSystemLanguageCode(preferredLanguages: ["xx", "ko-KR", "en"]) == "ko")
        #expect(DonbyLocaleManager.resolveSystemLanguageCode(preferredLanguages: ["xx", "yy"]) == "en")
        #expect(DonbyLocaleManager.resolveSystemLanguageCode(preferredLanguages: ["xx", "kk-KZ", "ru"]) == "kk")
        #expect(DonbyLocaleManager.resolveSystemLanguageCode(preferredLanguages: ["mo-MD", "en"]) == "ro")
        #expect(DonbyLocaleManager.resolveSystemLanguageCode(preferredLanguages: []) == "en")
    }

    @Test("System mode follows preferred languages; explicit selection overrides")
    func systemModeFollowsPreferredLanguages() {
        #expect(makeManager(preferred: ["zh-TW", "en"]).resolvedLanguageCode == "zh-Hant")
        #expect(makeManager(preferred: ["xx-YY"]).resolvedLanguageCode == "en")
        let manager = makeManager(preferred: ["ja-JP"])
        #expect(manager.selectedLanguage == .system)
        #expect(manager.resolvedLanguageCode == "ja")
        manager.selectedLanguage = .de
        #expect(manager.resolvedLanguageCode == "de")
        manager.selectedLanguage = .system
        #expect(manager.resolvedLanguageCode == "ja")
    }

    // MARK: Fallback chain

    @Test("Fallback chain: active -> en -> zh-Hans -> defaultValue -> key")
    func fallbackChain() {
        let manager = makeManager()
        manager.selectedLanguage = .fr
        #expect(manager.resolvedLanguageCode == "fr")
        #expect(manager.localizedString(forKey: "only.fr") == "Bonjour")
        #expect(manager.localizedString(forKey: "shared.key", defaultValue: "x") == "FR shared")
        #expect(manager.localizedString(forKey: "only.en") == "Hello")
        #expect(manager.localizedString(forKey: "only.zh") == "你好")
        #expect(manager.localizedString(forKey: "empty.fr") == "EN for empty")
        #expect(manager.localizedString(forKey: "missing.key", defaultValue: "默认") == "默认")
        #expect(manager.localizedString(forKey: "missing.key", defaultValue: "") == "missing.key")
        #expect(manager.localizedString(forKey: "missing.key") == "missing.key")
    }

    @Test("Active language without a catalog falls back to en then zh-Hans")
    func missingCatalogFallsBack() {
        let manager = makeManager()
        manager.selectedLanguage = .ja
        #expect(manager.localizedString(forKey: "shared.key") == "EN shared")
        #expect(manager.localizedString(forKey: "only.zh") == "你好")
        #expect(manager.localizedString(forKey: "only.fr", defaultValue: "fallback") == "fallback")
    }

    // MARK: RTL

    @Test("Arabic is the only RTL language")
    func rtlDetection() {
        #expect(DonbyLanguage.ar.isRTL)
        for language in DonbyLanguage.allCases where language != .ar {
            #expect(!language.isRTL, "\(language)")
        }
        let manager = makeManager()
        #expect(!manager.isRTL)
        manager.selectedLanguage = .ar
        #expect(manager.isRTL)
        #expect(manager.currentLocale.identifier == "ar")
        #expect(manager.localizedString(forKey: "only.ar") == "مرحبا")
        #expect(makeManager(preferred: ["ar-EG"]).isRTL)
        #expect(DonbyLocaleManager.isRTLCode("ar-SA"))
        #expect(!DonbyLocaleManager.isRTLCode("tr"))
    }

    // MARK: Formatting

    @Test("Format interpolation uses the active catalog and locale")
    func formatInterpolation() {
        let manager = makeManager()
        manager.selectedLanguage = .fr
        #expect(manager.localizedFormat(forKey: "fmt.count", arguments: [3]) == "3 éléments")
        manager.selectedLanguage = .en
        #expect(manager.localizedFormat(forKey: "fmt.count", arguments: [3]) == "3 items")
        manager.selectedLanguage = .zhHans
        #expect(manager.localizedFormat(forKey: "fmt.count", arguments: [7]) == "7 项")
        manager.selectedLanguage = .de
        #expect(manager.localizedFormat(forKey: "fmt.decimal", defaultValue: "%.1f", arguments: [1.5]) == "1,5")
        #expect(manager.localizedFormat(forKey: "fmt.plain", defaultValue: "100%", arguments: []) == "100%")

        #expect(L10n.f("donby.tests.missing.format", "%@ / %ld 个", "v2", 5) == "v2 / 5 个")
        #expect(L10n.t("donby.tests.missing.key", "默认文本") == "默认文本")
        #expect(L10n.t("donby.tests.missing.key") == "donby.tests.missing.key")
    }

    // MARK: Persistence

    @Test("Selection persists to UserDefaults and bumps revision only on change")
    func selectionPersistence() {
        let first = makeManager()
        #expect(first.selectedLanguage == .system)
        #expect(first.revision == 0)
        first.selectedLanguage = .ja
        #expect(defaults.string(forKey: DonbyLocaleManager.defaultsKey) == "ja")
        #expect(first.revision == 1)
        first.selectedLanguage = .ja
        #expect(first.revision == 1, "re-selecting the same language must not bump revision")
        first.selectedLanguage = .ptBR
        #expect(first.revision == 2)

        let second = makeManager()
        #expect(second.selectedLanguage == .ptBR)
        #expect(second.resolvedLanguageCode == "pt-BR")

        defaults.set("klingon", forKey: DonbyLocaleManager.defaultsKey)
        #expect(makeManager().selectedLanguage == .system)
        #expect(DonbyLocaleManager.defaultsKey == "donby.appLanguage.v1")
    }

    @Test("reloadCatalogs re-reads catalogs from disk")
    func reloadCatalogs() throws {
        let manager = makeManager()
        manager.selectedLanguage = .fr
        #expect(manager.localizedString(forKey: "only.fr") == "Bonjour")
        try writeCatalog("fr", ["only.fr": "Salut"])
        #expect(manager.localizedString(forKey: "only.fr") == "Bonjour", "catalog is cached until reload")
        let before = manager.revision
        manager.reloadCatalogs()
        #expect(manager.localizedString(forKey: "only.fr") == "Salut")
        #expect(manager.revision > before)
    }

    @Test("Concurrent lookups are thread-safe")
    func concurrentLookups() {
        let manager = makeManager()
        manager.selectedLanguage = .fr
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let key = index.isMultiple(of: 2) ? "only.fr" : "only.en"
            let value = manager.localizedString(forKey: key)
            #expect(value == "Bonjour" || value == "Hello")
        }
    }

    // MARK: Bundled catalogs

    @Test("All 27 bundled catalogs load and resolve sample keys to localized strings")
    func bundledCatalogsResolveSampleKeys() throws {
        let sampleKeys = ["settings.title.003", "common.cancel", "settings.language.system"]
        var perLocale: [String: [String]] = [:]
        for code in DonbyLanguage.supportedLocaleCodes {
            let language = try #require(DonbyLanguage(rawValue: code))
            let manager = DonbyLocaleManager(defaults: defaults, preferredLanguages: { ["en-US"] })
            manager.selectedLanguage = language
            #expect(manager.resolvedLanguageCode == code)
            let values = sampleKeys.map { manager.localizedString(forKey: $0) }
            for (key, value) in zip(sampleKeys, values) {
                #expect(!value.isEmpty && value != key, "\(code) failed to resolve \(key)")
            }
            #expect(Set(values).count == sampleKeys.count, "\(code) sample values must be distinct")
            perLocale[code] = values
        }
        #expect(perLocale.count == 27)
        // `settings.language.system` is unique per locale, so a missing catalog (silent en fallback) fails here.
        let systemLabels = perLocale.values.map { $0[2] }
        #expect(Set(systemLabels).count == 27, "each locale must load its own catalog")
        #expect(Set(perLocale.values).count == 27)
        #expect(perLocale["en"]?[1] == "Cancel")
        #expect(perLocale["ja"]?[1] == "キャンセル")
        #expect(perLocale["ar"]?[2] == "لغة النظام")
    }
}
