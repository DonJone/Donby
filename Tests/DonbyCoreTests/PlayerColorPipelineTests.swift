import Foundation
import Testing
@testable import DonbyCore

@Suite("PlayerColorPipelineState Tests")
struct PlayerColorPipelineTests {
    @Test func defaultsAndEnumDisplayTitlesMatchSpec() {
        let state = PlayerColorPipelineState()
        #expect(state.dynamicRange == .auto)
        #expect(state.dynamicRangeBoost == .off)
        #expect(state.colorMode == .original)
        #expect(state.textureMode == .off)
        #expect(state.textureStrength == .medium)
        #expect(state.isDefault)
        #expect(state.textureMenuValueTitle == "关闭")
        #expect(state.drawerSummary == "原盘映射")

        #expect(PlayerDynamicRangeTarget.allCases == [.auto, .dolbyVision, .hdr10, .sdr])
        #expect(PlayerDynamicRangeTarget.allCases.map(\.displayTitle) == ["自动", "Dolby Vision", "HDR10", "SDR"])

        #expect(PlayerDynamicRangeBoost.allCases == [.off, .low, .medium, .high])
        #expect(PlayerDynamicRangeBoost.allCases.map(\.displayTitle) == ["关闭", "低", "中", "高"])

        #expect(PlayerColorMode.allCases == [.original, .bright, .vivid, .cinemaWarm, .anime, .bwFilm, .highContrastBW])
        #expect(
            PlayerColorMode.allCases.map(\.displayTitle)
                == ["原盘映射", "明亮通透", "鲜明生动", "影院艳丽", "动漫绚彩", "黑白胶片", "高对比黑白"]
        )
        #expect(PlayerColorMode.vividColorModes == [.bright, .vivid, .cinemaWarm, .anime])
        #expect(PlayerColorMode.monochromeModes == [.bwFilm, .highContrastBW])

        #expect(PlayerTextureMode.allCases == [.off, .screen, .filmGrain])
        #expect(PlayerTextureMode.allCases.map(\.displayTitle) == ["关闭", "幕布纹理", "胶片颗粒"])

        #expect(PlayerTextureStrength.allCases == [.low, .medium, .high])
        #expect(PlayerTextureStrength.allCases.map(\.displayTitle) == ["低", "中", "高"])
    }

    @Test func dynamicRangeAvailabilityMatrixAcrossDoViHDRAndSDR() {
        // Dolby Vision source (with or without auxiliary HDR flag): all targets available
        for isHDR in [true, false] {
            #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.auto, isDolbyVision: true, isHDR: isHDR))
            #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.dolbyVision, isDolbyVision: true, isHDR: isHDR))
            #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.hdr10, isDolbyVision: true, isHDR: isHDR))
            #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.sdr, isDolbyVision: true, isHDR: isHDR))
        }

        // Standard HDR10 / HLG source: Dolby Vision disabled, HDR10/SDR/Auto enabled
        #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.auto, isDolbyVision: false, isHDR: true))
        #expect(!PlayerColorPipelineState.isDynamicRangeTargetAvailable(.dolbyVision, isDolbyVision: false, isHDR: true))
        #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.hdr10, isDolbyVision: false, isHDR: true))
        #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.sdr, isDolbyVision: false, isHDR: true))

        // SDR source: only Auto and SDR enabled
        #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.auto, isDolbyVision: false, isHDR: false))
        #expect(!PlayerColorPipelineState.isDynamicRangeTargetAvailable(.dolbyVision, isDolbyVision: false, isHDR: false))
        #expect(!PlayerColorPipelineState.isDynamicRangeTargetAvailable(.hdr10, isDolbyVision: false, isHDR: false))
        #expect(PlayerColorPipelineState.isDynamicRangeTargetAvailable(.sdr, isDolbyVision: false, isHDR: false))
    }

    @Test func sanitizedPreservesStateBeforeFirstFrameAndFallsBackUnsupportedDynamicRange() {
        let activeDoViState = PlayerColorPipelineState(
            dynamicRange: .dolbyVision,
            dynamicRangeBoost: .medium,
            colorMode: .highContrastBW,
            textureMode: .filmGrain,
            textureStrength: .high
        )

        // Line switch or episode transition before decoded video track is ready: keep untouched
        let pendingTrack = activeDoViState.sanitized(isDolbyVision: false, isHDR: false, hasVideoTrack: false)
        #expect(pendingTrack == activeDoViState)

        // Same-format Dolby Vision episode: keep dynamicRange and all other settings
        let doviKept = activeDoViState.sanitized(isDolbyVision: true, isHDR: true, hasVideoTrack: true)
        #expect(doviKept == activeDoViState)

        // Episode switch from Dolby Vision to HDR10: fallback dynamicRange to .auto, keep rest
        let doviToHDR = activeDoViState.sanitized(isDolbyVision: false, isHDR: true, hasVideoTrack: true)
        #expect(doviToHDR.dynamicRange == .auto)
        #expect(doviToHDR.dynamicRangeBoost == .medium)
        #expect(doviToHDR.colorMode == .highContrastBW)
        #expect(doviToHDR.textureMode == .filmGrain)
        #expect(doviToHDR.textureStrength == .high)

        // Episode switch from HDR10 to SDR: fallback .hdr10 to .auto, keep boost/color/texture
        let hdr10State = PlayerColorPipelineState(
            dynamicRange: .hdr10,
            dynamicRangeBoost: .low,
            colorMode: .bwFilm,
            textureMode: .screen,
            textureStrength: .low
        )
        let hdrToSDR = hdr10State.sanitized(isDolbyVision: false, isHDR: false, hasVideoTrack: true)
        #expect(hdrToSDR.dynamicRange == .auto)
        #expect(hdrToSDR.dynamicRangeBoost == .low)
        #expect(hdrToSDR.colorMode == .bwFilm)
        #expect(hdrToSDR.textureMode == .screen)
        #expect(hdrToSDR.textureStrength == .low)

        // HDR10 target on HDR10 episode remains intact
        #expect(hdr10State.sanitized(isDolbyVision: false, isHDR: true, hasVideoTrack: true) == hdr10State)

        // SDR target remains valid on every stream type
        let sdrTargetState = PlayerColorPipelineState(dynamicRange: .sdr, dynamicRangeBoost: .high)
        #expect(sdrTargetState.sanitized(isDolbyVision: true, isHDR: true, hasVideoTrack: true) == sdrTargetState)
        #expect(sdrTargetState.sanitized(isDolbyVision: false, isHDR: true, hasVideoTrack: true) == sdrTargetState)
        #expect(sdrTargetState.sanitized(isDolbyVision: false, isHDR: false, hasVideoTrack: true) == sdrTargetState)
    }

    @Test func textureStrengthMemoryDefaultFlagAndResetBehavior() {
        var state = PlayerColorPipelineState()

        // Changing remembered strength while texture mode is off still counts as default
        state.textureStrength = .high
        #expect(state.isDefault)
        #expect(state.textureMenuValueTitle == "关闭")
        #expect(state.drawerSummary == "原盘映射")

        // Enabling texture mode reuses remembered strength
        state.textureMode = .filmGrain
        #expect(!state.isDefault)
        #expect(state.textureMenuValueTitle == "胶片颗粒(高)")
        #expect(state.drawerSummary == "胶片颗粒(高)")

        // Turning texture mode off retains remembered strength internally and returns to default
        state.textureMode = .off
        #expect(state.textureStrength == .high)
        #expect(state.isDefault)
        #expect(state.textureMenuValueTitle == "关闭")
        #expect(state.drawerSummary == "原盘映射")

        // Mutating all stages then resetting restores all 5 fields including textureStrength == .medium
        state = PlayerColorPipelineState(
            dynamicRange: .sdr,
            dynamicRangeBoost: .high,
            colorMode: .bwFilm,
            textureMode: .screen,
            textureStrength: .low
        )
        #expect(!state.isDefault)
        state.resetToDefault()
        #expect(state == PlayerColorPipelineState())
        #expect(state.textureStrength == .medium)
        #expect(state.isDefault)
    }

    @Test func drawerSummaryJoinsModifiedStagesInStrictPipelineOrder() {
        #expect(PlayerColorPipelineState().drawerSummary == "原盘映射")
        #expect(PlayerColorPipelineState(dynamicRange: .sdr).drawerSummary == "SDR")
        #expect(PlayerColorPipelineState(dynamicRangeBoost: .low).drawerSummary == "提升(低)")
        #expect(PlayerColorPipelineState(superFrameMode: .fps60).drawerSummary == "超帧(光流超帧 · 60 fps)")
        #expect(
            PlayerColorPipelineState(superFrameEngine: .aiRIFE, superFrameTargetFPS: .fps60).drawerSummary
                == "超帧(AI 超帧 · 60 fps)"
        )
        #expect(PlayerColorPipelineState(colorMode: .bright).drawerSummary == "明亮通透")
        #expect(PlayerColorPipelineState(colorMode: .vivid).drawerSummary == "鲜明生动")
        #expect(PlayerColorPipelineState(colorMode: .cinemaWarm).drawerSummary == "影院艳丽")
        #expect(PlayerColorPipelineState(colorMode: .anime).drawerSummary == "动漫绚彩")
        #expect(PlayerColorPipelineState(colorMode: .bwFilm).drawerSummary == "黑白胶片")
        #expect(PlayerColorPipelineState(textureMode: .screen, textureStrength: .medium).drawerSummary == "幕布纹理(中)")

        let boostBWTexture = PlayerColorPipelineState(
            dynamicRange: .auto,
            dynamicRangeBoost: .medium,
            colorMode: .highContrastBW,
            textureMode: .screen,
            textureStrength: .medium
        )
        #expect(boostBWTexture.drawerSummary == "提升(中) · 高对比黑白 · 幕布纹理(中)")

        let hdrBW = PlayerColorPipelineState(
            dynamicRange: .hdr10,
            dynamicRangeBoost: .off,
            colorMode: .bwFilm,
            textureMode: .off,
            textureStrength: .high
        )
        #expect(hdrBW.drawerSummary == "HDR10 · 黑白胶片")

        let allStages = PlayerColorPipelineState(
            dynamicRange: .dolbyVision,
            dynamicRangeBoost: .high,
            colorMode: .highContrastBW,
            textureMode: .filmGrain,
            textureStrength: .low,
            superFrameMode: .fps120
        )
        #expect(allStages.drawerSummary == "Dolby Vision · 提升(高) · 超帧(光流超帧 · 120 fps) · 高对比黑白 · 胶片颗粒(低)")
        #expect(allStages.textureMenuValueTitle == "胶片颗粒(低)")
    }

    @Test func superFrameEngineAndTargetFPSMetadataAndOrder() throws {
        // .aiRIFE must appear above .opticalFlow in CaseIterable order.
        #expect(PlayerSuperFrameEngine.allCases == [.off, .aiRIFE, .opticalFlow])
        #expect(PlayerSuperFrameEngine.off.rawValue == 0)
        #expect(PlayerSuperFrameEngine.aiRIFE.rawValue == 1)
        #expect(PlayerSuperFrameEngine.opticalFlow.rawValue == 2)
        #expect(PlayerSuperFrameEngine.off.localizationKey == "player.superFrame.off")
        #expect(PlayerSuperFrameEngine.aiRIFE.localizationKey == "player.superFrame.engine.aiRIFE")
        #expect(PlayerSuperFrameEngine.opticalFlow.localizationKey == "player.superFrame.engine.opticalFlow")
        #expect(PlayerSuperFrameEngine.off.defaultChineseTitle == "关闭")
        #expect(PlayerSuperFrameEngine.aiRIFE.defaultChineseTitle == "AI 超帧 (RIFE)")
        #expect(PlayerSuperFrameEngine.opticalFlow.defaultChineseTitle == "光流超帧")
        #expect(PlayerSuperFrameEngine.allCases.map(\.displayTitle) == ["关闭", "AI 超帧 (RIFE)", "光流超帧"])

        #expect(PlayerSuperFrameTargetFPS.allCases == [.fps60, .fps120])
        #expect(PlayerSuperFrameTargetFPS.fps60.rawValue == 1)
        #expect(PlayerSuperFrameTargetFPS.fps120.rawValue == 2)
        #expect(PlayerSuperFrameTargetFPS.fps60.fpsValue == 60)
        #expect(PlayerSuperFrameTargetFPS.fps120.fpsValue == 120)
        #expect(PlayerSuperFrameTargetFPS.fps60.superFrameMode == .fps60)
        #expect(PlayerSuperFrameTargetFPS.fps120.superFrameMode == .fps120)
        #expect(PlayerSuperFrameTargetFPS.fps60.localizationKey == "player.superFrame.fps60")
        #expect(PlayerSuperFrameTargetFPS.fps120.localizationKey == "player.superFrame.fps120")
        #expect(PlayerSuperFrameTargetFPS.fps60.displayTitle == "60 fps")
        #expect(PlayerSuperFrameTargetFPS.fps120.displayTitle == "120 fps")

        let encodedEngine = try JSONEncoder().encode(PlayerSuperFrameEngine.aiRIFE)
        let decodedEngine = try JSONDecoder().decode(PlayerSuperFrameEngine.self, from: encodedEngine)
        #expect(decodedEngine == .aiRIFE)

        let encodedFPS = try JSONEncoder().encode(PlayerSuperFrameTargetFPS.fps120)
        let decodedFPS = try JSONDecoder().decode(PlayerSuperFrameTargetFPS.self, from: encodedFPS)
        #expect(decodedFPS == .fps120)
    }

    @Test func superFrameModeBridgeTargetFPSMemoryAndReset() {
        var state = PlayerColorPipelineState()
        #expect(state.superFrameEngine == .off)
        #expect(state.superFrameTargetFPS == .fps60)
        #expect(state.superFrameMode == .off)
        #expect(state.isDefault)

        // Changing target FPS while engine is .off still counts as default.
        state.superFrameTargetFPS = .fps120
        #expect(state.superFrameEngine == .off)
        #expect(state.superFrameMode == .off)
        #expect(state.isDefault)

        // Turning on via legacy superFrameMode promotes .off -> .opticalFlow.
        state.superFrameMode = .fps60
        #expect(state.superFrameEngine == .opticalFlow)
        #expect(state.superFrameTargetFPS == .fps60)
        #expect(state.superFrameMode == .fps60)
        #expect(!state.isDefault)

        // Switching FPS via superFrameMode while .aiRIFE preserves .aiRIFE engine.
        state.superFrameEngine = .aiRIFE
        state.superFrameMode = .fps120
        #expect(state.superFrameEngine == .aiRIFE)
        #expect(state.superFrameTargetFPS == .fps120)
        #expect(state.superFrameMode == .fps120)

        // Turning off via superFrameMode remembers .fps120 internally and restores isDefault.
        state.superFrameMode = .off
        #expect(state.superFrameEngine == .off)
        #expect(state.superFrameTargetFPS == .fps120)
        #expect(state.isDefault)

        // Backwards-compatible init mapping.
        let legacyInit = PlayerColorPipelineState(superFrameMode: .fps120)
        #expect(legacyInit.superFrameEngine == .opticalFlow)
        #expect(legacyInit.superFrameTargetFPS == .fps120)
        #expect(legacyInit.superFrameMode == .fps120)

        // resetToDefault clears both engine and remembered target FPS.
        var dirty = PlayerColorPipelineState(superFrameEngine: .aiRIFE, superFrameTargetFPS: .fps120)
        dirty.resetToDefault()
        #expect(dirty.superFrameEngine == .off)
        #expect(dirty.superFrameTargetFPS == .fps60)
        #expect(dirty.isDefault)
    }

    @Test func sanitizedDowngradesAIWhenIncapableAndDisablesWhenNoSuperFrame() {
        let ai120 = PlayerColorPipelineState(
            dynamicRange: .auto,
            dynamicRangeBoost: .low,
            superFrameEngine: .aiRIFE,
            superFrameTargetFPS: .fps120
        )

        // Both capable -> preserved.
        let kept = ai120.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: true,
            aiSuperFrameCapable: true
        )
        #expect(kept.superFrameEngine == .aiRIFE)
        #expect(kept.superFrameTargetFPS == .fps120)

        // Super Frame capable, AI incapable -> downgrades .aiRIFE to .opticalFlow, keeps 120 fps.
        let downgraded = ai120.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: true,
            aiSuperFrameCapable: false
        )
        #expect(downgraded.superFrameEngine == .opticalFlow)
        #expect(downgraded.superFrameTargetFPS == .fps120)
        #expect(downgraded.superFrameMode == .fps120)

        // Super Frame incapable -> forces .off, preserves target FPS.
        let disabled = ai120.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            superFrameCapable: false,
            aiSuperFrameCapable: true
        )
        #expect(disabled.superFrameEngine == .off)
        #expect(disabled.superFrameTargetFPS == .fps120)

        // No video track -> forces .off.
        let noTrack = ai120.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: false,
            superFrameCapable: true,
            aiSuperFrameCapable: true
        )
        #expect(noTrack.superFrameEngine == .off)
    }

    @Test func superFrameMenuSummaryCoversAllEngineAndCapabilityStates() {
        let offState = PlayerColorPipelineState(superFrameEngine: .off, superFrameTargetFPS: .fps120)
        #expect(offState.superFrameMenuSummary(aiModelReady: true, aiCapable: true) == "关闭")
        #expect(offState.superFrameMenuSummary(aiModelReady: false, aiCapable: false) == "关闭")

        let opticalState = PlayerColorPipelineState(superFrameEngine: .opticalFlow, superFrameTargetFPS: .fps60)
        #expect(opticalState.superFrameMenuSummary(aiModelReady: true, aiCapable: true) == "光流超帧 · 60 fps")
        #expect(opticalState.superFrameMenuSummary(aiModelReady: false, aiCapable: false) == "光流超帧 · 60 fps")

        let aiState = PlayerColorPipelineState(superFrameEngine: .aiRIFE, superFrameTargetFPS: .fps120)
        #expect(aiState.superFrameMenuSummary(aiModelReady: true, aiCapable: true) == "AI 超帧 · 120 fps")
        #expect(aiState.superFrameMenuSummary(aiModelReady: false, aiCapable: true) == "光流 · 120 fps")
        #expect(aiState.superFrameMenuSummary(aiModelReady: true, aiCapable: false) == "光流超帧 · 120 fps")
        #expect(aiState.superFrameMenuSummary(aiModelReady: false, aiCapable: false) == "光流超帧 · 120 fps")
    }

    @Test func enhancementPreferencesSuperFrameEngineRoundTripAndDefensiveLoad() {
        let suiteName = "com.don.Donby.test.sfEngine.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlayerEnhancementPreferences.superFrameEngineDefaultKey == "donby.superFrameEngineDefault.v1")
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .off)

        PlayerEnhancementPreferences.saveDefaultSuperFrameEngine(.aiRIFE, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .aiRIFE)

        PlayerEnhancementPreferences.saveDefaultSuperFrameEngine(.opticalFlow, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .opticalFlow)

        PlayerEnhancementPreferences.saveDefaultSuperFrameEngine(.off, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .off)

        // Corrupt / out-of-range stored values fall back safely to .off.
        defaults.set(99, forKey: PlayerEnhancementPreferences.superFrameEngineDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .off)

        defaults.set(-1, forKey: PlayerEnhancementPreferences.superFrameEngineDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .off)

        defaults.set("invalid", forKey: PlayerEnhancementPreferences.superFrameEngineDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperFrameEngine(from: defaults) == .off)
    }

    @Test func superResolutionEngineAndAnime4KPresetMetadataAndCodable() throws {
        // .metalFX must appear above .anime4K in CaseIterable order.
        #expect(PlayerSuperResolutionEngine.allCases == [.off, .metalFX, .anime4K])
        #expect(PlayerSuperResolutionEngine.off.rawValue == 0)
        #expect(PlayerSuperResolutionEngine.metalFX.rawValue == 1)
        #expect(PlayerSuperResolutionEngine.anime4K.rawValue == 2)
        #expect(PlayerSuperResolutionEngine.allCases.map(\.id) == [0, 1, 2])
        #expect(PlayerSuperResolutionEngine.off.localizationKey == "player.superResolution.off")
        #expect(PlayerSuperResolutionEngine.metalFX.localizationKey == "player.superResolution.engine.metalFX")
        #expect(PlayerSuperResolutionEngine.anime4K.localizationKey == "player.superResolution.engine.anime4K")
        #expect(PlayerSuperResolutionEngine.off.defaultChineseTitle == "关闭")
        #expect(PlayerSuperResolutionEngine.metalFX.defaultChineseTitle == "Apple MetalFX")
        #expect(PlayerSuperResolutionEngine.anime4K.defaultChineseTitle == "Anime4K")
        #expect(PlayerSuperResolutionEngine.allCases.map(\.displayTitle) == ["关闭", "Apple MetalFX", "Anime4K"])

        #expect(PlayerAnime4KPreset.allCases == [.modeA, .modeB, .modeC])
        #expect(PlayerAnime4KPreset.modeA.rawValue == 0)
        #expect(PlayerAnime4KPreset.modeB.rawValue == 1)
        #expect(PlayerAnime4KPreset.modeC.rawValue == 2)
        #expect(PlayerAnime4KPreset.allCases.map(\.id) == [0, 1, 2])
        #expect(PlayerAnime4KPreset.modeA.localizationKey == "player.superResolution.anime4K.modeA")
        #expect(PlayerAnime4KPreset.modeB.localizationKey == "player.superResolution.anime4K.modeB")
        #expect(PlayerAnime4KPreset.modeC.localizationKey == "player.superResolution.anime4K.modeC")
        #expect(PlayerAnime4KPreset.modeA.shortLocalizationKey == "player.superResolution.anime4K.modeA.short")
        #expect(PlayerAnime4KPreset.modeB.shortLocalizationKey == "player.superResolution.anime4K.modeB.short")
        #expect(PlayerAnime4KPreset.modeC.shortLocalizationKey == "player.superResolution.anime4K.modeC.short")
        #expect(PlayerAnime4KPreset.allCases.map(\.defaultChineseTitle) == ["模式 A (锐利还原)", "模式 B (柔和均衡)", "模式 C (降噪超分)"])
        #expect(PlayerAnime4KPreset.allCases.map(\.defaultChineseShortTitle) == ["模式 A", "模式 B", "模式 C"])
        #expect(PlayerAnime4KPreset.allCases.map(\.displayTitle) == ["模式 A (锐利还原)", "模式 B (柔和均衡)", "模式 C (降噪超分)"])
        #expect(PlayerAnime4KPreset.allCases.map(\.shortDisplayTitle) == ["模式 A", "模式 B", "模式 C"])

        for engine in PlayerSuperResolutionEngine.allCases {
            let encoded = try JSONEncoder().encode(engine)
            let decoded = try JSONDecoder().decode(PlayerSuperResolutionEngine.self, from: encoded)
            #expect(decoded == engine)
        }
        for preset in PlayerAnime4KPreset.allCases {
            let encoded = try JSONEncoder().encode(preset)
            let decoded = try JSONDecoder().decode(PlayerAnime4KPreset.self, from: encoded)
            #expect(decoded == preset)
        }
    }

    @Test func superResolutionDefaultFlagPresetMemoryAndReset() {
        var state = PlayerColorPipelineState()
        #expect(state.superResolutionEngine == .off)
        #expect(state.anime4KPreset == .modeA)
        #expect(state.isDefault)

        // Changing remembered Anime4K preset while engine is .off still counts as default.
        state.anime4KPreset = .modeC
        #expect(state.isDefault)
        #expect(state.drawerSummary == "原盘映射")

        // Enabling MetalFX or Anime4K makes isDefault false.
        state.superResolutionEngine = .metalFX
        #expect(!state.isDefault)
        #expect(state.anime4KPreset == .modeC)

        state.superResolutionEngine = .anime4K
        #expect(!state.isDefault)
        #expect(state.anime4KPreset == .modeC)

        // Turning off preserves remembered preset and restores isDefault.
        state.superResolutionEngine = .off
        #expect(state.anime4KPreset == .modeC)
        #expect(state.isDefault)

        // resetToDefault resets both superResolutionEngine and anime4KPreset.
        var dirty = PlayerColorPipelineState(superResolutionEngine: .anime4K, anime4KPreset: .modeC)
        dirty.resetToDefault()
        #expect(dirty.superResolutionEngine == .off)
        #expect(dirty.anime4KPreset == .modeA)
        #expect(dirty.isDefault)
    }

    @Test func sanitizedHandlesSuperResolutionCapabilitiesWithoutCrossEngineFallback() {
        let metalFXState = PlayerColorPipelineState(
            superResolutionEngine: .metalFX,
            anime4KPreset: .modeC
        )
        let anime4KState = PlayerColorPipelineState(
            superResolutionEngine: .anime4K,
            anime4KPreset: .modeB
        )

        // No video track -> forces .off and preserves remembered anime4KPreset.
        let metalFXNoTrack = metalFXState.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: false,
            metalFXCapable: true,
            anime4KCapable: true
        )
        #expect(metalFXNoTrack.superResolutionEngine == .off)
        #expect(metalFXNoTrack.anime4KPreset == .modeC)

        let anime4KNoTrack = anime4KState.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: false,
            metalFXCapable: true,
            anime4KCapable: true
        )
        #expect(anime4KNoTrack.superResolutionEngine == .off)
        #expect(anime4KNoTrack.anime4KPreset == .modeB)

        // MetalFX incapable -> forces .off (NEVER silently converts .metalFX to .anime4K).
        let metalFXIncapable = metalFXState.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            metalFXCapable: false,
            anime4KCapable: true
        )
        #expect(metalFXIncapable.superResolutionEngine == .off)
        #expect(metalFXIncapable.anime4KPreset == .modeC)

        // MetalFX capable (even if Anime4K incapable) -> preserved.
        let metalFXCapable = metalFXState.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            metalFXCapable: true,
            anime4KCapable: false
        )
        #expect(metalFXCapable.superResolutionEngine == .metalFX)
        #expect(metalFXCapable.anime4KPreset == .modeC)

        // Anime4K incapable -> forces .off, preserves preset.
        let anime4KIncapable = anime4KState.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            metalFXCapable: true,
            anime4KCapable: false
        )
        #expect(anime4KIncapable.superResolutionEngine == .off)
        #expect(anime4KIncapable.anime4KPreset == .modeB)

        // Anime4K capable (even if MetalFX incapable) -> preserved.
        let anime4KCapable = anime4KState.sanitized(
            isDolbyVision: false,
            isHDR: false,
            hasVideoTrack: true,
            metalFXCapable: false,
            anime4KCapable: true
        )
        #expect(anime4KCapable.superResolutionEngine == .anime4K)
        #expect(anime4KCapable.anime4KPreset == .modeB)
    }

    @Test func superResolutionMenuSummaryAndDrawerSummaryFormatting() {
        let offState = PlayerColorPipelineState(superResolutionEngine: .off, anime4KPreset: .modeC)
        #expect(offState.superResolutionMenuSummary(metalFXCapable: true, anime4KCapable: true) == "关闭")
        #expect(offState.superResolutionMenuSummary(metalFXCapable: false, anime4KCapable: false) == "关闭")

        let metalFXState = PlayerColorPipelineState(superResolutionEngine: .metalFX, anime4KPreset: .modeB)
        #expect(metalFXState.superResolutionMenuSummary(metalFXCapable: true, anime4KCapable: false) == "MetalFX")
        #expect(metalFXState.superResolutionMenuSummary(metalFXCapable: false, anime4KCapable: true) == "关闭")
        #expect(metalFXState.drawerSummary == "超分(MetalFX)")

        let animeA = PlayerColorPipelineState(superResolutionEngine: .anime4K, anime4KPreset: .modeA)
        let animeB = PlayerColorPipelineState(superResolutionEngine: .anime4K, anime4KPreset: .modeB)
        let animeC = PlayerColorPipelineState(superResolutionEngine: .anime4K, anime4KPreset: .modeC)
        #expect(animeA.superResolutionMenuSummary(metalFXCapable: false, anime4KCapable: true) == "Anime4K · 模式 A")
        #expect(animeB.superResolutionMenuSummary(metalFXCapable: false, anime4KCapable: true) == "Anime4K · 模式 B")
        #expect(animeC.superResolutionMenuSummary(metalFXCapable: false, anime4KCapable: true) == "Anime4K · 模式 C")
        #expect(animeB.superResolutionMenuSummary(metalFXCapable: true, anime4KCapable: false) == "关闭")
        #expect(animeB.drawerSummary == "超分(Anime4K · 模式 B)")

        let fullPipeline = PlayerColorPipelineState(
            dynamicRange: .dolbyVision,
            dynamicRangeBoost: .high,
            colorMode: .highContrastBW,
            textureMode: .filmGrain,
            textureStrength: .low,
            superFrameEngine: .aiRIFE,
            superFrameTargetFPS: .fps120,
            superResolutionEngine: .anime4K,
            anime4KPreset: .modeC
        )
        #expect(
            fullPipeline.drawerSummary
                == "Dolby Vision · 提升(高) · 超帧(AI 超帧 · 120 fps) · 超分(Anime4K · 模式 C) · 高对比黑白 · 胶片颗粒(低)"
        )
    }

    @Test func enhancementPreferencesSuperResolutionRoundTripAndDefensiveLoad() {
        let suiteName = "com.don.Donby.test.srPrefs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let defaultPrefs = PlayerEnhancementPreferences()
        #expect(defaultPrefs.defaultSuperResolution == .off)
        #expect(defaultPrefs.defaultAnime4KPreset == .modeA)
        #expect(PerfBudgetGate.allowsSuperResolution() == PerfBudgetGate.allowsSuperFrame())

        #expect(PlayerEnhancementPreferences.superResolutionDefaultKey == "donby.superResolutionDefault.v1")
        #expect(PlayerEnhancementPreferences.anime4KPresetDefaultKey == "donby.anime4KPresetDefault.v1")
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .off)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeA)

        PlayerEnhancementPreferences.saveDefaultSuperResolution(.metalFX, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .metalFX)

        PlayerEnhancementPreferences.saveDefaultSuperResolution(.anime4K, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .anime4K)

        PlayerEnhancementPreferences.saveDefaultSuperResolution(.off, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .off)

        PlayerEnhancementPreferences.saveDefaultAnime4KPreset(.modeB, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeB)

        PlayerEnhancementPreferences.saveDefaultAnime4KPreset(.modeC, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeC)

        PlayerEnhancementPreferences.saveDefaultAnime4KPreset(.modeA, to: defaults)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeA)

        // Corrupt / out-of-range stored values fall back safely to .off / .modeA.
        defaults.set(99, forKey: PlayerEnhancementPreferences.superResolutionDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .off)

        defaults.set(-1, forKey: PlayerEnhancementPreferences.superResolutionDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .off)

        defaults.set("invalid", forKey: PlayerEnhancementPreferences.superResolutionDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultSuperResolution(from: defaults) == .off)

        defaults.set(99, forKey: PlayerEnhancementPreferences.anime4KPresetDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeA)

        defaults.set(-1, forKey: PlayerEnhancementPreferences.anime4KPresetDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeA)

        defaults.set("invalid", forKey: PlayerEnhancementPreferences.anime4KPresetDefaultKey)
        #expect(PlayerEnhancementPreferences.loadDefaultAnime4KPreset(from: defaults) == .modeA)
    }

    @Test func rememberedPipelineStateRoundTripsAllPipelineFields() {
        let suiteName = "com.don.Donby.test.remembered.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PlayerEnhancementPreferences.rememberedPipelineState(from: defaults) == PlayerColorPipelineState())

        var state = PlayerColorPipelineState()
        state.dynamicRange = .sdr
        state.dynamicRangeBoost = .high
        state.colorMode = .bright
        state.textureMode = .filmGrain
        state.textureStrength = .high
        state.superFrameEngine = .aiRIFE
        state.superFrameTargetFPS = .fps120
        state.superResolutionEngine = .anime4K
        state.anime4KPreset = .modeC
        PlayerEnhancementPreferences.saveRemembered(state, to: defaults)

        let restored = PlayerEnhancementPreferences.rememberedPipelineState(from: defaults)
        #expect(restored.dynamicRangeBoost == .high)
        #expect(restored.superFrameEngine == .aiRIFE)
        #expect(restored.superFrameTargetFPS == .fps120)
        #expect(restored.superResolutionEngine == .anime4K)
        #expect(restored.anime4KPreset == .modeC)
        #expect(restored.dynamicRange == .sdr)
        #expect(restored.colorMode == .bright)
        #expect(restored.textureMode == .filmGrain)
        #expect(restored.textureStrength == .high)

        // Unknown stored values fall back to defaults instead of trapping.
        defaults.set("bogus", forKey: PlayerEnhancementPreferences.colorModeDefaultKey)
        #expect(PlayerEnhancementPreferences.rememberedPipelineState(from: defaults).colorMode == .original)
        PlayerEnhancementPreferences.saveRemembered(state, to: defaults)

        // Target FPS is kept even while the engine is off.
        state.superFrameEngine = .off
        PlayerEnhancementPreferences.saveRemembered(state, to: defaults)
        let offRestored = PlayerEnhancementPreferences.rememberedPipelineState(from: defaults)
        #expect(offRestored.superFrameEngine == .off)
        #expect(offRestored.superFrameTargetFPS == .fps120)
    }
}
