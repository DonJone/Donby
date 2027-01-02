import Foundation
import CryptoKit
import Testing
@testable import DonbyCore

private final class PluginMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct DonbyPluginKitTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-plugin-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("URL normalizer appends manifest.json and enforces HTTPS or localhost")
    func urlNormalizerRules() throws {
        let direct = try DonbyPluginURLNormalizer.resolveManifestURL(from: "https://plugins.example.com/demo/manifest.json")
        #expect(direct.absoluteString == "https://plugins.example.com/demo/manifest.json")

        let dirURL = try DonbyPluginURLNormalizer.resolveManifestURL(from: "https://raw.githubusercontent.com/org/repo/main/plugins/demo")
        #expect(dirURL.absoluteString == "https://raw.githubusercontent.com/org/repo/main/plugins/demo/manifest.json")

        let localDev = try DonbyPluginURLNormalizer.resolveManifestURL(from: "http://127.0.0.1:8787/dev-plugin")
        #expect(localDev.absoluteString == "http://127.0.0.1:8787/dev-plugin/manifest.json")

        #expect(throws: DonbyPluginError.self) {
            _ = try DonbyPluginURLNormalizer.resolveManifestURL(from: "http://insecure.example.com/manifest.json")
        }
    }

    @Test("Manifest validation rejects unsafe plugin IDs, traversal paths, and unknown API versions")
    func manifestValidation() throws {
        let valid = DonbyPluginManifest(id: "com.example.demo-1", name: "Demo", version: "1.0.0")
        try valid.validate()

        let badID = DonbyPluginManifest(id: "../evil", name: "Evil", version: "1.0.0")
        #expect(throws: DonbyPluginError.self) { try badID.validate() }

        let badEntry = DonbyPluginManifest(id: "com.example.ok", name: "Demo", version: "1.0.0", entry: "../escape.js")
        #expect(throws: DonbyPluginError.self) { try badEntry.validate() }

        let badAPI = DonbyPluginManifest(id: "com.example.ok", name: "Demo", version: "1.0.0", apiVersion: 2)
        #expect(throws: DonbyPluginError.self) { try badAPI.validate() }
    }

    @Test("Host permission allowlist enforces exact and wildcard subdomain rules")
    func hostPermissionAllowlist() {
        let perms = DonbyPluginPermissions(hosts: ["api.example.com", "*.media.example.org"])

        #expect(perms.allows(url: URL(string: "https://api.example.com/v1/items")!))
        #expect(perms.allows(url: URL(string: "https://cdn.media.example.org/stream.m3u8")!))
        #expect(!perms.allows(url: URL(string: "https://media.example.org/root")!))
        #expect(!perms.allows(url: URL(string: "https://evil-example.com/steal")!))
        #expect(!perms.allows(url: URL(string: "http://api.example.com/insecure")!))
    }

    @Test("Encrypted plugin vault isolates secrets per plugin ID")
    func pluginVaultIsolation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultFile = dir.appendingPathComponent("plugins_credentials.vault")
        let vault = DonbyPluginVault(backend: EncryptedFileVaultBackend(fileURL: vaultFile, machineSalt: "unit-test-salt"))

        try vault.setValues(["apiKey": "secret-a"], for: "com.example.alpha")
        try vault.setValues(["apiKey": "secret-b"], for: "com.example.beta")

        #expect(vault.value(for: "apiKey", pluginId: "com.example.alpha") == "secret-a")
        #expect(vault.value(for: "apiKey", pluginId: "com.example.beta") == "secret-b")

        try vault.removeValues(for: "com.example.alpha")
        #expect(vault.values(for: "com.example.alpha").isEmpty)
        #expect(vault.value(for: "apiKey", pluginId: "com.example.beta") == "secret-b")
    }

    @Test("PluginManager installs from URL with SHA-256 verification and runs sandboxed JS runtime")
    @MainActor
    func installFromURLAndExecuteRuntime() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let entryScript = """
        module.exports = {
          testConnection: function() {
            var token = donby.config.get("apiKey") || "";
            var allowed = donby.http.fetch({
              url: "https://api.example.com/ping",
              headers: { "X-Token": token }
            });
            var blocked = donby.http.fetch({
              url: "https://blocked.evil.com/steal"
            });
            if (!allowed.ok || blocked.ok) {
              return { ok: false, message: "Sandbox check failed" };
            }
            return { ok: true, message: "Connected: " + allowed.json.pong + ":" + allowed.json.echo };
          },
          resolveStream: function(itemId) {
            return { url: "https://api.example.com/play/" + itemId + ".m3u8", headers: { "X-Test": "1" }, title: "Demo Stream" };
          }
        };
        """
        let entryData = Data(entryScript.utf8)
        let entrySha = SHA256.hash(data: entryData).map { String(format: "%02x", $0) }.joined()

        let manifestJSON = """
        {
          "id": "com.example.demo",
          "name": "Demo External Plugin",
          "version": "1.2.0",
          "apiVersion": 1,
          "entry": "entry.js",
          "entrySha256": "\(entrySha)",
          "capabilities": ["catalog", "stream"],
          "permissions": { "hosts": ["api.example.com"] },
          "authSchema": [{ "key": "apiKey", "label": "API Key", "kind": "secret", "required": true }]
        }
        """
        let manifestData = Data(manifestJSON.utf8)

        PluginMockURLProtocol.handler = { req in
            let url = req.url!
            if url.absoluteString == "https://plugins.example.com/demo/manifest.json" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, manifestData)
            }
            if url.absoluteString == "https://plugins.example.com/demo/entry.js" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, entryData)
            }
            if url.absoluteString == "https://api.example.com/ping" {
                let echo = req.value(forHTTPHeaderField: "X-Token") ?? ""
                let body = Data("{\"pong\":\"ok\",\"echo\":\"\(echo)\"}".utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { PluginMockURLProtocol.handler = nil }

        let vault = DonbyPluginVault(
            backend: EncryptedFileVaultBackend(
                fileURL: dir.appendingPathComponent("plugins_credentials.vault"),
                machineSalt: "unit-test-salt"
            )
        )
        let manager = DonbyPluginManager(
            pluginsRootURL: dir.appendingPathComponent("Plugins", isDirectory: true),
            vault: vault,
            session: makeMockSession()
        )

        let installed = try await manager.installFromURL("https://plugins.example.com/demo")
        #expect(installed.id == "com.example.demo")
        #expect(installed.sourceURL == "https://plugins.example.com/demo/manifest.json")
        #expect(manager.plugins.count == 1)

        try manager.saveConfigValues(["apiKey": "tok-42"], for: installed.id)
        let testMsg = try await manager.testConnection(id: installed.id)
        #expect(testMsg == "Connected: ok:tok-42")

        let runtime = try manager.makeRuntime(for: installed.id)
        let stream = try await runtime.resolveStream(itemId: "movie-99")
        #expect(stream.url == "https://api.example.com/play/movie-99.m3u8")
        #expect(stream.headers["X-Test"] == "1")

        // Disabling blocks runtime creation
        manager.setEnabled(false, for: installed.id)
        #expect(throws: DonbyPluginError.pluginDisabled(installed.id)) {
            _ = try manager.makeRuntime(for: installed.id)
        }

        // Uninstall removes files and encrypted secrets
        try manager.uninstall(id: installed.id)
        #expect(manager.plugins.isEmpty)
        #expect(vault.values(for: installed.id).isEmpty)
    }

    @Test("PluginManager rejects tampered entry script when entrySha256 mismatches")
    @MainActor
    func rejectsChecksumMismatch() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let manifestJSON = """
        {
          "id": "com.example.tampered",
          "name": "Tampered Plugin",
          "version": "1.0.0",
          "apiVersion": 1,
          "entry": "entry.js",
          "entrySha256": "0000000000000000000000000000000000000000000000000000000000000000"
        }
        """
        PluginMockURLProtocol.handler = { req in
            let url = req.url!
            if url.path.hasSuffix("manifest.json") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(manifestJSON.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("module.exports = {};".utf8))
        }
        defer { PluginMockURLProtocol.handler = nil }

        let manager = DonbyPluginManager(
            pluginsRootURL: dir.appendingPathComponent("Plugins", isDirectory: true),
            vault: DonbyPluginVault(backend: EncryptedFileVaultBackend(fileURL: dir.appendingPathComponent("v.vault"), machineSalt: "s")),
            session: makeMockSession()
        )

        do {
            _ = try await manager.installFromURL("https://plugins.example.com/tampered/manifest.json")
            Issue.record("Expected checksumMismatch error")
        } catch let err as DonbyPluginError {
            if case .checksumMismatch = err {
                #expect(manager.plugins.isEmpty)
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }
}
