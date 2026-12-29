import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork

@Suite("SubtitlePolicies & Provider Metadata Tests", .serialized)
struct SubtitlePoliciesTests {
    private func tr(_ id: String, _ lang: String?, _ title: String, _ codec: String = "subrip", def: Bool = false) -> SubtitleTrackCandidate {
        SubtitleTrackCandidate(id: id, language: lang, title: title, codec: codec, isExternal: false, embyIndex: nil, avStreamIndex: nil, isDefault: def)
    }

    @Test func originDetectionHandlesKanjiJapaneseHKTWAndDubs() {
        #expect(SubtitleMediaOriginContext.detect(originalTitle: "呪術廻戦", audioLanguage: "jpn", audioTitle: "Japanese") ==
            SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .japanese))
        #expect(SubtitleMediaOriginContext.detect(originalTitle: "東京物語", audioLanguage: "jpn", audioTitle: nil) ==
            SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .japanese))
        #expect(SubtitleMediaOriginContext.detect(originalTitle: "七人の侍", audioLanguage: "jpn", audioTitle: nil) ==
            SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .japanese))

        #expect(SubtitleMediaOriginContext.detect(originalTitle: "盗梦空间", audioLanguage: "eng", audioTitle: "English") ==
            SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .english))
        #expect(SubtitleMediaOriginContext.detect(originalTitle: "Infernal Affairs", audioLanguage: "yue", audioTitle: "粤语") ==
            SubtitleMediaOriginContext(isChineseOriginal: true, preferredForeignBucket: nil))
        #expect(SubtitleMediaOriginContext.detect(originalTitle: "Inception", audioLanguage: "chi", audioTitle: "中配") ==
            SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: nil))
    }

    @Test func secondaryStrictlyMatchesPlayingAudioLanguageOrStaysOff() {
        // Japanese audio with only Chinese + English subtitles -> no Japanese subtitle, so secondary MUST be nil
        let jpOrigin = SubtitleMediaOriginContext.detect(originalTitle: "進撃の巨人", audioLanguage: "jpn", audioTitle: "Japanese")
        let cnEnOnly = [tr("0", "chi", "简体中文"), tr("1", "eng", "English")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: cnEnOnly, origin: jpOrigin).secondaryIndex == nil)

        // French audio with only Chinese + English subtitles -> no French subtitle, secondary MUST be nil
        let frOrigin = SubtitleMediaOriginContext.detect(originalTitle: "Amélie", audioLanguage: "fra", audioTitle: "French")
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: cnEnOnly, origin: frOrigin).secondaryIndex == nil)

        // Japanese anime playing English dub audio -> matches English over Japanese
        let jpWithEnDub = SubtitleMediaOriginContext.detect(originalTitle: "進撃の巨人", audioLanguage: "eng", audioTitle: "English")
        let cnJpEn = [tr("0", "chi", "简体中文"), tr("1", "jpn", "日本語"), tr("2", "eng", "English")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: cnJpEn, origin: jpWithEnDub).secondaryIndex == 2)
        let cnJpOnly = [tr("0", "chi", "简体中文"), tr("1", "jpn", "日本語")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: cnJpOnly, origin: jpWithEnDub).secondaryIndex == nil)

        // Unbucketed explicit foreign audio (Polish "pol") -> nil if no Polish sub, matches "pol" if present
        let plOrigin = SubtitleMediaOriginContext.detect(originalTitle: "Ida", audioLanguage: "pol", audioTitle: nil)
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: cnEnOnly, origin: plOrigin).secondaryIndex == nil)
        let cnEnPl = [tr("0", "chi", "简体中文"), tr("1", "eng", "English"), tr("2", "pol", "Polski")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: cnEnPl, origin: plOrigin).secondaryIndex == 2)

        // Untagged "mis" audio on English series episode inheriting parent series originalTitle ("The Offer")
        let offerOrigin = SubtitleMediaOriginContext.detect(originalTitle: "The Offer", audioLanguage: "mis", audioTitle: nil)
        let offerTracks = [tr("2", "chi", "Simplified", def: true), tr("3", "chi", "Traditional"), tr("4", "eng", "eng")]
        let offerPlan = SubtitleTrackMatcher.defaultSelectionPlan(in: offerTracks, origin: offerOrigin)
        #expect(offerPlan.primaryIndex == 0 && offerPlan.secondaryIndex == 2)

        let epStub = EmbyItem(id: "ep9", name: "第 9 集", originalTitle: nil, type: "Episode", seriesId: "tv1", seriesName: "参与其中")
        #expect(epStub.withOriginalTitleFallback("The Offer").originalTitle == "The Offer")
        #expect(epStub.withOriginalTitleFallback("The Offer").withOriginalTitleFallback("Ignored").originalTitle == "The Offer")
    }

    @Test func originAndSecondaryPickArabicHindiAndNordicOverEnglish() {
        let arOrigin = SubtitleMediaOriginContext.detect(originalTitle: "کفرناحوم", audioLanguage: "ara", audioTitle: nil)
        #expect(arOrigin == SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .arabic))
        let arTracks = [tr("0", "eng", "English"), tr("1", "ara", "Arabic"), tr("2", "chi", "简体中文")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: arTracks, origin: arOrigin).secondaryIndex == 1)

        let hiOrigin = SubtitleMediaOriginContext.detect(originalTitle: "दंगल", audioLanguage: "hin", audioTitle: nil)
        #expect(hiOrigin == SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .hindi))
        let hiTracks = [tr("0", "eng", "English"), tr("1", "hin", "Hindi"), tr("2", "chi", "简体中文")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: hiTracks, origin: hiOrigin).secondaryIndex == 1)

        let daOrigin = SubtitleMediaOriginContext.detect(originalTitle: "Druk", audioLanguage: "dan", audioTitle: nil)
        #expect(daOrigin == SubtitleMediaOriginContext(isChineseOriginal: false, preferredForeignBucket: .danish))
        let daTracks = [tr("0", "eng", "English"), tr("1", "dan", "Danish"), tr("2", "chi", "简体中文")]
        #expect(SubtitleTrackMatcher.defaultSelectionPlan(in: daTracks, origin: daOrigin).secondaryIndex == 1)
    }

    @Test func wordBoundaryShortCodesAvoidFalsePositivesAndSupportVariants() {
        #expect(SubtitleLanguageBucket.detect(language: "eng", title: "Desc Subtitles") == .english)
        #expect(SubtitleLanguageBucket.detect(language: "eng", title: "Architect") == .english)
        #expect(SubtitleLanguageBucket.detect(language: "deu", title: "Nacht") == .german)
        #expect(SubtitleLanguageBucket.detect(language: "deu", title: "Sechs") == .german)
        #expect(!SubtitleTrackMatcher.needsAutoSimplified(language: "deu", title: "Nacht", codec: "srt"))
        #expect(!SubtitleTrackMatcher.needsAutoSimplified(language: "eng", title: "Architect", codec: "srt"))

        #expect(SubtitleLanguageBucket.detect(language: "zh-SG", title: nil) == .simplifiedChinese)
        #expect(SubtitleLanguageBucket.detect(language: "zh_mo", title: nil) == .traditionalChinese)
        #expect(SubtitleLanguageBucket.detect(language: "und", title: "SC") == .simplifiedChinese)
        #expect(SubtitleLanguageBucket.detect(language: "chi", title: "TC") == .traditionalChinese)
        #expect(SubtitleLanguageBucket.detect(language: "chi", title: "GB") == .simplifiedChinese)

        for bi in ["sc&jp", "tc&jp", "sc/en", "tc/en", "简中/英", "简/英", "繁/英", "繁中/日", "中/英", "繁中英", "繁韓"] {
            #expect(SubtitleTrackMatcher.isBilingualTrack(language: "und", title: bi))
        }
    }

    @Test func commentarySDHAndSignsSongsFiltering() {
        let enOrigin = SubtitleMediaOriginContext.detect(originalTitle: "Inception", audioLanguage: "eng", audioTitle: "English")
        let tracks = [
            tr("0", "chi", "简英 评述"),
            tr("1", "chi", "Signs & Songs"),
            tr("2", "chi", "简体中文"),
            tr("3", "eng", "CCTV News"),
            tr("4", "eng", "English (HI)"),
            tr("5", "eng", "English OP/ED")
        ]
        let plan = SubtitleTrackMatcher.defaultSelectionPlan(in: tracks, origin: enOrigin)
        #expect(plan.primaryIndex == 2)
        #expect(plan.secondaryIndex == 3)
        #expect(!plan.primaryIsBilingual)

        let jpOrigin = SubtitleMediaOriginContext.detect(originalTitle: "進撃の巨人", audioLanguage: "jpn", audioTitle: nil)
        let jpTracks = [tr("0", "chi", "简日 解説"), tr("1", "chi", "OP/ED Lyrics"), tr("2", "chi", "简体中文"), tr("3", "jpn", "日本語")]
        let jpPlan = SubtitleTrackMatcher.defaultSelectionPlan(in: jpTracks, origin: jpOrigin)
        #expect(jpPlan.primaryIndex == 2 && jpPlan.secondaryIndex == 3)
    }

    @Test func mediaStreamHearingImpairedDecodingAndLabel() throws {
        let json = #"{"Index":3,"Type":"Subtitle","Codec":"subrip","Language":"eng","DisplayTitle":"English","IsHearingImpaired":true}"#
        let stream = try JSONDecoder().decode(MediaStream.self, from: Data(json.utf8))
        #expect(stream.isHearingImpaired == true)
        #expect(stream.readableLabel == "English · SDH")

        let alreadySDH = MediaStream(index: 4, type: "Subtitle", codec: "subrip", language: "eng", displayTitle: "English (SDH)", isHearingImpaired: true)
        #expect(alreadySDH.readableLabel == "English (SDH)")
    }

    @Test func offlineSubtitleAssetBackwardCompatibleCodable() throws {
        let legacyJSON = #"{"name":"简体中文","localFileName":"movie.1.chs.srt","streamIndex":2,"codec":"srt"}"#
        let legacy = try JSONDecoder().decode(OfflineSubtitleAsset.self, from: Data(legacyJSON.utf8))
        #expect(legacy.language == nil)
        #expect(legacy.isExternal == true)

        let modern = OfflineSubtitleAsset(name: "Subtitles", localFileName: "movie.1.srt", streamIndex: 3, codec: "srt", language: "chi", isExternal: false)
        let roundTrip = try JSONDecoder().decode(OfflineSubtitleAsset.self, from: JSONEncoder().encode(modern))
        #expect(roundTrip.language == "chi")
        #expect(roundTrip.isExternal == false)
    }

    @Test func activeSubtitleStatusResolutionAndFormatting() {
        let off = ActiveSubtitleStatus.resolve(primary: nil, secondary: nil)
        #expect(off == .off)
        #expect(!off.isActive)
        #expect(off.modeBadgeText == "已关闭")
        #expect(off.menuStatusLines == ["已关闭字幕"])
        #expect(off.hudTooltipText == "字幕选择 · 已关闭")
        #expect(off.synthesisCaption == nil)

        let singleTrack = ActiveSubtitleTrackSummary(label: "简体中文", badge: "ASS", isBilingual: false)
        let single = ActiveSubtitleStatus.resolve(primary: singleTrack, secondary: nil)
        #expect(single.isActive)
        #expect(!single.isDualSynthesized)
        #expect(single.modeBadgeText == "单字幕")
        #expect(single.menuStatusLines == ["单字幕: 简体中文 [ASS]"])
        #expect(single.hudTooltipText == "字幕选择 · 简体中文")

        let bilingualTrack = ActiveSubtitleTrackSummary(label: "简英双语", badge: "PGS", isBilingual: true)
        let bilingual = ActiveSubtitleStatus.resolve(primary: bilingualTrack, secondary: nil)
        #expect(bilingual.modeBadgeText == "单轨双语")
        #expect(bilingual.menuStatusLines == ["单轨双语: 简英双语 [PGS]"])
        #expect(bilingual.hudTooltipText == "字幕选择 · 单轨双语: 简英双语")

        let secTrack = ActiveSubtitleTrackSummary(label: "English", badge: "外挂", isBilingual: false)
        let dualTop = ActiveSubtitleStatus.resolve(
            primary: singleTrack,
            secondary: secTrack,
            dualLayoutMode: 0,
            primaryOnTop: true
        )
        #expect(dualTop.isDualSynthesized)
        #expect(dualTop.modeBadgeText == "双字幕合成")
        #expect(dualTop.menuStatusLines == [
            "双字幕合成 (主 + 副)",
            "主: 简体中文 [ASS]",
            "副: English [外挂]"
        ])
        #expect(dualTop.hudTooltipText == "字幕选择 · 双字幕合成: 简体中文 + English")
        #expect(dualTop.synthesisCaption == "由主字幕（上）与副字幕（下）实时合成")

        let dualBottom = ActiveSubtitleStatus.resolve(
            primary: singleTrack,
            secondary: secTrack,
            dualLayoutMode: 0,
            primaryOnTop: false
        )
        #expect(dualBottom.synthesisCaption == "由副字幕（上）与主字幕（下）实时合成")

        let dualSplit = ActiveSubtitleStatus.resolve(
            primary: singleTrack,
            secondary: secTrack,
            dualLayoutMode: 1,
            primaryOnTop: true
        )
        #expect(dualSplit.synthesisCaption == "由主字幕（底部）与副字幕（顶部）实时合成")

        let secOnly = ActiveSubtitleStatus.resolve(primary: nil, secondary: secTrack)
        #expect(secOnly.isActive)
        #expect(!secOnly.isDualSynthesized)
        #expect(secOnly.modeBadgeText == "仅副字幕")
        #expect(secOnly.menuStatusLines == ["仅副字幕: English [外挂]"])
    }

    @Test("SubtitleMenuPartitioner keeps <= 5 tracks expanded in original order")
    func subtitleMenuPartitionerShortList() {
        let candidates = [
            SubtitleTrackCandidate(id: "0", language: "eng", title: "English", codec: "srt", isExternal: false, embyIndex: 0, avStreamIndex: 0),
            SubtitleTrackCandidate(id: "1", language: "chi", title: "中文 (简体)", codec: "srt", isExternal: false, embyIndex: 1, avStreamIndex: 1),
            SubtitleTrackCandidate(id: "2", language: "jpn", title: "日本語", codec: "srt", isExternal: false, embyIndex: 2, avStreamIndex: 2)
        ]
        let part = SubtitleMenuPartitioner.partition(candidates: candidates, selectedIndex: 2)
        #expect(part.expandedIndices == [0, 1, 2])
        #expect(part.overflowIndices.isEmpty)
    }

    @Test("SubtitleMenuPartitioner prioritizes selected, external, Chinese, English, Japanese/Korean and folds the rest")
    func subtitleMenuPartitionerLongList() {
        let candidates = [
            SubtitleTrackCandidate(id: "0", language: "eng", title: "English [SDH]", codec: "srt", isExternal: false, embyIndex: 0, avStreamIndex: 0),
            SubtitleTrackCandidate(id: "1", language: "chi", title: "中文 (简体)", codec: "srt", isExternal: false, embyIndex: 1, avStreamIndex: 1),
            SubtitleTrackCandidate(id: "2", language: "chi", title: "中文 (繁體)", codec: "srt", isExternal: false, embyIndex: 2, avStreamIndex: 2),
            SubtitleTrackCandidate(id: "3", language: "ara", title: "العربية", codec: "srt", isExternal: false, embyIndex: 3, avStreamIndex: 3),
            SubtitleTrackCandidate(id: "4", language: "deu", title: "Deutsch", codec: "srt", isExternal: false, embyIndex: 4, avStreamIndex: 4),
            SubtitleTrackCandidate(id: "5", language: "ita", title: "Italiano", codec: "srt", isExternal: false, embyIndex: 5, avStreamIndex: 5),
            SubtitleTrackCandidate(id: "6", language: "jpn", title: "日本語", codec: "srt", isExternal: false, embyIndex: 6, avStreamIndex: 6),
            SubtitleTrackCandidate(id: "7", language: "kor", title: "한국어", codec: "srt", isExternal: false, embyIndex: 7, avStreamIndex: 7),
            SubtitleTrackCandidate(id: "8", language: "vie", title: "Tiếng Việt", codec: "srt", isExternal: false, embyIndex: 8, avStreamIndex: 8)
        ]

        // Default selection on Simplified Chinese (index 1)
        let part1 = SubtitleMenuPartitioner.partition(candidates: candidates, selectedIndex: 1)
        #expect(part1.expandedIndices == [1, 2, 0, 6, 7])
        #expect(part1.overflowIndices == [3, 4, 5, 8])

        // Selecting Italian (index 5) pins it to the top of expanded
        let part2 = SubtitleMenuPartitioner.partition(candidates: candidates, selectedIndex: 5)
        #expect(part2.expandedIndices == [5, 1, 2, 0, 6])
        #expect(part2.overflowIndices == [3, 4, 7, 8])

        // External track is prioritized above embedded tracks (except currently selected)
        var withExternal = candidates
        withExternal.append(SubtitleTrackCandidate(id: "9", language: "fra", title: "Français", codec: "srt", isExternal: true, embyIndex: nil, avStreamIndex: nil))
        let part3 = SubtitleMenuPartitioner.partition(candidates: withExternal, selectedIndex: 1)
        #expect(part3.expandedIndices == [1, 9, 2, 0, 6])
        #expect(part3.overflowIndices == [3, 4, 5, 7, 8])
    }

    @Test("SubtitlePGSSuperResolution defaults, Codable round-trip, and legacy JSON compatibility")
    func pgsSuperResolutionDefaultsAndBackwardCompatDecoding() throws {
        let fresh = SubtitleStyleConfiguration()
        #expect(fresh.pgsSuperResolution == .off)
        #expect(SubtitlePGSSuperResolution.allCases == [.off, .standard, .enhanced])
        #expect(SubtitlePGSSuperResolution.off.rawValue == 0)
        #expect(SubtitlePGSSuperResolution.standard.rawValue == 1)
        #expect(SubtitlePGSSuperResolution.enhanced.rawValue == 2)

        for mode in SubtitlePGSSuperResolution.allCases {
            var style = SubtitleStyleConfiguration()
            style.pgsSuperResolution = mode
            let data = try JSONEncoder().encode(style)
            let decoded = try JSONDecoder().decode(SubtitleStyleConfiguration.self, from: data)
            #expect(decoded.pgsSuperResolution == mode)
            #expect(!mode.title.isEmpty)
            #expect(!mode.shortTitle.isEmpty)
        }

        // Legacy v2 JSON without pgsSuperResolution must decode cleanly to .off.
        let legacyJSON = #"{"schemaVersion":2,"scale":1.25,"verticalPositionPercent":88.0}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(SubtitleStyleConfiguration.self, from: legacyJSON)
        #expect(decodedLegacy.pgsSuperResolution == .off)
        #expect(decodedLegacy.scale == 1.25)
    }
}
