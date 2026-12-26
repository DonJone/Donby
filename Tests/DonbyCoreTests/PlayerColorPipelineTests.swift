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

        #expect(PlayerColorMode.allCases == [.original, .bwFilm, .highContrastBW])
        #expect(PlayerColorMode.allCases.map(\.displayTitle) == ["原盘映射", "黑白胶片", "高对比黑白"])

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
        #expect(PlayerColorPipelineState(superFrameMode: .fps60).drawerSummary == "超帧(60 fps)")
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
        #expect(allStages.drawerSummary == "Dolby Vision · 提升(高) · 超帧(120 fps) · 高对比黑白 · 胶片颗粒(低)")
        #expect(allStages.textureMenuValueTitle == "胶片颗粒(低)")
    }
}
