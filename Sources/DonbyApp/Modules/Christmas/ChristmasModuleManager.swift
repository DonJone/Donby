#if DONBY_CHRISTMAS_MODULE
import SwiftUI
import AppKit
import Combine
import DonbyCore

// MARK: - Christmas Module Configuration Types

public enum ChristmasSnowIntensity: String, CaseIterable, Identifiable {
    case gentle
    case standard
    case heavy

    public var id: String { rawValue }

    var flakeCount: Int {
        switch self {
        case .gentle: return 28
        case .standard: return 52
        case .heavy: return 88
        }
    }

    var speedMultiplier: Double {
        switch self {
        case .gentle: return 0.72
        case .standard: return 1.0
        case .heavy: return 1.25
        }
    }

    var title: String {
        switch self {
        case .gentle: return ChristmasStrings.t(.intensityGentle)
        case .standard: return ChristmasStrings.t(.intensityStandard)
        case .heavy: return ChristmasStrings.t(.intensityHeavy)
        }
    }
}

public enum ChristmasLightPalette: String, CaseIterable, Identifiable {
    case classic
    case warmGold

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return ChristmasStrings.t(.paletteClassic)
        case .warmGold: return ChristmasStrings.t(.paletteWarmGold)
        }
    }
}

public struct ChristmasCalendarInfo: Equatable {
    public let headline: String
    public let subtitle: String
    public let tagLabel: String
    public let isChristmasEveOrDay: Bool

    public static func current(now: Date = Date(), calendar: Calendar = .current) -> ChristmasCalendarInfo {
        let comps = calendar.dateComponents([.year, .month, .day, .hour], from: now)
        let year = comps.year ?? 2026
        let month = comps.month ?? 12
        let day = comps.day ?? 24

        if month == 12 && day == 24 {
            var christmasComps = DateComponents()
            christmasComps.year = year
            christmasComps.month = 12
            christmasComps.day = 25
            christmasComps.hour = 0
            christmasComps.minute = 0
            let christmasMidnight = calendar.date(from: christmasComps) ?? now
            let remainingHours = max(0, Int(ceil(christmasMidnight.timeIntervalSince(now) / 3600.0)))
            let sub: String = remainingHours <= 1
                ? ChristmasStrings.t(.eveSoon)
                : ChristmasStrings.formatHoursUntilChristmas(remainingHours)
            return ChristmasCalendarInfo(
                headline: ChristmasStrings.t(.eveHeadline),
                subtitle: sub,
                tagLabel: "CHRISTMAS EVE · \(year)",
                isChristmasEveOrDay: true
            )
        }

        if month == 12 && day == 25 {
            return ChristmasCalendarInfo(
                headline: ChristmasStrings.t(.christmasHeadline),
                subtitle: ChristmasStrings.t(.christmasSubtitle),
                tagLabel: "MERRY XMAS · \(year)",
                isChristmasEveOrDay: true
            )
        }

        if month == 12 && day < 24 {
            let days = 25 - day
            return ChristmasCalendarInfo(
                headline: ChristmasStrings.t(.countdownHeadline),
                subtitle: ChristmasStrings.formatDaysUntilChristmas(days),
                tagLabel: "DEC \(day) · \(year)",
                isChristmasEveOrDay: false
            )
        }

        if (month == 12 && day > 25) || (month == 1 && day <= 6) {
            return ChristmasCalendarInfo(
                headline: ChristmasStrings.t(.holidaySeasonHeadline),
                subtitle: ChristmasStrings.t(.holidaySeasonSubtitle),
                tagLabel: "WINTER · \(year)",
                isChristmasEveOrDay: false
            )
        }

        return ChristmasCalendarInfo(
            headline: ChristmasStrings.t(.winterHeadline),
            subtitle: ChristmasStrings.t(.winterSubtitle),
            tagLabel: "XMAS · \(year)",
            isChristmasEveOrDay: false
        )
    }
}

// MARK: - Self-Contained Christmas Strings (Zero Orphan Keys Upon Module Removal)

enum ChristmasTextKey {
    case moduleSection
    case moduleTitle
    case moduleSubtitle
    case snowIntensity
    case intensityGentle
    case intensityStandard
    case intensityHeavy
    case lightPalette
    case paletteClassic
    case paletteWarmGold
    case toggleSnowfall
    case toggleAccumulation
    case toggleGarlandLights
    case toggleEasterEggs
    case actionSummonSleigh
    case actionSweepSnow
    case actionTogglePalette
    case actionDisableModule
    case toastSleighArrived
    case toastChristmasDayGreeting
    case toastSnowSwept
    case sidebarTooltip
    case christmasDayAutoHint
    case eveHeadline
    case eveSoon
    case christmasHeadline
    case christmasSubtitle
    case countdownHeadline
    case holidaySeasonHeadline
    case holidaySeasonSubtitle
    case winterHeadline
    case winterSubtitle
}

enum ChristmasStrings {
    private enum LangBucket {
        case zhHans
        case zhHant
        case ja
        case ko
        case en
    }

    private static var currentLang: LangBucket {
        let code = DonbyLocaleManager.shared.resolvedLanguageCode
        switch code {
        case "zh-Hans": return .zhHans
        case "zh-Hant": return .zhHant
        case "ja": return .ja
        case "ko": return .ko
        default: return .en
        }
    }

    static func t(_ key: ChristmasTextKey) -> String {
        switch (key, currentLang) {
        case (.moduleSection, .zhHans): return "节日限定模块"
        case (.moduleSection, .zhHant): return "節日限定模組"
        case (.moduleSection, .ja): return "季節限定モジュール"
        case (.moduleSection, .ko): return "시즌 한정 모듈"
        case (.moduleSection, .en): return "Seasonal Module"

        case (.moduleTitle, .zhHans): return "圣诞夜主题"
        case (.moduleTitle, .zhHant): return "聖誕夜主題"
        case (.moduleTitle, .ja): return "クリスマスナイト・テーマ"
        case (.moduleTitle, .ko): return "크리스마스 나이트 테마"
        case (.moduleTitle, .en): return "Christmas Eve Theme"

        case (.moduleSubtitle, .zhHans): return "独立可移除前端模块：均匀轻雪、底部积雪、顶部松枝花环与红绿金彩灯、圣诞帽徽章及侧边栏圣诞树"
        case (.moduleSubtitle, .zhHant): return "獨立可移除前端模組：均勻輕雪、底部積雪、頂部松枝花環與紅綠金彩燈、聖誕帽徽章及側邊欄聖誕樹"
        case (.moduleSubtitle, .ja): return "着脱可能なフロントエンドモジュール：穏やかな雪、積雪、松のガーランドと紅緑金ライト、サンタ帽バッジ、クリスマスツリー"
        case (.moduleSubtitle, .ko): return "분리 가능한 프론트엔드 모듈: 잔잔한 눈, 하단 적설, 솔가지 화환과 레드·그린·골드 전구, 산타 모자 배지, 크리스마스 트리"
        case (.moduleSubtitle, .en): return "Removable frontend module with gentle snowfall, bottom snow ridge, pine garland with red-green-gold lights, Santa hat badge, and sidebar tree"

        case (.snowIntensity, .zhHans): return "降雪密度"
        case (.snowIntensity, .zhHant): return "降雪密度"
        case (.snowIntensity, .ja): return "降雪の密度"
        case (.snowIntensity, .ko): return "눈송이 밀도"
        case (.snowIntensity, .en): return "Snowfall Density"

        case (.intensityGentle, .zhHans): return "微雪"
        case (.intensityGentle, .zhHant): return "微雪"
        case (.intensityGentle, .ja): return "小雪"
        case (.intensityGentle, .ko): return "잔잔하게"
        case (.intensityGentle, .en): return "Light"

        case (.intensityStandard, .zhHans): return "标准"
        case (.intensityStandard, .zhHant): return "標準"
        case (.intensityStandard, .ja): return "標準"
        case (.intensityStandard, .ko): return "표준"
        case (.intensityStandard, .en): return "Standard"

        case (.intensityHeavy, .zhHans): return "纷飞"
        case (.intensityHeavy, .zhHant): return "紛飛"
        case (.intensityHeavy, .ja): return "多め"
        case (.intensityHeavy, .ko): return "풍성하게"
        case (.intensityHeavy, .en): return "Flurry"

        case (.lightPalette, .zhHans): return "彩灯配色"
        case (.lightPalette, .zhHant): return "彩燈配色"
        case (.lightPalette, .ja): return "ライト配色"
        case (.lightPalette, .ko): return "전구 색상"
        case (.lightPalette, .en): return "String Light Palette"

        case (.paletteClassic, .zhHans): return "圣诞红绿金"
        case (.paletteClassic, .zhHant): return "聖誕紅綠金"
        case (.paletteClassic, .ja): return "紅・緑・金"
        case (.paletteClassic, .ko): return "레드·그린·골드"
        case (.paletteClassic, .en): return "Red · Green · Gold"

        case (.paletteWarmGold, .zhHans): return "琥珀暖金"
        case (.paletteWarmGold, .zhHant): return "琥珀暖金"
        case (.paletteWarmGold, .ja): return "アンバーゴールド"
        case (.paletteWarmGold, .ko): return "앰버 골드"
        case (.paletteWarmGold, .en): return "Amber Gold"

        case (.toggleSnowfall, .zhHans): return "柔和飘落雪点"
        case (.toggleSnowfall, .zhHant): return "柔和飄落雪點"
        case (.toggleSnowfall, .ja): return "穏やかな粉雪"
        case (.toggleSnowfall, .ko): return "부드럽게 내리는 눈"
        case (.toggleSnowfall, .en): return "Gentle Falling Snow"

        case (.toggleAccumulation, .zhHans): return "底部与大海报顶部积雪"
        case (.toggleAccumulation, .zhHant): return "底部與大海報頂部積雪"
        case (.toggleAccumulation, .ja): return "ウィンドウ底面・ヒーローポスター上部の積雪"
        case (.toggleAccumulation, .ko): return "하단 및 히어로 포스터 상단 적설"
        case (.toggleAccumulation, .en): return "Bottom & Hero Poster Top Snow"

        case (.toggleGarlandLights, .zhHans): return "顶部松枝花环与红绿金彩灯"
        case (.toggleGarlandLights, .zhHant): return "頂部松枝花環與紅綠金彩燈"
        case (.toggleGarlandLights, .ja): return "松のガーランドと紅緑金ライト"
        case (.toggleGarlandLights, .ko): return "상단 솔가지 화환 및 레드·그린·골드 전구"
        case (.toggleGarlandLights, .en): return "Pine Garland & Red-Green-Gold Lights"

        case (.toggleEasterEggs, .zhHans): return "底部圣诞树、圣诞帽徽章与雪橇彩蛋"
        case (.toggleEasterEggs, .zhHant): return "底部聖誕樹、聖誕帽徽章與雪橇彩蛋"
        case (.toggleEasterEggs, .ja): return "クリスマスツリー・サンタ帽バッジ・そり演出"
        case (.toggleEasterEggs, .ko): return "크리스마스 트리, 산타 모자 배지 및 썰매 이스터에그"
        case (.toggleEasterEggs, .en): return "Sidebar Tree, Santa Hat Badge & Sleigh"

        case (.actionSummonSleigh, .zhHans): return "召唤驯鹿雪橇"
        case (.actionSummonSleigh, .zhHant): return "召喚馴鹿雪橇"
        case (.actionSummonSleigh, .ja): return "サンタのそりを呼ぶ"
        case (.actionSummonSleigh, .ko): return "산타 썰매 부르기"
        case (.actionSummonSleigh, .en): return "Summon Sleigh"

        case (.actionSweepSnow, .zhHans): return "拂去积雪"
        case (.actionSweepSnow, .zhHant): return "拂去積雪"
        case (.actionSweepSnow, .ja): return "積雪を払う"
        case (.actionSweepSnow, .ko): return "쌓인 눈 털기"
        case (.actionSweepSnow, .en): return "Sweep Snow"

        case (.actionTogglePalette, .zhHans): return "切换灯珠配色"
        case (.actionTogglePalette, .zhHant): return "切換燈珠配色"
        case (.actionTogglePalette, .ja): return "ライト配色を切替"
        case (.actionTogglePalette, .ko): return "전구 색상 전환"
        case (.actionTogglePalette, .en): return "Switch Light Palette"

        case (.actionDisableModule, .zhHans): return "关闭圣诞主题"
        case (.actionDisableModule, .zhHant): return "關閉聖誕主題"
        case (.actionDisableModule, .ja): return "クリスマスモードをオフ"
        case (.actionDisableModule, .ko): return "크리스마스 테마 끄기"
        case (.actionDisableModule, .en): return "Disable Christmas Theme"

        case (.toastSleighArrived, .zhHans): return "驯鹿雪橇正掠过冬日夜空"
        case (.toastSleighArrived, .zhHant): return "馴鹿雪橇正掠過冬日夜空"
        case (.toastSleighArrived, .ja): return "トナカイのそりが冬の夜空を駆け抜けます"
        case (.toastSleighArrived, .ko): return "순록 썰매가 겨울 밤하늘을 지나갑니다"
        case (.toastSleighArrived, .en): return "Santa's sleigh is gliding across the winter sky"

        case (.toastChristmasDayGreeting, .zhHans): return "圣诞快乐！驯鹿雪橇为你送来节日祝福"
        case (.toastChristmasDayGreeting, .zhHant): return "聖誕快樂！馴鹿雪橇為你送來節日祝福"
        case (.toastChristmasDayGreeting, .ja): return "メリークリスマス！トナカイのそりが冬の空を駆け抜けます"
        case (.toastChristmasDayGreeting, .ko): return "메리 크리스마스! 순록 썰매가 축복을 전합니다"
        case (.toastChristmasDayGreeting, .en): return "Merry Christmas! Santa's reindeer sleigh has arrived"

        case (.christmasDayAutoHint, .zhHans): return "默认开启：12 月 25 日圣诞节当天打开应用或清晨唤醒时自动出现驯鹿雪橇，也可点击圣诞树随时预览"
        case (.christmasDayAutoHint, .zhHant): return "預設開啟：12 月 25 日聖誕節當天開啟應用或清晨喚醒時自動出現馴鹿雪橇，也可點擊聖誕樹隨時預覽"
        case (.christmasDayAutoHint, .ja): return "デフォルト有効：12月25日のクリスマス当日の起動や朝の復帰時にトナカイのそりが自動登場（ツリークリックでいつでも試せます）"
        case (.christmasDayAutoHint, .ko): return "기본 활성화: 12월 25일 크리스마스 당일 앱 실행 또는 아침에 켤 때 순록 썰매가 자동 등장합니다 (트리 클릭으로 미리보기 가능)"
        case (.christmasDayAutoHint, .en): return "Enabled by default: Santa's reindeer sleigh automatically appears on Christmas Day (Dec 25) when opening the app or waking on Christmas morning"

        case (.toastSnowSwept, .zhHans): return "已轻拂积雪，柔雪正在重新落下"
        case (.toastSnowSwept, .zhHant): return "已輕拂積雪，柔雪正在重新落下"
        case (.toastSnowSwept, .ja): return "積雪を払いました"
        case (.toastSnowSwept, .ko): return "쌓인 눈을 털어냈습니다"
        case (.toastSnowSwept, .en): return "Snow gently brushed away"

        case (.sidebarTooltip, .zhHans): return "点击召唤驯鹿雪橇，右键查看更多圣诞快捷操作"
        case (.sidebarTooltip, .zhHant): return "點擊召喚馴鹿雪橇，右鍵查看更多聖誕快捷操作"
        case (.sidebarTooltip, .ja): return "クリックでサンタのそりを召喚・右クリックでメニュー表示"
        case (.sidebarTooltip, .ko): return "클릭하여 산타 썰매 소환, 우클릭으로 메뉴 열기"
        case (.sidebarTooltip, .en): return "Click to summon Santa's sleigh; right-click for actions"

        case (.eveHeadline, .zhHans): return "平安夜快乐"
        case (.eveHeadline, .zhHant): return "平安夜快樂"
        case (.eveHeadline, .ja): return "クリスマスイブ"
        case (.eveHeadline, .ko): return "크리스마스 이브"
        case (.eveHeadline, .en): return "Christmas Eve"

        case (.eveSoon, .zhHans): return "圣诞钟声即将敲响"
        case (.eveSoon, .zhHant): return "聖誕鐘聲即將敲響"
        case (.eveSoon, .ja): return "まもなくクリスマス"
        case (.eveSoon, .ko): return "곧 크리스마스"
        case (.eveSoon, .en): return "Almost Christmas"

        case (.christmasHeadline, .zhHans): return "圣诞快乐"
        case (.christmasHeadline, .zhHant): return "聖誕快樂"
        case (.christmasHeadline, .ja): return "メリークリスマス"
        case (.christmasHeadline, .ko): return "메리 크리스마스"
        case (.christmasHeadline, .en): return "Merry Christmas"

        case (.christmasSubtitle, .zhHans): return "冬日暖意常伴"
        case (.christmasSubtitle, .zhHant): return "冬日暖意常伴"
        case (.christmasSubtitle, .ja): return "心温まるホリデーを"
        case (.christmasSubtitle, .ko): return "따뜻한 겨울 되세요"
        case (.christmasSubtitle, .en): return "Warm holiday wishes"

        case (.countdownHeadline, .zhHans): return "圣诞倒计时"
        case (.countdownHeadline, .zhHant): return "聖誕倒數"
        case (.countdownHeadline, .ja): return "クリスマスまで"
        case (.countdownHeadline, .ko): return "크리스마스까지"
        case (.countdownHeadline, .en): return "Countdown"

        case (.holidaySeasonHeadline, .zhHans): return "冬日圣诞季"
        case (.holidaySeasonHeadline, .zhHant): return "冬日聖誕季"
        case (.holidaySeasonHeadline, .ja): return "ホリデーシーズン"
        case (.holidaySeasonHeadline, .ko): return "홀리데이 시즌"
        case (.holidaySeasonHeadline, .en): return "Holiday Season"

        case (.holidaySeasonSubtitle, .zhHans): return "岁末冬雪 · 佳节安康"
        case (.holidaySeasonSubtitle, .zhHant): return "歲末冬雪 · 佳節安康"
        case (.holidaySeasonSubtitle, .ja): return "素敵な冬のひとときを"
        case (.holidaySeasonSubtitle, .ko): return "포근한 연말 보내세요"
        case (.holidaySeasonSubtitle, .en): return "Happy Holidays"

        case (.winterHeadline, .zhHans): return "冬日初雪"
        case (.winterHeadline, .zhHant): return "冬日初雪"
        case (.winterHeadline, .ja): return "ウィンタースノー"
        case (.winterHeadline, .ko): return "윈터 스노우"
        case (.winterHeadline, .en): return "Winter Snow"

        case (.winterSubtitle, .zhHans): return "圣诞夜主题已开启"
        case (.winterSubtitle, .zhHant): return "聖誕夜主題已開啟"
        case (.winterSubtitle, .ja): return "クリスマスモード有効"
        case (.winterSubtitle, .ko): return "크리스마스 테마 활성"
        case (.winterSubtitle, .en): return "Festive theme active"
        }
    }

    static func formatHoursUntilChristmas(_ hours: Int) -> String {
        switch currentLang {
        case .zhHans: return "距圣诞还有 \(hours) 小时"
        case .zhHant: return "距聖誕還有 \(hours) 小時"
        case .ja: return "あと \(hours) 時間"
        case .ko: return "D-\(hours)시간"
        case .en: return hours == 1 ? "1 hour to go" : "\(hours)h to Christmas"
        }
    }

    static func formatDaysUntilChristmas(_ days: Int) -> String {
        switch currentLang {
        case .zhHans: return "距圣诞还有 \(days) 天"
        case .zhHant: return "距聖誕還有 \(days) 天"
        case .ja: return "あと \(days) 日"
        case .ko: return "D-\(days)일"
        case .en: return days == 1 ? "1 day to go" : "\(days)d to Christmas"
        }
    }
}

// MARK: - Editorial Warm Christmas Palette (Aligned with Stitch Reference)

enum ChristmasPalette {
    static let pineGreen = Color(red: 0.106, green: 0.263, blue: 0.196)     // #1B4332
    static let festiveGreen = Color(red: 0.145, green: 0.680, blue: 0.370)  // Emerald green bulb
    static let vintageCrimson = Color(red: 0.690, green: 0.176, blue: 0.161) // #B02D29
    static let goldStar = Color(red: 0.851, green: 0.467, blue: 0.024)       // #D97706
    static let reindeerBrown = Color(red: 0.608, green: 0.271, blue: 0.000)  // #9B4500
    static let trunkBrown = Color(red: 0.463, green: 0.200, blue: 0.000)     // #763300
    static let warmSnow = Color(red: 0.898, green: 0.886, blue: 0.867)       // #E5E2DD
    static let champagneOutline = Color(red: 0.871, green: 0.757, blue: 0.675) // #DEC1AC
    static let warmPeach = Color(red: 1.000, green: 0.714, blue: 0.557)      // #FFB68E
    static let hollyBlush = Color(red: 1.000, green: 0.706, blue: 0.671)     // #FFB4AB
    static let snoutCream = Color(red: 1.000, green: 0.859, blue: 0.792)     // #FFDBCA
    static let lightEspressoInk = Color(red: 0.247, green: 0.176, blue: 0.118) // #3F2D1E
    static let lightDeepCrimson = Color(red: 0.557, green: 0.071, blue: 0.078) // #8E1214
}

// MARK: - Christmas Module State Manager

@MainActor
public final class ChristmasModuleManager: ObservableObject {
    public static let shared = ChristmasModuleManager()

    private enum Keys {
        static let enabled = "donby.module.christmas.enabled.v1"
        static let snowfall = "donby.module.christmas.snowfall.v1"
        static let snowAccumulation = "donby.module.christmas.snowAccumulation.v1"
        static let lightsGarland = "donby.module.christmas.lightsGarland.v1"
        static let easterEggs = "donby.module.christmas.easterEggs.v1"
        static let snowIntensity = "donby.module.christmas.snowIntensity.v1"
        static let lightPalette = "donby.module.christmas.lightPalette.v1"
        static let welcomedYear = "donby.module.christmas.welcomedYear.v1"
    }

    private let defaults = UserDefaults.standard
    private var appLifecycleObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var christmasDayTask: Task<Void, Never>?
    private var effectCleanupTask: Task<Void, Never>?
    private var didTriggerChristmasDaySleighInSession: Bool = false

    /// Returns true on December 25 (Christmas Day, local time).
    public var isChristmasDay: Bool {
        let comps = Calendar.current.dateComponents([.month, .day], from: Date())
        return comps.month == 12 && comps.day == 25
    }

    @Published public var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.enabled)
            if isEnabled {
                snowAccumulationStartDate = Date().addingTimeInterval(-35)
                scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 2.0)
            } else {
                christmasDayTask?.cancel()
                christmasDayTask = nil
                sleighFlybyStartDate = nil
            }
        }
    }

    @Published public var snowfallEnabled: Bool {
        didSet { defaults.set(snowfallEnabled, forKey: Keys.snowfall) }
    }

    @Published public var snowAccumulationEnabled: Bool {
        didSet { defaults.set(snowAccumulationEnabled, forKey: Keys.snowAccumulation) }
    }

    @Published public var lightsAndGarlandEnabled: Bool {
        didSet { defaults.set(lightsAndGarlandEnabled, forKey: Keys.lightsGarland) }
    }

    @Published public var easterEggsEnabled: Bool {
        didSet {
            defaults.set(easterEggsEnabled, forKey: Keys.easterEggs)
            if easterEggsEnabled {
                scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 1.8)
            } else {
                christmasDayTask?.cancel()
                christmasDayTask = nil
                sleighFlybyStartDate = nil
            }
        }
    }

    @Published public var snowIntensity: ChristmasSnowIntensity {
        didSet { defaults.set(snowIntensity.rawValue, forKey: Keys.snowIntensity) }
    }

    @Published public var lightPalette: ChristmasLightPalette {
        didSet { defaults.set(lightPalette.rawValue, forKey: Keys.lightPalette) }
    }

    // Transient animation & Easter-egg state
    @Published public private(set) var isAppHidden: Bool = false
    @Published public private(set) var isAppActive: Bool = true
    @Published public private(set) var hasVisibleWindow: Bool = true
    @Published public private(set) var isSystemAsleep: Bool = false
    @Published public private(set) var snowAccumulationStartDate: Date = Date().addingTimeInterval(-40)
    @Published public private(set) var lastSnowSweepDate: Date? = nil
    @Published public private(set) var lastMagicBurstDate: Date? = nil
    @Published public private(set) var sleighFlybyStartDate: Date? = nil

    /// True whenever decorative animations must stop completely (app inactive, hidden, occluded, or sleeping)
    /// so background RenderBox/SwiftUI transactions never churn while Donby is in the background.
    public var shouldPauseAnimations: Bool {
        isAppHidden || !isAppActive || isSystemAsleep || !hasVisibleWindow
    }

    public static let sleighFlybyDuration: TimeInterval = 6.4

    private static func computeHasVisibleWindow() -> Bool {
        guard let app = NSApp else { return true }
        let windows = app.windows
        guard !windows.isEmpty else { return true }
        return windows.contains { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }
    }

    private init() {
        self.isEnabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        self.snowfallEnabled = defaults.object(forKey: Keys.snowfall) as? Bool ?? true
        self.snowAccumulationEnabled = defaults.object(forKey: Keys.snowAccumulation) as? Bool ?? true
        self.lightsAndGarlandEnabled = defaults.object(forKey: Keys.lightsGarland) as? Bool ?? true
        self.easterEggsEnabled = defaults.object(forKey: Keys.easterEggs) as? Bool ?? true
        self.snowIntensity = ChristmasSnowIntensity(
            rawValue: defaults.string(forKey: Keys.snowIntensity) ?? ""
        ) ?? .standard
        self.lightPalette = ChristmasLightPalette(
            rawValue: defaults.string(forKey: Keys.lightPalette) ?? ""
        ) ?? .classic
        self.isAppHidden = NSApp?.isHidden ?? false
        self.isAppActive = NSApp?.isActive ?? true
        self.hasVisibleWindow = Self.computeHasVisibleWindow()

        installAppLifecycleObservers()
        scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 2.4)
    }

    /// Automatically launches Santa's reindeer sleigh when the app is opened on Christmas Day
    /// (Dec 25, morning or any time of day) or wakes/becomes active after crossing into Dec 25.
    public func scheduleChristmasDayWelcomeIfNeeded(delaySeconds: Double = 2.2) {
        guard isEnabled && easterEggsEnabled else { return }
        guard isChristmasDay, !didTriggerChristmasDaySleighInSession else { return }

        christmasDayTask?.cancel()
        christmasDayTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.2, delaySeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            guard self.isEnabled, self.easterEggsEnabled, self.isChristmasDay, !self.isAppHidden else { return }
            guard !self.didTriggerChristmasDaySleighInSession else { return }

            self.didTriggerChristmasDaySleighInSession = true
            let now = Date()
            self.sleighFlybyStartDate = now
            self.lastMagicBurstDate = now
            self.scheduleOneShotEffectCleanup()

            let currentYear = Calendar.current.component(.year, from: now)
            let lastWelcomedYear = self.defaults.integer(forKey: Keys.welcomedYear)
            if lastWelcomedYear != currentYear {
                self.defaults.set(currentYear, forKey: Keys.welcomedYear)
                AppState.sharedInstance?.showToast(
                    ChristmasStrings.t(.toastChristmasDayGreeting),
                    icon: "sparkles"
                )
            }
        }
    }

    /// Smooth snow buildup in `[0.35, 1.0]` over 28 seconds after sweep.
    public func snowBuildupFraction(at date: Date) -> Double {
        guard snowAccumulationEnabled else { return 0 }
        let elapsed = max(0, date.timeIntervalSince(snowAccumulationStartDate))
        let ramp = min(1.0, elapsed / 28.0)
        let eased = ramp * ramp * (3.0 - 2.0 * ramp)
        return 0.35 + 0.65 * eased
    }

    public func triggerSantaSleigh(showToast: Bool = false, appState: AppState? = nil) {
        guard isEnabled else { return }
        let now = Date()
        sleighFlybyStartDate = now
        lastMagicBurstDate = now
        scheduleOneShotEffectCleanup()
        if showToast {
            appState?.showToast(ChristmasStrings.t(.toastSleighArrived), icon: "sparkles")
        }
    }

    public func triggerSnowSweep(showToast: Bool = false, appState: AppState? = nil) {
        guard isEnabled else { return }
        let now = Date()
        lastSnowSweepDate = now
        snowAccumulationStartDate = now
        scheduleOneShotEffectCleanup()
        if showToast {
            appState?.showToast(ChristmasStrings.t(.toastSnowSwept), icon: "wind")
        }
    }

    private func scheduleOneShotEffectCleanup() {
        effectCleanupTask?.cancel()
        effectCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.sleighFlybyDuration + 0.6) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let now = Date()
            if let s = self.sleighFlybyStartDate, now.timeIntervalSince(s) > Self.sleighFlybyDuration + 0.2 {
                self.sleighFlybyStartDate = nil
            }
            if let sw = self.lastSnowSweepDate, now.timeIntervalSince(sw) > 2.2 {
                self.lastSnowSweepDate = nil
            }
            if let mb = self.lastMagicBurstDate, now.timeIntervalSince(mb) > 2.1 {
                self.lastMagicBurstDate = nil
            }
        }
    }

    private func refreshWindowVisibility() {
        let visible = Self.computeHasVisibleWindow()
        if hasVisibleWindow != visible {
            hasVisibleWindow = visible
        }
    }

    public func toggleLightPalette() {
        lightPalette = (lightPalette == .classic) ? .warmGold : .classic
    }

    private func installAppLifecycleObservers() {
        let nc = NotificationCenter.default
        let hideObs = nc.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isAppHidden = true
            }
        }
        let unhideObs = nc.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isAppHidden = false
                self?.refreshWindowVisibility()
                self?.scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 1.6)
            }
        }
        let resignObs = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isAppActive = false
            }
        }
        let activeObs = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isAppActive = true
                self?.isSystemAsleep = false
                self?.refreshWindowVisibility()
                self?.scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 1.6)
            }
        }
        let occlusionObs = nc.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWindowVisibility()
            }
        }
        let miniObs = nc.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWindowVisibility()
            }
        }
        let deminiObs = nc.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWindowVisibility()
            }
        }
        let dayChangedObs = nc.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isChristmasDay {
                    self.didTriggerChristmasDaySleighInSession = false
                    self.objectWillChange.send()
                    self.scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 1.5)
                }
            }
        }
        appLifecycleObservers = [hideObs, unhideObs, resignObs, activeObs, occlusionObs, miniObs, deminiObs, dayChangedObs]

        let wsnc = NSWorkspace.shared.notificationCenter
        let willSleepObs = wsnc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = true
            }
        }
        let screensSleepObs = wsnc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = true
            }
        }
        let screensWakeObs = wsnc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = false
                self?.refreshWindowVisibility()
            }
        }
        let wakeObs = wsnc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = false
                self?.refreshWindowVisibility()
                self?.scheduleChristmasDayWelcomeIfNeeded(delaySeconds: 2.0)
            }
        }
        workspaceObservers = [willSleepObs, screensSleepObs, screensWakeObs, wakeObs]
    }
}

// MARK: - Plugin Seam Registration

@MainActor
public final class ChristmasModulePlugin: DonbySeasonalOverlayPlugin {
    public static let shared = ChristmasModulePlugin()

    public let moduleIdentifier: String = "christmas"

    private init() {}

    public var isEnabled: Bool {
        ChristmasModuleManager.shared.isEnabled
    }

    public static func registerIfNeeded() {
        DonbySeasonalOverlayCenter.shared.register(shared)
    }

    public func makeWindowOverlay() -> AnyView {
        AnyView(ChristmasWindowOverlayView())
    }

    public func makeSidebarCard() -> AnyView {
        AnyView(ChristmasSidebarCardView())
    }

    public func makeSidebarHeaderBadge() -> AnyView {
        AnyView(ChristmasSidebarHeaderBadgeView())
    }

    public func makeHeroSnowCap(cornerRadius: CGFloat) -> AnyView {
        AnyView(ChristmasHeroSnowCapView(cornerRadius: cornerRadius))
    }

    public func makeSettingsCard() -> AnyView {
        AnyView(ChristmasSettingsCardView())
    }
}
#endif
