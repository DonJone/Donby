import Foundation
import Testing
@testable import DonbyCore

@Suite("Appearance & Theme Policy Tests")
struct AppearanceThemeTests {
    @Test func appearanceModeCasesOrderAndRawValues() {
        #expect(AppAppearanceMode.allCases == [.light, .lightFrosted, .dark, .darkFrosted, .auto])
        #expect(AppAppearanceMode(rawValue: "light") == .light)
        #expect(AppAppearanceMode(rawValue: "lightFrosted") == .lightFrosted)
        #expect(AppAppearanceMode(rawValue: "dark") == .dark)
        #expect(AppAppearanceMode(rawValue: "darkFrosted") == .darkFrosted)
        #expect(AppAppearanceMode(rawValue: "auto") == .auto)
        #expect(AppAppearanceMode(rawValue: "unknown_legacy") == nil)
    }

    @Test func frostedFlagsAndSurfaceResolution() {
        #expect(!AppAppearanceMode.light.isFrosted)
        #expect(AppAppearanceMode.lightFrosted.isFrosted)
        #expect(!AppAppearanceMode.dark.isFrosted)
        #expect(AppAppearanceMode.darkFrosted.isFrosted)
        #expect(!AppAppearanceMode.auto.isFrosted)

        #expect(AppAppearanceMode.light.resolvedSurface(systemIsDark: true) == .light)
        #expect(AppAppearanceMode.lightFrosted.resolvedSurface(systemIsDark: true) == .lightFrosted)
        #expect(AppAppearanceMode.dark.resolvedSurface(systemIsDark: false) == .dark)
        #expect(AppAppearanceMode.darkFrosted.resolvedSurface(systemIsDark: false) == .darkFrosted)

        // Auto maps macOS Light -> solid light, macOS Dark -> dark frosted
        #expect(AppAppearanceMode.auto.resolvedSurface(systemIsDark: false) == .light)
        #expect(AppAppearanceMode.auto.resolvedSurface(systemIsDark: true) == .darkFrosted)
    }

    @Test func surfaceStyleLightAndFrostedProperties() {
        #expect(DonbySurfaceStyle.light.isLight && !DonbySurfaceStyle.light.isFrosted)
        #expect(DonbySurfaceStyle.lightFrosted.isLight && DonbySurfaceStyle.lightFrosted.isFrosted)
        #expect(!DonbySurfaceStyle.dark.isLight && !DonbySurfaceStyle.dark.isFrosted)
        #expect(!DonbySurfaceStyle.darkFrosted.isLight && DonbySurfaceStyle.darkFrosted.isFrosted)
    }

    @Test func appearanceModeCodableRoundTripAndLocalizedTitles() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for mode in AppAppearanceMode.allCases {
            let data = try encoder.encode(mode)
            let decoded = try decoder.decode(AppAppearanceMode.self, from: data)
            #expect(decoded == mode)
            #expect(!mode.title.isEmpty)
        }
    }
}
