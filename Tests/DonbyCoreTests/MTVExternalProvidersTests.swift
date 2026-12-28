#if canImport(DonbyMTVModule) && !DONBY_NO_MTV_BUILD
import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyMTVModule

@Suite("MTV External Providers & Vault Tests", .serialized)
struct MTVExternalProvidersTests {

    // MARK: - Helpers

    private func makeIsolatedStore() throws -> (store: MTVExternalSourceStore, defaults: UserDefaults, suiteName: String, vaultURL: URL, tempDir: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-mtv-ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let vaultURL = tempDir.appendingPathComponent("mtv_credentials.vault")
        let suiteName = "com.don.Donby.mtv.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = MTVExternalSourceStore(
            userDefaults: defaults,
            vaultFileURL: vaultURL,
            machineSalt: "unit-test-salt-mtv-v1"
        )
        return (store, defaults, suiteName, vaultURL, tempDir)
    }

    private func cleanupStore(suiteName: String, tempDir: URL) {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - 1. Vault Encryption & Non-Secret UserDefaults Isolation

    @Test func vaultEncryptDecryptAndPosix0600AndNoPlaintextLeak() throws {
        let ctx = try makeIsolatedStore()
        defer { cleanupStore(suiteName: ctx.suiteName, tempDir: ctx.tempDir) }

        let subsonicSecret = "S3cr3tSubsonicPass!99"
        let webdavPassword = "WebDAV-Ultra-Secret-Password"
        let webdavBearer = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.mtv-bearer-token"

        let subAccount = MTVSubsonicAccountConfig(
            name: "Home Navidrome",
            serverURL: "https://music.example.test",
            username: "alice"
        )
        let davAccount = MTVWebDAVAccountConfig(
            name: "Alist Concerts",
            baseURL: "https://dav.example.test",
            rootPath: "/Concerts",
            username: "bob",
            authMode: .bearer
        )

        #expect(ctx.store.saveSubsonicAccount(subAccount, password: subsonicSecret))
        #expect(ctx.store.saveWebDAVAccount(davAccount, password: webdavPassword, bearerToken: webdavBearer))

        // Verify round-trip read from a fresh vault instance pointing at the same encrypted file.
        let reloadedStore = MTVExternalSourceStore(
            userDefaults: ctx.defaults,
            vaultFileURL: ctx.vaultURL,
            machineSalt: "unit-test-salt-mtv-v1"
        )
        #expect(reloadedStore.subsonicPassword(for: subAccount.id) == subsonicSecret)
        let loadedDavSecret = reloadedStore.webDAVSecret(for: davAccount.id)
        #expect(loadedDavSecret?.password == webdavPassword)
        #expect(loadedDavSecret?.bearerToken == webdavBearer)

        // Verify vault file exists, uses AES-GCM DBV1 envelope, has POSIX 0600 permissions,
        // and contains ZERO plaintext passwords or tokens on disk.
        let rawVaultData = try Data(contentsOf: ctx.vaultURL)
        #expect(rawVaultData.starts(with: Data("DBV1".utf8)))
        let rawVaultString = String(decoding: rawVaultData, as: UTF8.self)
        #expect(!rawVaultString.contains(subsonicSecret))
        #expect(!rawVaultString.contains(webdavPassword))
        #expect(!rawVaultString.contains(webdavBearer))

        let attrs = try FileManager.default.attributesOfItem(atPath: ctx.vaultURL.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPermissions == 0o600)

        // Verify UserDefaults contains ONLY non-secret config metadata and ZERO secrets.
        let subsonicDefaultsBlob = String(decoding: ctx.defaults.data(forKey: MTVExternalSourceStore.DefaultsKey.subsonicAccounts) ?? Data(), as: UTF8.self)
        let webdavDefaultsBlob = String(decoding: ctx.defaults.data(forKey: MTVExternalSourceStore.DefaultsKey.webdavAccounts) ?? Data(), as: UTF8.self)
        #expect(subsonicDefaultsBlob.contains("Home Navidrome"))
        #expect(!subsonicDefaultsBlob.contains(subsonicSecret))
        #expect(webdavDefaultsBlob.contains("Alist Concerts"))
        #expect(!webdavDefaultsBlob.contains(webdavPassword))
        #expect(!webdavDefaultsBlob.contains(webdavBearer))

        // Updating non-secret metadata without passing password preserves vault secret.
        var renamed = subAccount
        renamed.name = "Renamed Navidrome"
        #expect(ctx.store.saveSubsonicAccount(renamed, password: nil))
        #expect(ctx.store.subsonicPassword(for: subAccount.id) == subsonicSecret)

        // Deleting account removes both config and vault entry.
        #expect(ctx.store.deleteSubsonicAccount(id: subAccount.id))
        #expect(ctx.store.loadSubsonicAccounts().isEmpty)
        #expect(ctx.store.subsonicPassword(for: subAccount.id) == nil)
    }

    // MARK: - 2. OpenSubsonic Salted MD5 Auth & JSON Parsing

    @Test func openSubsonicSaltedAuthAndURLBuilders() {
        // Known Subsonic spec vector: md5("sesame" + "c19b2d") = "26719a1196d2a940705a59634eb18eab"
        let auth = OpenSubsonicMTVProvider.makeAuthParams(
            username: "joe",
            password: "sesame",
            salt: "c19b2d"
        )
        #expect(auth.username == "joe")
        #expect(auth.salt == "c19b2d")
        #expect(auth.token == "26719a1196d2a940705a59634eb18eab")
        #expect(auth.apiVersion == "1.16.1")
        #expect(auth.clientName == "Donby")

        let coverURL = OpenSubsonicMTVProvider.buildCoverArtURL(
            baseURL: "https://navidrome.example.test/",
            coverArtId: "al-42",
            auth: auth,
            size: 600
        )
        #expect(coverURL != nil)
        let coverComps = URLComponents(url: coverURL!, resolvingAgainstBaseURL: false)
        #expect(coverComps?.path == "/rest/getCoverArt")
        let coverQuery = Dictionary(uniqueKeysWithValues: (coverComps?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(coverQuery["u"] == "joe")
        #expect(coverQuery["t"] == "26719a1196d2a940705a59634eb18eab")
        #expect(coverQuery["s"] == "c19b2d")
        #expect(coverQuery["v"] == "1.16.1")
        #expect(coverQuery["c"] == "Donby")
        #expect(coverQuery["f"] == "json")
        #expect(coverQuery["id"] == "al-42")
        #expect(coverQuery["size"] == "600")

        let streamURL = OpenSubsonicMTVProvider.buildStreamURL(
            baseURL: "https://navidrome.example.test",
            songId: "tr-77",
            auth: auth,
            format: "raw"
        )
        let streamComps = URLComponents(url: streamURL!, resolvingAgainstBaseURL: false)
        #expect(streamComps?.path == "/rest/stream")
        let streamQuery = Dictionary(uniqueKeysWithValues: (streamComps?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(streamQuery["id"] == "tr-77")
        #expect(streamQuery["format"] == "raw")
    }

    @Test func openSubsonicJSONDecodingAndProviderFlow() async throws {
        let ctx = try makeIsolatedStore()
        defer { cleanupStore(suiteName: ctx.suiteName, tempDir: ctx.tempDir) }

        let account = MTVSubsonicAccountConfig(
            name: "Studio Navidrome",
            serverURL: "https://music.example.test",
            username: "listener"
        )
        #expect(ctx.store.saveSubsonicAccount(account, password: "hi-res-password"))

        let pingJSON = Data("""
        {"subsonic-response":{"status":"ok","version":"1.16.1","type":"navidrome","serverVersion":"0.53.0","openSubsonic":true}}
        """.utf8)
        let ping = try OpenSubsonicMTVProvider.decodePingResponse(pingJSON)
        #expect(ping.ok == true)
        #expect(ping.isOpenSubsonic == true)
        #expect(ping.serverType == "navidrome")

        let artistsJSON = Data("""
        {"subsonic-response":{"status":"ok","artists":{"index":[{"name":"A","artist":[{"id":"ar-1","name":"Adele","albumCount":4}]}]}}}
        """.utf8)
        let artists = try OpenSubsonicMTVProvider.decodeArtistsResponse(artistsJSON)
        #expect(artists.count == 1)
        #expect(artists[0].name == "Adele")

        let albumListJSON = Data("""
        {"subsonic-response":{"status":"ok","albumList2":{"album":[{"id":"al-10","name":"Live at Royal Albert Hall","artist":"Adele","year":2011,"coverArt":"al-10"}]}}}
        """.utf8)
        let albumDetailJSON = Data("""
        {"subsonic-response":{"status":"ok","album":{"id":"al-10","name":"Live at Royal Albert Hall","artist":"Adele","year":2011,"song":[
          {"id":"sg-101","title":"Rolling in the Deep (Live)","album":"Live at Royal Albert Hall","artist":"Adele","duration":245,"suffix":"flac","bitDepth":24,"samplingRate":96000,"coverArt":"al-10"},
          {"id":"sg-102","title":"Set Fire to the Rain","album":"Live at Royal Albert Hall","artist":"Adele","duration":250,"suffix":"mp4","isVideo":true,"coverArt":"al-10"}
        ]}}}
        """.utf8)
        let playlistsJSON = Data("""
        {"subsonic-response":{"status":"ok","playlists":{"playlist":[{"id":"pl-1","name":"Lossless Favorites","songCount":2}]}}}
        """.utf8)

        let errorJSON = Data("""
        {"subsonic-response":{"status":"failed","error":{"code":40,"message":"Wrong username or password"}}}
        """.utf8)
        #expect(throws: OpenSubsonicError.serverError(code: 40, message: "Wrong username or password")) {
            _ = try OpenSubsonicMTVProvider.decodePingResponse(errorJSON)
        }

        let provider = OpenSubsonicMTVProvider(store: ctx.store) { request in
            let url = request.url!
            let path = url.path
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if path.hasSuffix("/getAlbumList2") { return (albumListJSON, response) }
            if path.hasSuffix("/getAlbum") { return (albumDetailJSON, response) }
            if path.hasSuffix("/getPlaylists") { return (playlistsJSON, response) }
            return (pingJSON, response)
        }

        let sources = await provider.discoverSources(host: MTVHostContextSnapshot())
        #expect(sources.count == 1)
        let items = try await provider.fetchItems(for: sources[0], selectedPartitionIds: nil, host: MTVHostContextSnapshot())
        #expect(items.count == 2)

        let flacTrack = try #require(items.first { $0.playbackHint.embyItemId == "sg-101" })
        #expect(flacTrack.contentKind == .audioTrack)
        #expect(flacTrack.qualityBadge == "Hi-Res")
        #expect(flacTrack.playbackHint.isAudioOnly == true)
        #expect(flacTrack.playbackHint.streamURLString == nil)

        let videoTrack = try #require(items.first { $0.playbackHint.embyItemId == "sg-102" })
        #expect(videoTrack.contentKind == .concert)
        #expect(videoTrack.playbackHint.isAudioOnly == false)

        let resolved = try await provider.resolvePlayback(for: flacTrack, host: MTVHostContextSnapshot())
        let resource = try #require(resolved)
        #expect(resource.streamURL.path.hasSuffix("/rest/stream"))
        #expect(resource.streamURL.absoluteString.contains("format=raw"))
        #expect(resource.streamURL.absoluteString.contains("id=sg-101"))
        #expect(!resource.routeNote.contains("hi-res-password"))
        #expect(!resource.routeNote.contains("music.example.test"))
    }

    // MARK: - 3. WebDAV PROPFIND XML Parsing & Auth Sanitization

    @Test func webDAVPropfindXMLParsingAndClassificationAndPlayback() async throws {
        let ctx = try makeIsolatedStore()
        defer { cleanupStore(suiteName: ctx.suiteName, tempDir: ctx.tempDir) }

        let xml = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:" xmlns:lp1="DAV:">
          <D:response>
            <D:href>/dav/MTV/</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
                <D:displayname>MTV</D:displayname>
              </D:prop>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/MTV/Jay%20Chou%20-%20%E6%BC%94%E5%94%B1%E4%BC%9A%204K.mkv</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype/>
                <lp1:getcontentlength>3500000000</lp1:getcontentlength>
                <D:getcontenttype>video/x-matroska</D:getcontenttype>
              </D:prop>
            </D:propstat>
          </D:response>
          <d:response xmlns:d="DAV:">
            <d:href>/dav/MTV/Daft%20Punk%20-%20Instant%20Crush.mp4</d:href>
            <d:propstat>
              <d:prop>
                <d:resourcetype/>
                <d:getcontentlength>125000000</d:getcontentlength>
              </d:prop>
            </d:propstat>
          </d:response>
          <response>
            <href>/dav/MTV/01%20-%20Hotel%20California.flac</href>
            <propstat>
              <prop>
                <resourcetype/>
                <getcontentlength>48000000</getcontentlength>
              </prop>
            </propstat>
          </response>
          <D:response>
            <D:href>/dav/MTV/Coldplay%20Live%202024.iso</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype/>
                <D:getcontentlength>42000000000</D:getcontentlength>
              </D:prop>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/MTV/cover.jpg</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype/>
                <D:getcontentlength>250000</D:getcontentlength>
              </D:prop>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """.utf8)

        let requestURL = URL(string: "https://alist.example.test/dav/MTV/")!
        let entries = try WebDAVMTVProvider.parsePropfindResponse(xml, requestURL: requestURL)
        #expect(entries.count == 5) // self-directory entry excluded

        let mkvEntry = try #require(entries.first { $0.displayName.hasSuffix(".mkv") })
        let mkvClass = try #require(WebDAVMTVProvider.classifyEntry(mkvEntry))
        #expect(mkvClass.contentKind == .concert)
        #expect(mkvClass.qualityBadge == "4K")

        let mvEntry = try #require(entries.first { $0.displayName.hasSuffix(".mp4") })
        let mvClass = try #require(WebDAVMTVProvider.classifyEntry(mvEntry))
        #expect(mvClass.contentKind == .musicVideo)

        let flacEntry = try #require(entries.first { $0.displayName.hasSuffix(".flac") })
        let flacClass = try #require(WebDAVMTVProvider.classifyEntry(flacEntry))
        #expect(flacClass.contentKind == .audioTrack)
        #expect(flacClass.isAudioOnly == true)
        #expect(flacClass.qualityBadge == "Lossless")

        let isoEntry = try #require(entries.first { $0.displayName.hasSuffix(".iso") })
        let isoClass = try #require(WebDAVMTVProvider.classifyEntry(isoEntry))
        #expect(isoClass.contentKind == .concert)
        #expect(isoClass.isBlurayISO == true)
        #expect(isoClass.qualityBadge == "BD-ISO")

        let account = MTVWebDAVAccountConfig(
            name: "Alist Media",
            baseURL: "https://alist.example.test",
            rootPath: "/dav/MTV",
            username: "mediauser",
            authMode: .basic,
            maxScanDepth: 1
        )
        #expect(ctx.store.saveWebDAVAccount(account, password: "dav-secret-pass"))

        let provider = WebDAVMTVProvider(store: ctx.store) { request in
            #expect(request.httpMethod == "PROPFIND")
            #expect(request.value(forHTTPHeaderField: "Depth") == "1")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
            let response = HTTPURLResponse(url: request.url!, statusCode: 207, httpVersion: nil, headerFields: nil)!
            return (xml, response)
        }

        let sources = await provider.discoverSources(host: MTVHostContextSnapshot())
        #expect(sources.count == 1)
        let items = try await provider.fetchItems(for: sources[0], selectedPartitionIds: nil, host: MTVHostContextSnapshot())
        #expect(items.count == 4) // cover.jpg ignored as media but attached as sibling artwork
        #expect(items.allSatisfy { $0.playbackHint.headers.isEmpty })
        #expect(items.allSatisfy { $0.artworkURL == "https://alist.example.test/dav/MTV/cover.jpg" })

        let resolved = try await provider.resolvePlayback(for: items[0], host: MTVHostContextSnapshot())
        let resource = try #require(resolved)
        #expect(resource.headers["Authorization"]?.hasPrefix("Basic ") == true)
        #expect(resource.cache302Enabled == true)
        #expect(!resource.routeNote.contains("alist.example.test"))

        // Cross-host header sanitization strips Authorization when redirected to a CDN.
        let sanitized = ResolvedPlaybackResource.sanitizedHeaders(
            resource.headers,
            forTargetURL: URL(string: "https://cdn-external.example.net/file.mkv")!,
            originURL: URL(string: account.baseURL)
        )
        #expect(sanitized["Authorization"] == nil)
    }

    // MARK: - 4. M3U / JSON / STRM Parsing & Security

    @Test func m3uJSONAndStrmParsingAndRemoteLocalFileDefense() throws {
        let m3uSample = """
        #EXTM3U
        #EXTINF:312 tvg-logo="https://img.example.test/concert.jpg" group-title="Live Concerts" artist="Queen",Bohemian Rhapsody Live
        #EXTVLCOPT:http-user-agent=DonbyTestAgent/1.0
        https://stream.example.test/live/queen.m3u8|Referer=https://ref.example.test
        #EXTINF:240 group-title="MV",Coldplay - Yellow
        https://stream.example.test/mv/yellow.mp4
        #EXTINF:120 group-title="Malicious",Local Secret Probe
        file:///etc/passwd
        """

        // Remote playlists MUST drop file:// / local path entries.
        let remoteEntries = M3UPlaylistMTVProvider.parseM3U(m3uSample, allowLocalTargets: false)
        #expect(remoteEntries.count == 2)
        #expect(remoteEntries[0].artist == "Queen")
        #expect(remoteEntries[0].title == "Bohemian Rhapsody Live")
        #expect(remoteEntries[0].groupTitle == "Live Concerts")
        #expect(remoteEntries[0].artworkURL == "https://img.example.test/concert.jpg")
        #expect(remoteEntries[0].durationSeconds == 312)
        #expect(remoteEntries[0].headers["User-Agent"] == "DonbyTestAgent/1.0")
        #expect(remoteEntries[0].headers["Referer"] == "https://ref.example.test")

        #expect(remoteEntries[1].artist == "Coldplay")
        #expect(remoteEntries[1].title == "Yellow")

        // JSON playlist array + wrapper object support
        let jsonArrayData = Data("""
        [
          {
            "title": "Unplugged in New York",
            "artist": "Nirvana",
            "url": "https://cdn.example.test/nirvana.mkv",
            "artwork": "https://cdn.example.test/nirvana.jpg",
            "durationSeconds": 3240,
            "kind": "concert",
            "year": 1994
          },
          {
            "title": "Blocked Local File",
            "url": "/etc/hosts"
          }
        ]
        """.utf8)
        let jsonEntries = try M3UPlaylistMTVProvider.parseJSONPlaylist(jsonArrayData, allowLocalTargets: false)
        #expect(jsonEntries.count == 1)
        #expect(jsonEntries[0].artist == "Nirvana")
        #expect(jsonEntries[0].contentKind == .concert)
        #expect(jsonEntries[0].year == 1994)

        // Local .strm parsing via StrmFileParser
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-mtv-strm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let strmURL = tempDir.appendingPathComponent("Taylor Swift - Eras Tour.strm")
        let strmBody = """
        #EXTVLCOPT:http-user-agent=DonbySTRM/2.0
        https://cdn.example.test/eras_tour.mkv|Referer=https://origin.example.test
        """
        try strmBody.write(to: strmURL, atomically: true, encoding: .utf8)

        let strmEntry = try M3UPlaylistMTVProvider.parseStrmFile(at: strmURL)
        #expect(strmEntry.artist == "Taylor Swift")
        #expect(strmEntry.title == "Eras Tour")
        #expect(strmEntry.streamURLString == "https://cdn.example.test/eras_tour.mkv")
        #expect(strmEntry.headers["User-Agent"] == "DonbySTRM/2.0")
        #expect(strmEntry.headers["Referer"] == "https://origin.example.test")
    }

    // MARK: - 5. Apple Music Route A: iTunes Search API & Deep Links

    @Test func iTunesSearchDecodingAndMusicDeepLinkBuilder() async throws {
        let searchURL = try #require(AppleMusicRouteAMTVProvider.buildSearchURL(
            term: "Radiohead Live",
            country: "us",
            entity: .musicVideo,
            limit: 15
        ))
        let comps = try #require(URLComponents(url: searchURL, resolvingAgainstBaseURL: false))
        #expect(comps.host == "itunes.apple.com")
        #expect(comps.path == "/search")
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["term"] == "Radiohead Live")
        #expect(query["country"] == "US")
        #expect(query["entity"] == "musicVideo")
        #expect(query["limit"] == "15")

        let sampleJSON = Data("""
        {
          "resultCount": 2,
          "results": [
            {
              "wrapperType": "track",
              "kind": "music-video",
              "artistId": 657515,
              "trackId": 111222333,
              "artistName": "Radiohead",
              "trackName": "Paranoid Android (Live)",
              "trackViewUrl": "https://music.apple.com/us/music-video/paranoid-android/111222333?uo=4",
              "previewUrl": "https://video-ssl.itunes.apple.com/itunes-assets/preview.m4v",
              "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
              "releaseDate": "2008-05-01T07:00:00Z",
              "trackTimeMillis": 384000
            },
            {
              "wrapperType": "track",
              "kind": "song",
              "artistId": 657515,
              "collectionId": 999888,
              "trackId": 444555666,
              "artistName": "Radiohead",
              "collectionName": "OK Computer",
              "trackName": "Karma Police",
              "trackViewUrl": "https://itunes.apple.com/us/album/karma-police/999888?i=444555666&uo=4",
              "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
              "releaseDate": "1997-06-16T07:00:00Z",
              "trackTimeMillis": 264000
            }
          ]
        }
        """.utf8)

        let decoded = try AppleMusicRouteAMTVProvider.decodeSearchResponse(sampleJSON)
        #expect(decoded.count == 2)

        let videoItem = try #require(AppleMusicRouteAMTVProvider.makeMediaItem(from: decoded[0], countryCode: "US"))
        #expect(videoItem.contentKind == .concert)
        #expect(videoItem.artworkURL == "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg")
        #expect(videoItem.year == 2008)
        #expect(videoItem.playbackHint.externalDeepLinkURLString == "music://music.apple.com/us/music-video/paranoid-android/111222333")
        #expect(videoItem.playbackHint.appleMusicTrackName == "Paranoid Android (Live)")
        #expect(videoItem.playbackHint.appleMusicArtistName == "Radiohead")

        let songItem = try #require(AppleMusicRouteAMTVProvider.makeMediaItem(from: decoded[1], countryCode: "US"))
        #expect(songItem.contentKind == .audioTrack)
        #expect(songItem.playbackHint.externalDeepLinkURLString == "music://music.apple.com/us/album/karma-police/999888?i=444555666")

        // Non-Apple untrusted URL must never produce a deep link.
        let evilDeepLink = AppleMusicRouteAMTVProvider.buildMusicDeepLink(
            trackViewURL: "https://evil.attacker.test/phish",
            countryCode: "US"
        )
        #expect(evilDeepLink == nil)
    }

    // MARK: - 6. AppleScript Injection Defense & Direct Process Execution

    @Test func appleScriptEscapingAndInjectionDefense() throws {
        // Basic quote & backslash escaping
        #expect(try AppleMusicScriptController.escapeAppleScriptString(#"He said "Hi" \ Bye"#) == #"He said \"Hi\" \\ Bye"#)
        #expect(try AppleMusicScriptController.escapeAppleScriptString(#"\"\\"#) == #"\\\"\\\\"#)

        // Control characters MUST be rejected
        for malicious in [
            "Song\nEvil",
            "Song\rEvil",
            "Song\0Evil",
            "Song\tEvil",
            "Song\u{2028}Evil",
            "Song\u{2029}Evil"
        ] {
            #expect(throws: AppleMusicScriptError.invalidControlCharacter) {
                _ = try AppleMusicScriptController.escapeAppleScriptString(malicious)
            }
        }

        // AppleScript breakout + do shell script payload MUST remain fully escaped inside the double-quoted literal
        let breakoutPayload = #"x" & (do shell script "open -a Calculator") & ""#
        let shellMetaArtist = #"$(whoami) `id`; rm -rf / | cat /etc/passwd"#
        let script = try AppleMusicScriptController.buildPlaySearchScript(
            trackName: breakoutPayload,
            artistName: shellMetaArtist
        )

        let queryLine = try #require(script.components(separatedBy: "\n").first { $0.contains("set searchQuery to ") })
        let prefix = "    set searchQuery to \""
        #expect(queryLine.hasPrefix(prefix))
        #expect(queryLine.hasSuffix("\""))

        // Extract the interior of the double-quoted literal and verify ZERO unescaped quotes exist.
        let innerStart = queryLine.index(queryLine.startIndex, offsetBy: prefix.count)
        let innerEnd = queryLine.index(before: queryLine.endIndex)
        let literalBody = String(queryLine[innerStart..<innerEnd])

        var idx = literalBody.startIndex
        while idx < literalBody.endIndex {
            let ch = literalBody[idx]
            if ch == "\\" {
                let nextIdx = literalBody.index(after: idx)
                #expect(nextIdx < literalBody.endIndex)
                idx = literalBody.index(after: nextIdx)
                continue
            }
            #expect(ch != "\"", "Found unescaped double quote inside AppleScript string literal")
            idx = literalBody.index(after: idx)
        }

        // Reject newline breakout inside buildPlaySearchScript
        #expect(throws: AppleMusicScriptError.invalidControlCharacter) {
            _ = try AppleMusicScriptController.buildPlaySearchScript(
                trackName: "Valid Track",
                artistName: "Artist\"\ndo shell script \"id"
            )
        }
        #expect(throws: AppleMusicScriptError.emptyInput) {
            _ = try AppleMusicScriptController.buildPlaySearchScript(trackName: "   ", artistName: "Artist")
        }
    }

    @Test func appleMusicScriptControllerInvokesOsascriptAndOpenWithoutShell() async throws {
        actor InvocationRecorder {
            var calls: [(executable: String, args: [String], stdin: String)] = []
            func record(executable: String, args: [String], stdin: String) {
                calls.append((executable, args, stdin))
            }
        }
        let recorder = InvocationRecorder()
        let controller = AppleMusicScriptController { executable, args, stdinData in
            let text = stdinData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            await recorder.record(executable: executable, args: args, stdin: text)
            return AppleMusicCommandOutput(exitCode: 0)
        }

        try await controller.play()
        try await controller.pause()
        try await controller.nextTrack()
        try await controller.previousTrack()
        try await controller.playSearch(trackName: #"Rock "N" Roll"#, artistName: "Led Zeppelin")
        try await controller.openURL(URL(string: "music://music.apple.com/us/song/123456")!)

        let recorded = await recorder.calls
        #expect(recorded.count == 6)
        for call in recorded.prefix(5) {
            #expect(call.executable == "/usr/bin/osascript")
            #expect(call.args == ["-"])
            #expect(!call.executable.contains("sh"))
        }
        #expect(recorded[4].stdin.contains(#"Rock \"N\" Roll Led Zeppelin"#))
        #expect(recorded[5].executable == "/usr/bin/open")
        #expect(recorded[5].args == ["music://music.apple.com/us/song/123456"])

        // Reject untrusted deep link host
        await #expect(throws: AppleMusicScriptError.invalidDeepLinkURL) {
            try await controller.openURL(URL(string: "https://evil.example.com/attack")!)
        }
    }
}
#endif
