import Foundation
import Security
import Testing
@testable import DonbyCore

@Suite("Platform & Multi-Arch Tests")
struct PlatformAndArchitectureTests {
    @Test func strictArchitectureAssetSelectionNeverCrossesCPUArch() throws {
        let dualArchReleaseJSON = """
        {
          "tag_name": "v2.1.3",
          "name": "v2.1.3",
          "body": "Dual-arch release",
          "html_url": "https://github.com/DonJone/Donby/releases/tag/v2.1.3",
          "prerelease": true,
          "draft": false,
          "assets": [
            {"name": "Donby-2.1.3-macOS-arm64.dmg", "browser_download_url": "https://example.com/arm64.dmg", "size": 1000},
            {"name": "Donby-2.1.3-macOS-arm64.app.zip", "browser_download_url": "https://example.com/arm64.app.zip", "size": 900},
            {"name": "Donby-2.1.3-macOS-x86_64.dmg", "browser_download_url": "https://example.com/x86_64.dmg", "size": 1100},
            {"name": "Donby-2.1.3-macOS-x86_64.app.zip", "browser_download_url": "https://example.com/x86_64.app.zip", "size": 950},
            {"name": "SHA256SUMS.txt", "browser_download_url": "https://example.com/SHA256SUMS.txt", "size": 128}
          ]
        }
        """.data(using: .utf8)!

        let x64Info = try AppVersionComparator.parseGitHubLatestRelease(data: dualArchReleaseJSON, preferredArch: "x86_64")
        #expect(x64Info.zipAsset?.name == "Donby-2.1.3-macOS-x86_64.app.zip")
        #expect(x64Info.dmgAsset?.name == "Donby-2.1.3-macOS-x86_64.dmg")

        let armInfo = try AppVersionComparator.parseGitHubLatestRelease(data: dualArchReleaseJSON, preferredArch: "arm64")
        #expect(armInfo.zipAsset?.name == "Donby-2.1.3-macOS-arm64.app.zip")
        #expect(armInfo.dmgAsset?.name == "Donby-2.1.3-macOS-arm64.dmg")

        let armOnlyReleaseJSON = """
        {
          "tag_name": "v2.1.3",
          "name": "v2.1.3",
          "body": "ARM64 only",
          "html_url": "https://github.com/DonJone/Donby/releases/tag/v2.1.3",
          "prerelease": false,
          "draft": false,
          "assets": [
            {"name": "Donby-2.1.3-macOS-arm64.dmg", "browser_download_url": "https://example.com/arm64.dmg", "size": 1000},
            {"name": "Donby-2.1.3-macOS-arm64.app.zip", "browser_download_url": "https://example.com/arm64.app.zip", "size": 900}
          ]
        }
        """.data(using: .utf8)!

        let x64OnArmOnly = try AppVersionComparator.parseGitHubLatestRelease(data: armOnlyReleaseJSON, preferredArch: "x86_64")
        #expect(x64OnArmOnly.zipAsset == nil)
        #expect(x64OnArmOnly.dmgAsset == nil)
        #expect(x64OnArmOnly.preferredUpdateAsset == nil)

        let universalReleaseJSON = """
        {
          "tag_name": "v2.1.3",
          "name": "v2.1.3",
          "body": "Universal",
          "html_url": "https://github.com/DonJone/Donby/releases/tag/v2.1.3",
          "prerelease": false,
          "draft": false,
          "assets": [
            {"name": "Donby-2.1.3-macOS-universal.app.zip", "browser_download_url": "https://example.com/universal.app.zip", "size": 1800}
          ]
        }
        """.data(using: .utf8)!

        let x64OnUniversal = try AppVersionComparator.parseGitHubLatestRelease(data: universalReleaseJSON, preferredArch: "x86_64")
        #expect(x64OnUniversal.zipAsset?.name == "Donby-2.1.3-macOS-universal.app.zip")
    }

    @Test func releasesListSkipsReleasesMissingTargetArchAssets() throws {
        let listJSON = """
        [
          {
            "tag_name": "v2.1.4",
            "name": "v2.1.4",
            "body": "ARM64 uploaded first",
            "html_url": "https://example.com/2.1.4",
            "prerelease": true,
            "draft": false,
            "assets": [
              {"name": "Donby-2.1.4-macOS-arm64.app.zip", "browser_download_url": "https://example.com/2.1.4-arm64.app.zip", "size": 900}
            ]
          },
          {
            "tag_name": "v2.1.3",
            "name": "v2.1.3",
            "body": "Both arches",
            "html_url": "https://example.com/2.1.3",
            "prerelease": true,
            "draft": false,
            "assets": [
              {"name": "Donby-2.1.3-macOS-arm64.app.zip", "browser_download_url": "https://example.com/2.1.3-arm64.app.zip", "size": 900},
              {"name": "Donby-2.1.3-macOS-x86_64.app.zip", "browser_download_url": "https://example.com/2.1.3-x86_64.app.zip", "size": 950}
            ]
          }
        ]
        """.data(using: .utf8)!

        let pickedForX64 = try AppVersionComparator.parseGitHubReleasesList(
            data: listJSON,
            preferredArch: "x86_64",
            includePrereleases: true
        )
        #expect(pickedForX64?.version == "2.1.3")
        #expect(pickedForX64?.zipAsset?.name == "Donby-2.1.3-macOS-x86_64.app.zip")

        let pickedForArm = try AppVersionComparator.parseGitHubReleasesList(
            data: listJSON,
            preferredArch: "arm64",
            includePrereleases: true
        )
        #expect(pickedForArm?.version == "2.1.4")
    }

    @Test func staticManifestSupportsMultiArchPlatformsAndRejectsMismatchedLegacy() throws {
        let multiArchManifest = """
        {
          "version": "2.1.3",
          "tag_name": "v2.1.3",
          "arch": "arm64",
          "dmg_name": "Donby-2.1.3-macOS-arm64.dmg",
          "dmg_size": 1000,
          "zip_name": "Donby-2.1.3-macOS-arm64.app.zip",
          "zip_size": 900,
          "platforms": {
            "arm64": {
              "dmg_name": "Donby-2.1.3-macOS-arm64.dmg",
              "dmg_size": 1000,
              "zip_name": "Donby-2.1.3-macOS-arm64.app.zip",
              "zip_size": 900
            },
            "x86_64": {
              "dmg_name": "Donby-2.1.3-macOS-x86_64.dmg",
              "dmg_size": 1100,
              "zip_name": "Donby-2.1.3-macOS-x86_64.app.zip",
              "zip_size": 950
            }
          }
        }
        """.data(using: .utf8)!

        let x64 = try AppVersionComparator.parseStaticManifestJSON(data: multiArchManifest, preferredArch: "x86_64")
        #expect(x64.zipAsset?.name == "Donby-2.1.3-macOS-x86_64.app.zip")
        #expect(x64.dmgAsset?.name == "Donby-2.1.3-macOS-x86_64.dmg")

        let legacyArmManifest = """
        {
          "version": "2.1.2",
          "tag_name": "v2.1.2",
          "arch": "arm64",
          "dmg_name": "Donby-2.1.2-macOS-arm64.dmg",
          "zip_name": "Donby-2.1.2-macOS-arm64.app.zip"
        }
        """.data(using: .utf8)!

        let x64OnLegacy = try AppVersionComparator.parseStaticManifestJSON(data: legacyArmManifest, preferredArch: "x86_64")
        #expect(x64OnLegacy.preferredUpdateAsset == nil)

        let preReleaseStatic = try AppVersionComparator.parseStaticManifestJSON(
            data: multiArchManifest,
            preferredArch: "arm64",
            titleOverride: "v2.1.3 (Pre-release)",
            isPrerelease: true
        )
        #expect(preReleaseStatic.isPrerelease == true)
        #expect(preReleaseStatic.name == "v2.1.3 (Pre-release)")
        #expect(preReleaseStatic.zipAsset?.name == "Donby-2.1.3-macOS-arm64.app.zip")
    }

    @Test func gitHubReleasesAtomFeedParsesPrereleaseAndStableEntriesInVersionOrder() {
        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>tag:github.com,2008:Repository/1482462629/v2.2.37</id>
            <link rel="alternate" type="text/html" href="https://github.com/DonJone/Donby/releases/tag/v2.2.37"/>
            <title>v2.2.37 (Pre-release)</title>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/1482462629/v2.2.38</id>
            <link rel="alternate" type="text/html" href="https://github.com/DonJone/Donby/releases/tag/v2.2.38"/>
            <title>v2.2.38 (Pre-release)</title>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/1482462629/v2.2.35</id>
            <link rel="alternate" type="text/html" href="https://github.com/DonJone/Donby/releases/tag/v2.2.35"/>
            <title>Christmas Eve Update</title>
          </entry>
        </feed>
        """.data(using: .utf8)!

        let entries = AppVersionComparator.parseGitHubReleasesAtomEntries(data: atomXML)
        #expect(entries.count == 3)
        #expect(entries[0].tagName == "v2.2.38")
        #expect(entries[0].isPrerelease == true)
        #expect(entries[1].tagName == "v2.2.37")
        #expect(entries[1].isPrerelease == true)
        #expect(entries[2].tagName == "v2.2.35")
        #expect(entries[2].title == "Christmas Eve Update")
        #expect(entries[2].isPrerelease == false)
    }

    @Test func machOHeaderArchitectureDetection() {
        func appendU32LE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8(v & 0xff))
            buf.append(UInt8((v >> 8) & 0xff))
            buf.append(UInt8((v >> 16) & 0xff))
            buf.append(UInt8((v >> 24) & 0xff))
        }
        func appendU32BE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8((v >> 24) & 0xff))
            buf.append(UInt8((v >> 16) & 0xff))
            buf.append(UInt8((v >> 8) & 0xff))
            buf.append(UInt8(v & 0xff))
        }

        var thinArm = Data()
        appendU32LE(&thinArm, 0xfeed_facf)
        appendU32LE(&thinArm, 0x0100_000c)
        #expect(DonbyAppInfo.machOHeaderSupportsArchitecture(headerBytes: thinArm, requiredArch: "arm64"))
        #expect(!DonbyAppInfo.machOHeaderSupportsArchitecture(headerBytes: thinArm, requiredArch: "x86_64"))

        var thinX64 = Data()
        appendU32LE(&thinX64, 0xfeed_facf)
        appendU32LE(&thinX64, 0x0100_0007)
        #expect(DonbyAppInfo.machOHeaderSupportsArchitecture(headerBytes: thinX64, requiredArch: "x86_64"))
        #expect(!DonbyAppInfo.machOHeaderSupportsArchitecture(headerBytes: thinX64, requiredArch: "arm64"))

        var universalFat = Data()
        appendU32BE(&universalFat, 0xcafe_babe)
        appendU32BE(&universalFat, 2)
        appendU32BE(&universalFat, 0x0100_0007)
        universalFat.append(Data(repeating: 0, count: 16))
        appendU32BE(&universalFat, 0x0100_000c)
        universalFat.append(Data(repeating: 0, count: 16))
        #expect(DonbyAppInfo.machOHeaderSupportsArchitecture(headerBytes: universalFat, requiredArch: "x86_64"))
        #expect(DonbyAppInfo.machOHeaderSupportsArchitecture(headerBytes: universalFat, requiredArch: "arm64"))
    }

    @Test func machOCompatibilityGuardRejectsNewerMinOSAndAcceptsOlderOrEqual() {
        func appendU32LE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8(v & 0xff)); buf.append(UInt8((v >> 8) & 0xff))
            buf.append(UInt8((v >> 16) & 0xff)); buf.append(UInt8((v >> 24) & 0xff))
        }
        func thinHeader(cpuType: UInt32, minOSCmd: UInt32, minOSValue: UInt32, isBuildVersion: Bool) -> Data {
            var d = Data()
            appendU32LE(&d, 0xfeed_facf) // MH_MAGIC_64
            appendU32LE(&d, cpuType)
            appendU32LE(&d, 0) // cpusubtype
            appendU32LE(&d, 2) // filetype
            appendU32LE(&d, 1) // ncmds
            let cmdsize: UInt32 = isBuildVersion ? 24 : 16
            appendU32LE(&d, cmdsize) // sizeofcmds
            appendU32LE(&d, 0) // flags
            appendU32LE(&d, 0) // reserved
            appendU32LE(&d, minOSCmd)
            appendU32LE(&d, cmdsize)
            if isBuildVersion {
                appendU32LE(&d, 1) // platform macOS
                appendU32LE(&d, minOSValue)
                appendU32LE(&d, minOSValue) // sdk (unused)
                appendU32LE(&d, 0) // ntools
            } else {
                appendU32LE(&d, minOSValue)
                appendU32LE(&d, 0) // sdk
            }
            return d
        }

        let host = (major: 15, minor: 8, patch: 3)
        let okMinOS: UInt32 = (15 << 16) | (0 << 8) | 0
        let badMinOS: UInt32 = (27 << 16) | (0 << 8) | 0
        let exactMinOS: UInt32 = (15 << 16) | (8 << 8) | 3

        let okThin = thinHeader(cpuType: 0x0100_000c, minOSCmd: 0x32, minOSValue: okMinOS, isBuildVersion: true)
        #expect(MachOCompatibilityGuard.minimumOSVersion(headerBytes: okThin, requiredArch: "arm64")?.major == 15)

        let badThin = thinHeader(cpuType: 0x0100_000c, minOSCmd: 0x32, minOSValue: badMinOS, isBuildVersion: true)
        let badParsed = MachOCompatibilityGuard.minimumOSVersion(headerBytes: badThin, requiredArch: "arm64")
        #expect(badParsed?.major == 27)
        let badCompatible = badParsed.map { ($0.major, $0.minor, $0.patch) <= (host.major, host.minor, host.patch) } ?? true
        #expect(!badCompatible)

        let legacyThin = thinHeader(cpuType: 0x0100_0007, minOSCmd: 0x24, minOSValue: exactMinOS, isBuildVersion: false)
        let legacyParsed = MachOCompatibilityGuard.minimumOSVersion(headerBytes: legacyThin, requiredArch: "x86_64")
        let exactCompatible = legacyParsed.map { ($0.major, $0.minor, $0.patch) <= (host.major, host.minor, host.patch) } ?? false
        #expect(exactCompatible)

        #expect(MachOCompatibilityGuard.minimumOSVersion(headerBytes: okThin, requiredArch: "x86_64") == nil)
    }

    @Test func machOCompatibilityGuardValidatesAppBundleAndNamesOffendingDylib() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-bundle-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let appURL = tmpDir.appendingPathComponent("Donby.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let frameworksDir = appURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: frameworksDir, withIntermediateDirectories: true)

        func appendU32LE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8(v & 0xff)); buf.append(UInt8((v >> 8) & 0xff))
            buf.append(UInt8((v >> 16) & 0xff)); buf.append(UInt8((v >> 24) & 0xff))
        }
        func thinData(minOSValue: UInt32) -> Data {
            var d = Data()
            appendU32LE(&d, 0xfeed_facf)
            appendU32LE(&d, 0x0100_000c)
            appendU32LE(&d, 0)
            appendU32LE(&d, 2)
            appendU32LE(&d, 1)
            appendU32LE(&d, 24)
            appendU32LE(&d, 0)
            appendU32LE(&d, 0)
            appendU32LE(&d, 0x32)
            appendU32LE(&d, 24)
            appendU32LE(&d, 1)
            appendU32LE(&d, minOSValue)
            appendU32LE(&d, minOSValue)
            appendU32LE(&d, 0)
            return d
        }

        let okMinOS: UInt32 = (15 << 16)
        let badMinOS: UInt32 = (27 << 16)
        try thinData(minOSValue: okMinOS).write(to: macOSDir.appendingPathComponent("Donby"))
        try thinData(minOSValue: badMinOS).write(to: frameworksDir.appendingPathComponent("libglib.dylib"))

        let result = MachOCompatibilityGuard.validateAppBundle(
            at: appURL, requiredArch: "arm64", host: (15, 8, 3)
        )
        #expect(!result.isCompatible)
        #expect(result.reason?.contains("libglib.dylib") == true)
    }

    @Test func machOCompatibilityGuardHandlesFatSliceBeyondOneMiBAndMissingMainExecutable() throws {
        func appendU32LE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8(v & 0xff)); buf.append(UInt8((v >> 8) & 0xff))
            buf.append(UInt8((v >> 16) & 0xff)); buf.append(UInt8((v >> 24) & 0xff))
        }
        func appendU32BE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8((v >> 24) & 0xff)); buf.append(UInt8((v >> 16) & 0xff))
            buf.append(UInt8((v >> 8) & 0xff)); buf.append(UInt8(v & 0xff))
        }
        func thinSlice(cpuType: UInt32, minOSValue: UInt32) -> Data {
            var d = Data()
            appendU32LE(&d, 0xfeed_facf)
            appendU32LE(&d, cpuType)
            appendU32LE(&d, 0)
            appendU32LE(&d, 2)
            appendU32LE(&d, 1)
            appendU32LE(&d, 24)
            appendU32LE(&d, 0)
            appendU32LE(&d, 0)
            appendU32LE(&d, 0x32)
            appendU32LE(&d, 24)
            appendU32LE(&d, 1)
            appendU32LE(&d, minOSValue)
            appendU32LE(&d, minOSValue)
            appendU32LE(&d, 0)
            return d
        }

        let x64Offset: UInt32 = 0x4000
        let arm64Offset: UInt32 = 1_200_000
        var fat = Data()
        appendU32BE(&fat, 0xcafe_babe)
        appendU32BE(&fat, 2)
        appendU32BE(&fat, 0x0100_0007)
        appendU32BE(&fat, 0)
        appendU32BE(&fat, x64Offset)
        appendU32BE(&fat, 0); appendU32BE(&fat, 0)
        appendU32BE(&fat, 0x0100_000c)
        appendU32BE(&fat, 0)
        appendU32BE(&fat, arm64Offset)
        appendU32BE(&fat, 0); appendU32BE(&fat, 0)
        if fat.count < Int(x64Offset) { fat.append(Data(repeating: 0, count: Int(x64Offset) - fat.count)) }
        fat.append(thinSlice(cpuType: 0x0100_0007, minOSValue: 15 << 16))
        if fat.count < Int(arm64Offset) { fat.append(Data(repeating: 0, count: Int(arm64Offset) - fat.count)) }
        fat.append(thinSlice(cpuType: 0x0100_000c, minOSValue: 15 << 16))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-fat-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let fatURL = tmpDir.appendingPathComponent("fat_binary")
        try fat.write(to: fatURL)

        let armResult = MachOCompatibilityGuard.validateBinary(at: fatURL, requiredArch: "arm64", host: (15, 8, 3))
        #expect(armResult.isCompatible)
        let x64Result = MachOCompatibilityGuard.validateBinary(at: fatURL, requiredArch: "x86_64", host: (15, 8, 3))
        #expect(x64Result.isCompatible)

        let appURL = tmpDir.appendingPathComponent("Missing.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let bundleResult = MachOCompatibilityGuard.validateAppBundle(at: appURL, requiredArch: "arm64", host: (15, 8, 3))
        #expect(!bundleResult.isCompatible)
        #expect(bundleResult.reason?.contains("missing") == true)
    }

    @Test func machOCompatibilityGuardRejectsFat64OverflowAndOutOfBoundsOffsets() throws {
        func appendU32BE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8((v >> 24) & 0xff)); buf.append(UInt8((v >> 16) & 0xff))
            buf.append(UInt8((v >> 8) & 0xff)); buf.append(UInt8(v & 0xff))
        }
        var fat64 = Data()
        appendU32BE(&fat64, 0xcafe_babf) // FAT_MAGIC_64
        appendU32BE(&fat64, 1)           // nfat_arch
        appendU32BE(&fat64, 0x0100_000c) // CPU_TYPE_ARM64
        appendU32BE(&fat64, 0)           // cpusubtype
        appendU32BE(&fat64, 0xFFFF_FFFF) // offset hi (would trap UInt64 -> Int)
        appendU32BE(&fat64, 0xFFFF_FFFF) // offset lo
        appendU32BE(&fat64, 0); appendU32BE(&fat64, 0) // size
        appendU32BE(&fat64, 0); appendU32BE(&fat64, 0) // align + reserved

        #expect(MachOCompatibilityGuard.minimumOSVersion(headerBytes: fat64, requiredArch: "arm64") == nil)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-fat64-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let fat64URL = tmpDir.appendingPathComponent("overflow_fat64")
        try fat64.write(to: fat64URL)

        let result = MachOCompatibilityGuard.validateBinary(at: fat64URL, requiredArch: "arm64", host: (15, 8, 3))
        #expect(!result.isCompatible)
    }

    @Test func machOCompatibilityGuardScansNestedHelpersXPCAppsAndPlugIns() throws {
        func appendU32LE(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8(v & 0xff)); buf.append(UInt8((v >> 8) & 0xff))
            buf.append(UInt8((v >> 16) & 0xff)); buf.append(UInt8((v >> 24) & 0xff))
        }
        func thinData(minOSValue: UInt32) -> Data {
            var d = Data()
            appendU32LE(&d, 0xfeed_facf)
            appendU32LE(&d, 0x0100_000c)
            appendU32LE(&d, 0); appendU32LE(&d, 2)
            appendU32LE(&d, 1); appendU32LE(&d, 24)
            appendU32LE(&d, 0); appendU32LE(&d, 0)
            appendU32LE(&d, 0x32); appendU32LE(&d, 24)
            appendU32LE(&d, 1); appendU32LE(&d, minOSValue)
            appendU32LE(&d, minOSValue); appendU32LE(&d, 0)
            return d
        }
        func makeBundle(relPath: String, binName: String, minOS: UInt32, root: URL) throws -> URL {
            let macOS = root.appendingPathComponent("\(relPath)/Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            let bin = macOS.appendingPathComponent(binName)
            try thinData(minOSValue: minOS).write(to: bin)
            return bin
        }

        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("donby-nested-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        let appURL = tmpDir.appendingPathComponent("Donby.app", isDirectory: true)
        let ok: UInt32 = 15 << 16
        let bad: UInt32 = 27 << 16

        _ = try makeBundle(relPath: "", binName: "Donby", minOS: ok, root: appURL)
        let xpcBin = try makeBundle(relPath: "Contents/XPCServices/Sub.xpc", binName: "Sub", minOS: ok, root: appURL)
        let subAppBin = try makeBundle(relPath: "Contents/Helpers/Sub.app", binName: "Sub", minOS: ok, root: appURL)
        let helperBin = appURL.appendingPathComponent("Contents/Helpers/donby-helper")
        try thinData(minOSValue: ok).write(to: helperBin)

        #expect(MachOCompatibilityGuard.validateAppBundle(at: appURL, requiredArch: "arm64", host: (15, 8, 3)).isCompatible)

        try thinData(minOSValue: bad).write(to: xpcBin)
        let xpcRes = MachOCompatibilityGuard.validateAppBundle(at: appURL, requiredArch: "arm64", host: (15, 8, 3))
        #expect(!xpcRes.isCompatible && xpcRes.reason?.contains("Sub") == true)
        try thinData(minOSValue: ok).write(to: xpcBin)

        try thinData(minOSValue: bad).write(to: subAppBin)
        let subAppRes = MachOCompatibilityGuard.validateAppBundle(at: appURL, requiredArch: "arm64", host: (15, 8, 3))
        #expect(!subAppRes.isCompatible && subAppRes.reason?.contains("Sub") == true)
        try thinData(minOSValue: ok).write(to: subAppBin)

        try thinData(minOSValue: bad).write(to: helperBin)
        let helperRes = MachOCompatibilityGuard.validateAppBundle(at: appURL, requiredArch: "arm64", host: (15, 8, 3))
        #expect(!helperRes.isCompatible && helperRes.reason?.contains("donby-helper") == true)
    }

    @Test func encryptedVaultHandlesBlankMachineSaltFallbackSafely() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let vaultURL = tmpDir.appendingPathComponent("credentials.vault")

        let backend = EncryptedFileVaultBackend(fileURL: vaultURL, machineSalt: "   ")
        let payload = Data("{\"srv\":{\"password\":\"secret\",\"accessToken\":\"tok\"}}".utf8)
        #expect(backend.writeVaultData(payload) == errSecSuccess)
        #expect(backend.readVaultData() == .found(payload))
    }

    @Test func appUpdateSecurityPolicyRejectsPathTraversalAndUnsafeTags() throws {
        // Safe vs traversal asset names
        #expect(AppUpdateSecurityPolicy.isSafeAssetName("Donby-2.2.43-macOS-arm64.app.zip"))
        #expect(AppUpdateSecurityPolicy.isSafeAssetName("Donby-2.2.43-macOS-x86_64.dmg"))
        #expect(AppUpdateSecurityPolicy.isSafeAssetName("SHA256SUMS.txt"))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName(""))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName("."))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName(".."))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName("../evil.dmg"))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName("sub/Donby.dmg"))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName("sub\\Donby.dmg"))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName("Donby.dmg\0.txt"))
        #expect(!AppUpdateSecurityPolicy.isSafeAssetName(" Donby.dmg"))

        // Safe vs traversal tag names
        #expect(AppUpdateSecurityPolicy.isSafeTagName("v2.2.43"))
        #expect(AppUpdateSecurityPolicy.isSafeTagName("2.2.43-beta.1"))
        #expect(AppUpdateSecurityPolicy.isSafeTagName("V2.2.43_rc1"))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName(""))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("."))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName(".."))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("v2.2..43"))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("../v2.2.43"))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("v2/evil"))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("v2\\evil"))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("v2.2.43?x=1"))
        #expect(!AppUpdateSecurityPolicy.isSafeTagName("v2.2.43\0"))

        // Containment check under DonbyUpdates
        let updatesRoot = URL(fileURLWithPath: "/tmp/DonbyUpdates", isDirectory: true)
        let safeURL = AppUpdateSecurityPolicy.validatedCacheURL(
            in: updatesRoot,
            tagName: "v2.2.43",
            assetName: "Donby-2.2.43-macOS-arm64.app.zip"
        )
        #expect(safeURL?.standardizedFileURL.path == "/tmp/DonbyUpdates/v2.2.43/Donby-2.2.43-macOS-arm64.app.zip")
        #expect(AppUpdateSecurityPolicy.validatedCacheURL(in: updatesRoot, tagName: "../evil", assetName: "a.zip") == nil)
        #expect(AppUpdateSecurityPolicy.validatedCacheURL(in: updatesRoot, tagName: "v2.2.43", assetName: "../a.zip") == nil)
        #expect(!AppUpdateSecurityPolicy.isContained(URL(fileURLWithPath: "/tmp/DonbyUpdatesEvil/v2.2.43/a.zip"), within: updatesRoot))
        #expect(!AppUpdateSecurityPolicy.isContained(URL(fileURLWithPath: "/tmp/DonbyUpdates/../a.zip"), within: updatesRoot))
        #expect(!AppUpdateSecurityPolicy.isContained(updatesRoot, within: updatesRoot))

        // Static manifest rejects traversal tag and drops traversal asset names
        let evilTagManifest = """
        {"version":"2.2.44","tag_name":"../evil","zip_name":"Donby.app.zip"}
        """.data(using: .utf8)!
        #expect(throws: AppUpdateParseError.self) {
            _ = try AppVersionComparator.parseStaticManifestJSON(data: evilTagManifest, preferredArch: "arm64")
        }

        let evilAssetManifest = """
        {"version":"2.2.44","tag_name":"v2.2.44","zip_name":"../evil.app.zip","dmg_name":"sub/evil.dmg"}
        """.data(using: .utf8)!
        let parsedEvilAsset = try AppVersionComparator.parseStaticManifestJSON(data: evilAssetManifest, preferredArch: "arm64")
        #expect(parsedEvilAsset.zipAsset == nil)
        #expect(parsedEvilAsset.dmgAsset == nil)
    }

    @Test func appUpdateChecksumPolicyIsFailClosed() {
        let validA = String(repeating: "a", count: 64)
        let validAUpper = String(repeating: "A", count: 64)
        let validB = String(repeating: "b", count: 64)

        #expect(!AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: nil, actualSHA256: validA))
        #expect(!AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: "", actualSHA256: validA))
        #expect(!AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: "short", actualSHA256: validA))
        #expect(!AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: validA, actualSHA256: validB))
        #expect(!AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: validA, actualSHA256: ""))
        #expect(AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: validA, actualSHA256: validA))
        #expect(AppUpdateSecurityPolicy.verifyChecksumPolicy(expectedSHA256: validAUpper, actualSHA256: validA))
    }
}
