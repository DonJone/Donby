import Foundation

/// Pure, stateless checks for whether current system conditions allow enabling GPU-intensive
/// player enhancements (currently: Super Frame motion interpolation). Foundation-only — no
/// Metal/AppKit/UIKit imports — so it is safe to call from any layer, including preference UI.
public enum PerfBudgetGate {
    /// `false` when the system is thermally throttled (`.serious`/`.critical`) or Low Power Mode
    /// is on. Super Frame's extra synthesis/warp passes are exactly the load that should back off
    /// first under either condition; callers should treat this as an additional gate on top of
    /// `PlayerColorPipelineState.sanitized(superFrameCapable:)`'s hardware-capability check, not a
    /// replacement for it.
    public static func allowsSuperFrame(processInfo: ProcessInfo = .processInfo) -> Bool {
        switch processInfo.thermalState {
        case .serious, .critical:
            return false
        case .nominal, .fair:
            break
        @unknown default:
            break
        }
        if processInfo.isLowPowerModeEnabled {
            return false
        }
        return true
    }

    public static func allowsSuperResolution(processInfo: ProcessInfo = .processInfo) -> Bool {
        allowsSuperFrame(processInfo: processInfo)
    }
}

/// Persisted (cross-session) defaults for player color/enhancement pipeline toggles.
///
/// Distinct from `PlayerColorPipelineState`, which is session-only and explicitly never
/// written to `UserDefaults`. This struct holds the *defaults* a new playback session should
/// start from. Values are stored as `UInt32` rawValues (not the enums' own rawValue types) so
/// the on-disk layout is stable and non-stringly-typed regardless of how the enums evolve.
/// All loads are defensive: a missing, out-of-range, or otherwise invalid stored value falls
/// back to `.off` rather than throwing or trapping.
public struct PlayerEnhancementPreferences: Sendable, Equatable {
    /// Stores `PlayerDynamicRangeBoost`'s default (HDR boost / SDR-to-HDR preset intensity).
    public static let hdrDefaultsKey = "donby.hdrDefaults.v1"
    /// Stores `PlayerSuperFrameMode`'s default.
    public static let superFrameDefaultKey = "donby.superFrameDefault.v1"
    /// Stores `PlayerSuperFrameEngine`'s default.
    public static let superFrameEngineDefaultKey = "donby.superFrameEngineDefault.v1"
    /// Stores `PlayerSuperResolutionEngine`'s default.
    public static let superResolutionDefaultKey = "donby.superResolutionDefault.v1"
    /// Stores `PlayerAnime4KPreset`'s default.
    public static let anime4KPresetDefaultKey = "donby.anime4KPresetDefault.v1"
    /// Stores `PlayerDynamicRangeTarget`'s default as its String rawValue.
    public static let dynamicRangeDefaultKey = "donby.dynamicRangeDefault.v1"
    /// Stores `PlayerColorMode`'s default as its String rawValue.
    public static let colorModeDefaultKey = "donby.colorModeDefault.v1"
    /// Stores `PlayerTextureMode`'s default as its String rawValue.
    public static let textureModeDefaultKey = "donby.textureModeDefault.v1"
    /// Stores `PlayerTextureStrength`'s default as its String rawValue.
    public static let textureStrengthDefaultKey = "donby.textureStrengthDefault.v1"

    public var defaultBoost: PlayerDynamicRangeBoost
    public var defaultSuperFrame: PlayerSuperFrameMode
    public var defaultSuperFrameEngine: PlayerSuperFrameEngine
    public var defaultSuperResolution: PlayerSuperResolutionEngine
    public var defaultAnime4KPreset: PlayerAnime4KPreset

    public init(
        defaultBoost: PlayerDynamicRangeBoost = .off,
        defaultSuperFrame: PlayerSuperFrameMode = .off,
        defaultSuperFrameEngine: PlayerSuperFrameEngine = .off,
        defaultSuperResolution: PlayerSuperResolutionEngine = .off,
        defaultAnime4KPreset: PlayerAnime4KPreset = .modeA
    ) {
        self.defaultBoost = defaultBoost
        self.defaultSuperFrame = defaultSuperFrame
        self.defaultSuperFrameEngine = defaultSuperFrameEngine
        self.defaultSuperResolution = defaultSuperResolution
        self.defaultAnime4KPreset = defaultAnime4KPreset
    }

    /// Ordinal mapping for `PlayerDynamicRangeBoost`, independent of its own (String) rawValue,
    /// so the persisted `UInt32` layout stays stable even if the enum's display-facing raw
    /// strings ever change.
    private static let boostOrdinals: [PlayerDynamicRangeBoost] = [.off, .low, .medium, .high]

    // MARK: - HDR / dynamic range boost default

    public static func loadDefaultBoost(from defaults: UserDefaults = .standard) -> PlayerDynamicRangeBoost {
        guard defaults.object(forKey: hdrDefaultsKey) != nil else { return .off }
        let stored = defaults.integer(forKey: hdrDefaultsKey)
        guard stored >= 0, stored < boostOrdinals.count else { return .off }
        return boostOrdinals[stored]
    }

    public static func saveDefaultBoost(_ boost: PlayerDynamicRangeBoost, to defaults: UserDefaults = .standard) {
        guard let ordinal = boostOrdinals.firstIndex(of: boost) else {
            defaults.set(0, forKey: hdrDefaultsKey)
            return
        }
        defaults.set(ordinal, forKey: hdrDefaultsKey)
    }

    // MARK: - Super Frame default

    public static func loadDefaultSuperFrame(from defaults: UserDefaults = .standard) -> PlayerSuperFrameMode {
        guard defaults.object(forKey: superFrameDefaultKey) != nil else { return .off }
        let stored = UInt32(exactly: defaults.integer(forKey: superFrameDefaultKey)) ?? .max
        // Migrate legacy `.high` (rawValue 3) seamlessly onto `.fps120`.
        if stored == 3 { return .fps120 }
        return PlayerSuperFrameMode(rawValue: stored) ?? .off
    }

    public static func saveDefaultSuperFrame(_ mode: PlayerSuperFrameMode, to defaults: UserDefaults = .standard) {
        defaults.set(Int(mode.rawValue), forKey: superFrameDefaultKey)
    }

    // MARK: - Super Frame engine default

    public static func loadDefaultSuperFrameEngine(from defaults: UserDefaults = .standard) -> PlayerSuperFrameEngine {
        guard defaults.object(forKey: superFrameEngineDefaultKey) != nil else { return .off }
        let stored = UInt32(exactly: defaults.integer(forKey: superFrameEngineDefaultKey)) ?? .max
        return PlayerSuperFrameEngine(rawValue: stored) ?? .off
    }

    public static func saveDefaultSuperFrameEngine(_ engine: PlayerSuperFrameEngine, to defaults: UserDefaults = .standard) {
        defaults.set(Int(engine.rawValue), forKey: superFrameEngineDefaultKey)
    }

    // MARK: - Super Resolution default

    public static func loadDefaultSuperResolution(from defaults: UserDefaults = .standard) -> PlayerSuperResolutionEngine {
        guard defaults.object(forKey: superResolutionDefaultKey) != nil else { return .off }
        let stored = UInt32(exactly: defaults.integer(forKey: superResolutionDefaultKey)) ?? .max
        return PlayerSuperResolutionEngine(rawValue: stored) ?? .off
    }

    public static func saveDefaultSuperResolution(_ engine: PlayerSuperResolutionEngine, to defaults: UserDefaults = .standard) {
        defaults.set(Int(engine.rawValue), forKey: superResolutionDefaultKey)
    }

    // MARK: - Anime4K preset default

    public static func loadDefaultAnime4KPreset(from defaults: UserDefaults = .standard) -> PlayerAnime4KPreset {
        guard defaults.object(forKey: anime4KPresetDefaultKey) != nil else { return .modeA }
        let stored = UInt32(exactly: defaults.integer(forKey: anime4KPresetDefaultKey)) ?? .max
        return PlayerAnime4KPreset(rawValue: stored) ?? .modeA
    }

    public static func saveDefaultAnime4KPreset(_ preset: PlayerAnime4KPreset, to defaults: UserDefaults = .standard) {
        defaults.set(Int(preset.rawValue), forKey: anime4KPresetDefaultKey)
    }

    // MARK: - Remembered session state

    /// Loads a String-backed enum default; a missing or unknown value returns `fallback`.
    private static func loadRaw<T: RawRepresentable>(_ key: String, from defaults: UserDefaults, fallback: T) -> T where T.RawValue == String {
        guard let raw = defaults.string(forKey: key), let value = T(rawValue: raw) else { return fallback }
        return value
    }

    /// Start state for a new player session: every pipeline field (dynamic range target,
    /// SDR-to-HDR boost, color mode, texture, Super Frame, Super Resolution) comes from the
    /// last user choice. Capability and source gates still run through
    /// `PlayerColorPipelineState.sanitized` after the first frame, for this session only.
    public static func rememberedPipelineState(from defaults: UserDefaults = .standard) -> PlayerColorPipelineState {
        let storedFPS = loadDefaultSuperFrame(from: defaults)
        return PlayerColorPipelineState(
            dynamicRange: loadRaw(dynamicRangeDefaultKey, from: defaults, fallback: PlayerDynamicRangeTarget.auto),
            dynamicRangeBoost: loadDefaultBoost(from: defaults),
            colorMode: loadRaw(colorModeDefaultKey, from: defaults, fallback: PlayerColorMode.original),
            textureMode: loadRaw(textureModeDefaultKey, from: defaults, fallback: PlayerTextureMode.off),
            textureStrength: loadRaw(textureStrengthDefaultKey, from: defaults, fallback: PlayerTextureStrength.medium),
            superFrameEngine: loadDefaultSuperFrameEngine(from: defaults),
            superFrameTargetFPS: storedFPS == .fps120 ? .fps120 : .fps60,
            superResolutionEngine: loadDefaultSuperResolution(from: defaults),
            anime4KPreset: loadDefaultAnime4KPreset(from: defaults)
        )
    }

    /// Persists the remembered fields of a user-edited state. Call only for user intent,
    /// never for capability sanitization, so a temporary downgrade does not erase the choice.
    public static func saveRemembered(_ state: PlayerColorPipelineState, to defaults: UserDefaults = .standard) {
        saveDefaultBoost(state.dynamicRangeBoost, to: defaults)
        defaults.set(state.dynamicRange.rawValue, forKey: dynamicRangeDefaultKey)
        defaults.set(state.colorMode.rawValue, forKey: colorModeDefaultKey)
        defaults.set(state.textureMode.rawValue, forKey: textureModeDefaultKey)
        defaults.set(state.textureStrength.rawValue, forKey: textureStrengthDefaultKey)
        saveDefaultSuperFrameEngine(state.superFrameEngine, to: defaults)
        saveDefaultSuperFrame(state.superFrameTargetFPS.superFrameMode, to: defaults)
        saveDefaultSuperResolution(state.superResolutionEngine, to: defaults)
        saveDefaultAnime4KPreset(state.anime4KPreset, to: defaults)
    }
}
