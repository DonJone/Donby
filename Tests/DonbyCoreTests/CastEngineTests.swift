import Darwin
import Foundation
import Testing
@testable import DonbyCore
@testable import DonbyNetwork
import DonbyKernelC

private final class MockCastURLProtocol: URLProtocol, @unchecked Sendable {
    struct CapturedRequest: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    private static let lock = NSLock()
    private static var captured: [CapturedRequest] = []
    private static var handler: (@Sendable (CapturedRequest) -> (Int, [String: String], Data))?

    static func reset(handler: @escaping @Sendable (CapturedRequest) -> (Int, [String: String], Data)) {
        lock.lock(); captured.removeAll(); self.handler = handler; lock.unlock()
    }

    static func recordedRequests() -> [CapturedRequest] {
        lock.lock(); defer { lock.unlock() }; return captured
    }

    static func clear() {
        lock.lock(); captured.removeAll(); handler = nil; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let record = CapturedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.readBody(from: request)
        )
        Self.lock.lock()
        Self.captured.append(record)
        let activeHandler = Self.handler
        Self.lock.unlock()

        let (status, respHeaders, respBody) = activeHandler?(record) ?? (200, [:], Data())
        if let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: respHeaders) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        if !respBody.isEmpty { client?.urlProtocol(self, didLoad: respBody) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buf.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buf, maxLength: 4096)
            if n > 0 { data.append(buf, count: n) } else { break }
        }
        return data
    }
}

@Suite("CastEngineTests", .serialized)
struct CastEngineTests {

    // MARK: - 1. Route Planner Matrix

    @Test func routePlannerMatrix() {
        func plan(
            _ proto: CastProtocolKind,
            _ ext: String,
            _ audio: String,
            mode: CastDeliveryMode = .auto,
            sub: Bool = false
        ) -> CastRouteDecision {
            CastRoutePlanner.plan(
                protocolKind: proto,
                containerExtension: ext,
                videoCodec: "hevc",
                audioCodec: audio,
                deliveryMode: mode,
                hasSubtitle: sub
            )
        }

        // Explicit direct passthrough selects direct range when DLNA has no subtitle,
        // and upgrades to VideoToolbox burn-in TS when DLNA has an active subtitle.
        for proto in CastProtocolKind.allCases {
            for ext in ["mp4", "mkv"] {
                let expected = CastRouteDecision.directRange(mimeType: CastMimeTypes.mimeType(forExtension: ext), fileExtension: ext)
                for audio in ["aac", "ac3", "dts", "truehd"] {
                    #expect(plan(proto, ext, audio, mode: .directPassthrough, sub: false) == expected)
                    if proto == .dlna {
                        #expect(plan(proto, ext, audio, mode: .directPassthrough, sub: true) == .burnedInSubtitleTS(maxHeight: 1080))
                    } else {
                        #expect(plan(proto, ext, audio, mode: .directPassthrough, sub: true) == expected)
                    }
                }
            }
        }

        // Explicit lossless remux uses fMP4 for DLNA and HLS for AirPlay with protocol-aware AAC transcode.
        for proto in CastProtocolKind.allCases {
            if proto == .dlna {
                #expect(plan(proto, "mp4", "aac", mode: .losslessRemux) == .losslessFragmentedMP4(transcodeAudioToAAC: false))
                #expect(plan(proto, "mkv", "ac3", mode: .losslessRemux) == .losslessFragmentedMP4(transcodeAudioToAAC: false))
                #expect(plan(proto, "mkv", "dts", mode: .losslessRemux) == .losslessFragmentedMP4(transcodeAudioToAAC: true))
                #expect(plan(proto, "mkv", "truehd", mode: .losslessRemux) == .losslessFragmentedMP4(transcodeAudioToAAC: true))
            } else {
                #expect(plan(proto, "mp4", "aac", mode: .losslessRemux) == .losslessHLS(transcodeAudioToAAC: false))
                #expect(plan(proto, "mkv", "ac3", mode: .losslessRemux) == .losslessHLS(transcodeAudioToAAC: proto == .airPlayV1))
                #expect(plan(proto, "mkv", "dts", mode: .losslessRemux) == .losslessHLS(transcodeAudioToAAC: true))
                #expect(plan(proto, "mkv", "truehd", mode: .losslessRemux) == .losslessHLS(transcodeAudioToAAC: true))
            }
        }

        // Auto mode: AirPlay V1
        #expect(plan(.airPlayV1, "mp4", "aac", sub: false) == .directRange(mimeType: "video/mp4", fileExtension: "mp4"))
        #expect(plan(.airPlayV1, "mp4", "aac", sub: true) == .losslessHLS(transcodeAudioToAAC: false))
        #expect(plan(.airPlayV1, "mp4", "ac3", sub: false) == .losslessHLS(transcodeAudioToAAC: true))
        #expect(plan(.airPlayV1, "mkv", "aac", sub: false) == .losslessHLS(transcodeAudioToAAC: false))
        #expect(plan(.airPlayV1, "mkv", "dts", sub: true) == .losslessHLS(transcodeAudioToAAC: true))
        #expect(plan(.airPlayV1, "mkv", "truehd", sub: false) == .losslessHLS(transcodeAudioToAAC: true))

        // Auto mode: AirPlay V2
        #expect(plan(.airPlayV2, "mp4", "aac", sub: false) == .directRange(mimeType: "video/mp4", fileExtension: "mp4"))
        #expect(plan(.airPlayV2, "mp4", "ac3", sub: false) == .directRange(mimeType: "video/mp4", fileExtension: "mp4"))
        #expect(plan(.airPlayV2, "mp4", "ac3", sub: true) == .losslessHLS(transcodeAudioToAAC: false))
        #expect(plan(.airPlayV2, "mkv", "aac", sub: false) == .losslessHLS(transcodeAudioToAAC: false))
        #expect(plan(.airPlayV2, "mkv", "dts", sub: false) == .losslessHLS(transcodeAudioToAAC: true))
        #expect(plan(.airPlayV2, "mkv", "truehd", sub: true) == .losslessHLS(transcodeAudioToAAC: true))

        // Auto mode: DLNA (with subtitle -> VideoToolbox burn-in TS; without subtitle -> native MP4 direct or fMP4)
        #expect(plan(.dlna, "mp4", "aac", sub: true) == .burnedInSubtitleTS(maxHeight: 1080))
        #expect(plan(.dlna, "mp4", "aac", sub: false) == .directRange(mimeType: "video/mp4", fileExtension: "mp4"))
        #expect(plan(.dlna, "mp4", "ac3", sub: false) == .directRange(mimeType: "video/mp4", fileExtension: "mp4"))
        #expect(plan(.dlna, "mkv", "aac", sub: false) == .losslessFragmentedMP4(transcodeAudioToAAC: true))
        #expect(plan(.dlna, "mkv", "ac3", sub: true) == .burnedInSubtitleTS(maxHeight: 1080))
        #expect(plan(.dlna, "mkv", "dts", sub: false) == .losslessFragmentedMP4(transcodeAudioToAAC: true))
        #expect(plan(.dlna, "mkv", "truehd", sub: false) == .losslessFragmentedMP4(transcodeAudioToAAC: true))
    }

    // MARK: - 2. Subtitle Converter (SRT & ASS -> WebVTT / Asset)

    @Test func subtitleConverterSRTAndASS() {
        let sampleSRT = """
        1
        00:00:01,250 --> 00:00:04,500
        First line
        Second line

        2
        00:00:06,000 --> 00:00:08,750
        Third line
        """

        let vttFromSRT = CastSubtitleConverter.convertToWebVTT(text: sampleSRT, fileExtension: "srt")
        #expect(vttFromSRT.hasPrefix("WEBVTT"))
        #expect(vttFromSRT.contains("00:00:01.250 --> 00:00:04.500"))

        let assFromSRT = CastSubtitleConverter.convertToASS(text: sampleSRT, fileExtension: "srt")
        #expect(assFromSRT.contains("[Script Info]"))
        #expect(assFromSRT.contains("Dialogue: 0,0:00:01.25,0:00:04.50,Default,,0,0,0,,First line\\NSecond line"))
        #expect(vttFromSRT.contains("First line\nSecond line"))
        #expect(vttFromSRT.contains("00:00:06.000 --> 00:00:08.750"))
        #expect(!vttFromSRT.contains("00:00:01,250"))

        let sampleASS = """
        [Script Info]
        ScriptType: v4.00+

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:08.00,0:00:10.50,Default,,0,0,0,,{\\an8\\c&HFFFFFF&}Later cue
        Dialogue: 0,0:00:01.50,0:00:04.25,Default,,0,0,0,,{\\pos(320,100)}Line A\\NLine B
        """

        let vttFromASS = CastSubtitleConverter.convertToWebVTT(text: sampleASS, fileExtension: "ass")
        #expect(vttFromASS.hasPrefix("WEBVTT"))
        #expect(!vttFromASS.contains("\\an8"))
        #expect(!vttFromASS.contains("\\pos"))
        #expect(!vttFromASS.contains("\\N"))
        #expect(vttFromASS.contains("Line A\nLine B"))
        #expect(vttFromASS.contains("Later cue"))

        if let early = vttFromASS.range(of: "00:00:01.500 --> 00:00:04.250"),
           let late = vttFromASS.range(of: "00:00:08.000 --> 00:00:10.500") {
            #expect(early.lowerBound < late.lowerBound)
        } else {
            Issue.record("Expected both sorted ASS timestamps in WebVTT output")
        }

        let asset = CastSubtitleConverter.makeAsset(
            data: Data(sampleASS.utf8),
            fileExtension: "ass",
            title: "Simplified Chinese",
            language: "zh"
        )
        #expect(asset != nil)
        if let asset {
            #expect(asset.title == "Simplified Chinese")
            #expect(asset.language == "zh")
            let vttText = String(data: asset.webVTTData, encoding: .utf8) ?? ""
            #expect(vttText.hasPrefix("WEBVTT"))
            #expect(vttText.contains("Line A\nLine B"))
            let srtText = asset.srtData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            #expect(srtText.contains("00:00:01,500 --> 00:00:04,250"))
            #expect(srtText.contains("Later cue"))
        }
    }

    // MARK: - 3. Network Utilities (XML, DLNA Time, DIDL-Lite, Plist)

    @Test func networkUtilitiesXMLAndPlistParsing() throws {
        #expect(CastNetworkUtilities.formatDLNATime(0) == "00:00:00")
        #expect(CastNetworkUtilities.formatDLNATime(65) == "00:01:05")
        #expect(CastNetworkUtilities.formatDLNATime(3661) == "01:01:01")
        #expect(CastNetworkUtilities.parseDLNATime("01:02:03") == 3723.0)
        #expect(abs(CastNetworkUtilities.parseDLNATime("00:01:23.500") - 83.5) < 0.001)
        #expect(CastNetworkUtilities.parseDLNATime("NOT_IMPLEMENTED") == 0.0)
        #expect(CastNetworkUtilities.xmlEscape("A&B <C> \"D\" 'E'") == "A&amp;B &lt;C&gt; &quot;D&quot; &apos;E&apos;")

        let soapSample = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
          <u:GetPositionInfoResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
            <u:RelTime>00:04:12</u:RelTime>
            <TrackDuration>01:30:00</TrackDuration>
          </u:GetPositionInfoResponse>
        </s:Body></s:Envelope>
        """
        #expect(CastNetworkUtilities.extractXMLTag("RelTime", from: soapSample) == "00:04:12")
        #expect(CastNetworkUtilities.extractXMLTag("TrackDuration", from: soapSample) == "01:30:00")

        let mediaURL = URL(string: "http://192.168.1.10:8080/cast/tok/media.mkv?a=1&b=2")!
        let subtitleURL = URL(string: "http://192.168.1.10:8080/cast/tok/sub.srt")!
        let descriptor = CastMediaDescriptor(itemId: "item-1", title: "Blade Runner & 2049", durationSeconds: 3600, containerExtension: "mkv")

        let didlNoSub = CastNetworkUtilities.buildDIDLLiteMetadata(mediaURL: mediaURL, metadata: descriptor, subtitleURL: nil, mimeType: "video/x-matroska")
        #expect(didlNoSub.contains("<dc:title>Blade Runner &amp; 2049</dc:title>"))
        #expect(didlNoSub.contains("duration=\"01:00:00\""))
        #expect(didlNoSub.contains("a=1&amp;b=2"))
        #expect(!didlNoSub.contains("sec:CaptionInfoEx"))

        let didlWithSub = CastNetworkUtilities.buildDIDLLiteMetadata(mediaURL: mediaURL, metadata: descriptor, subtitleURL: subtitleURL, mimeType: "video/x-matroska")
        #expect(didlWithSub.contains("<sec:CaptionInfoEx sec:type=\"srt\">http://192.168.1.10:8080/cast/tok/sub.srt</sec:CaptionInfoEx>"))

        #expect(CastNetworkUtilities.parseAirPlayFeatures("0x527FFFF7,0x1E") == 0x0000_001E_527F_FFF7)
        #expect(CastNetworkUtilities.parseAirPlayFeatures("0x5A7FFFF7") == 0x5A7FFFF7)
        #expect(CastNetworkUtilities.parseAirPlayFeatures(nil) == 0)

        let playingDict: [String: Any] = ["duration": 180.0, "position": 45.5, "rate": 1.0, "readyToPlay": true, "volume": 0.75]
        let xmlPlist = try PropertyListSerialization.data(fromPropertyList: playingDict, format: .xml, options: 0)
        let parsedXML = try #require(CastNetworkUtilities.parseAirPlayPlaybackInfo(xmlPlist))
        #expect(parsedXML.isPlaying == true)
        #expect(parsedXML.isBuffering == false)
        #expect(parsedXML.isEnded == false)
        #expect(parsedXML.positionSeconds == 45.5)
        #expect(parsedXML.durationSeconds == 180.0)
        #expect(parsedXML.volume == 0.75)

        let endedDict: [String: Any] = ["duration": 180.0, "position": 179.8, "rate": 0.0, "readyToPlay": true]
        let binPlist = try PropertyListSerialization.data(fromPropertyList: endedDict, format: .binary, options: 0)
        let parsedBin = try #require(CastNetworkUtilities.parseAirPlayPlaybackInfo(binPlist))
        #expect(parsedBin.isPlaying == false)
        #expect(parsedBin.isEnded == true)
        #expect(parsedBin.positionSeconds == 179.8)
    }

    // MARK: - 4. Local Media Server (Range Requests, Token Gate, Subtitles)

    @Test func localMediaServerRangeAndTokenGate() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-cast-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let totalBytes = 2 * 1024 * 1024
        var pattern = Data(count: totalBytes)
        pattern.withUnsafeMutableBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self)
            for idx in 0..<totalBytes {
                ptr[idx] = UInt8((idx &* 31 &+ (idx >> 8)) & 0xFF)
            }
        }
        let mediaFileURL = tempDir.appendingPathComponent("sample.mp4")
        try pattern.write(to: mediaFileURL)

        let subtitleSample = "1\n00:00:01,000 --> 00:00:03,000\nCast Subtitle Cue\n"
        let subtitleAsset = try #require(CastSubtitleConverter.makeAsset(data: Data(subtitleSample.utf8), fileExtension: "srt", title: "English", language: "en"))

        let server = CastLocalMediaServer()
        defer { server.stop() }
        let port = try server.start()
        #expect(port > 0)
        #expect(server.listeningPort == port)

        let descriptor = CastMediaDescriptor(itemId: "local-1", title: "Range Verification Clip", durationSeconds: 120, containerExtension: "mp4")
        let endpoints = try server.configureSession(
            lanIP: "127.0.0.1",
            source: .localFile(mediaFileURL),
            metadata: descriptor,
            routeDecision: .directRange(mimeType: "video/mp4", fileExtension: "mp4"),
            subtitle: subtitleAsset
        )

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        // HEAD check
        var headReq = URLRequest(url: endpoints.mediaURL)
        headReq.httpMethod = "HEAD"
        let (_, headResp) = try await session.data(for: headReq)
        let headHTTP = try #require(headResp as? HTTPURLResponse)
        #expect(headHTTP.statusCode == 200)
        #expect(headHTTP.value(forHTTPHeaderField: "Content-Length") == "\(totalBytes)")
        #expect(headHTTP.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true)

        // Full GET 200
        let (fullData, fullResp) = try await session.data(from: endpoints.mediaURL)
        #expect((fullResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(fullData.count == totalBytes)
        #expect(fullData == pattern)

        // Partial GET 206 (bytes=1024-65535)
        var rangeReq = URLRequest(url: endpoints.mediaURL)
        rangeReq.setValue("bytes=1024-65535", forHTTPHeaderField: "Range")
        let (partialData, partialResp) = try await session.data(for: rangeReq)
        let partialHTTP = try #require(partialResp as? HTTPURLResponse)
        #expect(partialHTTP.statusCode == 206)
        #expect(partialHTTP.value(forHTTPHeaderField: "Content-Range") == "bytes 1024-65535/\(totalBytes)")
        #expect(partialData.count == 64_512)
        #expect(partialData == pattern.subdata(in: 1024..<65_536))

        // Out-of-range GET 416
        var oobReq = URLRequest(url: endpoints.mediaURL)
        oobReq.setValue("bytes=99999999-", forHTTPHeaderField: "Range")
        let (_, oobResp) = try await session.data(for: oobReq)
        #expect((oobResp as? HTTPURLResponse)?.statusCode == 416)

        // Invalid token gate 403
        let badTokenURL = URL(string: "http://127.0.0.1:\(port)/cast/invalidtoken000/media.mp4")!
        let (_, badResp) = try await session.data(from: badTokenURL)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 403)

        // Subtitle VTT & SRT endpoints
        let vttURL = try #require(endpoints.subtitleVTTURL)
        let (vttData, vttResp) = try await session.data(from: vttURL)
        #expect((vttResp as? HTTPURLResponse)?.statusCode == 200)
        let vttText = String(data: vttData, encoding: .utf8) ?? ""
        #expect(vttText.contains("WEBVTT") && vttText.contains("Cast Subtitle Cue"))

        let srtURL = try #require(endpoints.subtitleSRTURL)
        let (srtData, srtResp) = try await session.data(from: srtURL)
        #expect((srtResp as? HTTPURLResponse)?.statusCode == 200)
        let srtText = String(data: srtData, encoding: .utf8) ?? ""
        #expect(srtText.contains("-->") && srtText.contains("Cast Subtitle Cue"))
    }

    // MARK: - 5. AirPlay V1 & DLNA Protocol Wire Verification

    @Test func airPlayV1AndDLNAProtocolLoopback() async throws {
        defer { MockCastURLProtocol.clear() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCastURLProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer { mockSession.invalidateAndCancel() }

        let mediaURL = URL(string: "http://192.168.1.20:51234/cast/tok1/master.m3u8")!
        let subtitleURL = URL(string: "http://192.168.1.20:51234/cast/tok1/sub.srt")!
        let descriptor = CastMediaDescriptor(itemId: "movie-42", title: "Interstellar", durationSeconds: 120.0, containerExtension: "mkv")

        // Part A: AirPlay V1 wire payloads
        let playbackPlistData = try PropertyListSerialization.data(
            fromPropertyList: ["duration": 120.0, "position": 42.5, "rate": 1.0, "readyToPlay": true],
            format: .xml,
            options: 0
        )
        MockCastURLProtocol.reset { req in
            if req.url.path == "/playback-info" {
                return (200, ["Content-Type": "text/x-apple-plist+xml"], playbackPlistData)
            }
            return (200, [:], Data())
        }

        let airPlayDevice = CastDevice(
            id: "airplay:192.168.1.50:7000",
            name: "Living Room Projector",
            protocolKind: .airPlayV1,
            host: "192.168.1.50",
            port: 7000,
            model: "Projector",
            manufacturer: "XGIMI",
            airPlayDeviceID: "AA:BB:CC:DD:EE:FF",
            airPlaySrcVers: "220.68",
            airPlayFeaturesRaw: "0x527FFFF7,0x1E",
            dlnaControlURL: nil,
            dlnaRenderingControlURL: nil,
            capabilities: [.video, .hls, .seek]
        )

        let airPlayClient = AirPlayV1CastClient(device: airPlayDevice, session: mockSession)
        try await airPlayClient.load(mediaURL: mediaURL, metadata: descriptor, subtitleURL: nil, startPosition: 30.0)
        try await airPlayClient.pause()
        try await airPlayClient.seek(to: 42.5)
        let apStatus = try await airPlayClient.fetchStatus()
        try await airPlayClient.stop()

        let apReqs = MockCastURLProtocol.recordedRequests()
        #expect(apReqs.count == 5)
        let sessionHeader = apReqs[0].headers["X-Apple-Session-ID"] ?? ""
        #expect(!sessionHeader.isEmpty)
        for req in apReqs {
            #expect(req.headers["User-Agent"] == "MediaControl/1.0")
            #expect(req.headers["X-Apple-Session-ID"] == sessionHeader)
        }
        let playBody = String(data: apReqs[0].body, encoding: .utf8) ?? ""
        #expect(apReqs[0].method == "POST" && apReqs[0].url.path == "/play")
        #expect(playBody.contains("Content-Location: \(mediaURL.absoluteString)"))
        #expect(playBody.contains("Start-Position: 0.250000"))
        #expect(apReqs[1].method == "POST" && apReqs[1].url.path == "/rate" && apReqs[1].url.query?.contains("value=0.000000") == true)
        #expect(apReqs[2].method == "POST" && apReqs[2].url.path == "/scrub" && apReqs[2].url.query?.contains("position=42.500") == true)
        #expect(apReqs[3].method == "GET" && apReqs[3].url.path == "/playback-info")
        #expect(apStatus.isPlaying == true && apStatus.positionSeconds == 42.5 && apStatus.durationSeconds == 120.0)
        #expect(apReqs[4].method == "POST" && apReqs[4].url.path == "/stop")

        // Part B: DLNA UPnP SOAP wire payloads
        MockCastURLProtocol.reset { req in
            let action = req.headers["SOAPACTION"] ?? ""
            if action.contains("#GetTransportInfo") {
                return (200, ["Content-Type": "text/xml; charset=utf-8"], Data("<s:Envelope><s:Body><CurrentTransportState>PLAYING</CurrentTransportState><CurrentSpeed>1</CurrentSpeed></s:Body></s:Envelope>".utf8))
            }
            if action.contains("#GetPositionInfo") {
                return (200, ["Content-Type": "text/xml; charset=utf-8"], Data("<s:Envelope><s:Body><TrackDuration>00:02:00</TrackDuration><RelTime>00:01:23</RelTime></s:Body></s:Envelope>".utf8))
            }
            if action.contains("#GetVolume") {
                return (200, ["Content-Type": "text/xml; charset=utf-8"], Data("<s:Envelope><s:Body><CurrentVolume>65</CurrentVolume></s:Body></s:Envelope>".utf8))
            }
            return (200, ["Content-Type": "text/xml; charset=utf-8"], Data("<s:Envelope><s:Body/></s:Envelope>".utf8))
        }

        let dlnaDevice = CastDevice(
            id: "dlna:renderer-1",
            name: "Bedroom TV",
            protocolKind: .dlna,
            host: "192.168.1.60",
            port: 49152,
            model: "OLED TV",
            manufacturer: "Sony",
            airPlayDeviceID: nil,
            airPlaySrcVers: nil,
            airPlayFeaturesRaw: nil,
            dlnaControlURL: URL(string: "http://192.168.1.60:49152/AVTransport/control"),
            dlnaRenderingControlURL: URL(string: "http://192.168.1.60:49152/RenderingControl/control"),
            capabilities: [.video, .hls, .seek, .volumeControl, .externalSubtitle, .mkvDirectPlay]
        )

        let dlnaClient = DLNACastClient(device: dlnaDevice, session: mockSession)
        try await dlnaClient.load(mediaURL: mediaURL, metadata: descriptor, subtitleURL: subtitleURL, startPosition: 0)
        try await dlnaClient.pause()
        try await dlnaClient.seek(to: 83.0)
        let dlnaStatus = try await dlnaClient.fetchStatus()
        try await dlnaClient.setVolume(0.75)
        try await dlnaClient.stop()

        let dlnaReqs = MockCastURLProtocol.recordedRequests()
        let actions = dlnaReqs.compactMap { $0.headers["SOAPACTION"] }
        for expected in ["#SetAVTransportURI\"", "#Play\"", "#Pause\"", "#Seek\"", "#GetTransportInfo\"", "#GetPositionInfo\"", "#SetVolume\"", "#Stop\""] {
            #expect(actions.contains(where: { $0.contains(expected) }))
        }

        let setURIReq = try #require(dlnaReqs.first(where: { $0.headers["SOAPACTION"]?.contains("#SetAVTransportURI\"") == true }))
        let setURIBody = String(data: setURIReq.body, encoding: .utf8) ?? ""
        #expect(setURIBody.contains("DIDL-Lite") && setURIBody.contains("CaptionInfoEx") && setURIBody.contains(subtitleURL.absoluteString))

        let seekReq = try #require(dlnaReqs.first(where: { $0.headers["SOAPACTION"]?.contains("#Seek\"") == true }))
        let seekBody = String(data: seekReq.body, encoding: .utf8) ?? ""
        #expect(seekBody.contains("<Unit>REL_TIME</Unit>") && seekBody.contains("<Target>00:01:23</Target>"))

        let volReq = try #require(dlnaReqs.first(where: { $0.headers["SOAPACTION"]?.contains("#SetVolume\"") == true }))
        let volBody = String(data: volReq.body, encoding: .utf8) ?? ""
        #expect(volReq.url.path == "/RenderingControl/control" && volBody.contains("<DesiredVolume>75</DesiredVolume>"))

        #expect(dlnaStatus.isPlaying == true && dlnaStatus.positionSeconds == 83.0 && dlnaStatus.durationSeconds == 120.0 && dlnaStatus.volume == 0.65)
    }

    // MARK: - 6. C11 FFmpeg Lossless MPEG-TS Remuxer Smoke Test

    @Test func c11RemuxerMPEGTSAndHLSSmoke() throws {
        let ffmpegCandidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        guard let ffmpegPath = ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-cast-remux-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mkvURL = tempDir.appendingPathComponent("synthetic.mkv")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc=duration=2.2:size=160x120:rate=15",
            "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
            "-t", "2.2", "-c:v", "libx264", "-preset", "ultrafast",
            "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac", "-b:a", "64k",
            mkvURL.path
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        #expect(FileManager.default.fileExists(atPath: mkvURL.path))

        var probe = DKCastMediaProbe()
        let remuxer = mkvURL.path.withCString { dk_cast_remux_open_path($0, -1, false, &probe) }
        let activeRemuxer = try #require(remuxer)
        defer { dk_cast_remux_close(activeRemuxer) }

        #expect(probe.duration_sec > 1.5 && probe.width == 160 && probe.height == 120)

        var outBuf: UnsafeMutablePointer<UInt8>?
        var outLen: Int32 = 0
        var outActualDuration: Double = 0
        let rc = dk_cast_remux_produce_ts_segment(activeRemuxer, 0.0, 2.5, true, &outBuf, &outLen, &outActualDuration)
        defer { if let outBuf { dk_cast_remux_free_buffer(outBuf) } }

        #expect(rc == 0)
        let bytes = try #require(outBuf)
        #expect(outLen > 188 && outLen % 188 == 0)
        #expect(bytes[0] == 0x47 && bytes[188] == 0x47)
        #expect(outActualDuration > 0.5)

        // Verify streaming lossless fMP4 output contains ftyp, moov, and moof atoms.
        final class FMP4Collector { var data = Data() }
        let collector = FMP4Collector()
        let fmp4RC = dk_cast_remux_stream_fmp4(activeRemuxer, 0.0, { opaque, ptr, len in
            guard let opaque, let ptr, len > 0 else { return -1 }
            Unmanaged<FMP4Collector>.fromOpaque(opaque).takeUnretainedValue().data.append(ptr, count: Int(len))
            return len
        }, Unmanaged.passUnretained(collector).toOpaque())
        #expect(fmp4RC == 0)
        #expect(collector.data.count > 1024)
        #expect(collector.data.range(of: Data("ftyp".utf8)) != nil)
        #expect(collector.data.range(of: Data("moov".utf8)) != nil)
        #expect(collector.data.range(of: Data("moof".utf8)) != nil)

        // Verify real-time VideoToolbox + libass burn-in MPEG-TS output contains valid 188-byte TS packets.
        let sampleASS = CastSubtitleConverter.convertToASS(
            text: "1\n00:00:00,000 --> 00:00:02,000\nDonby Burn-In Subtitle\n",
            fileExtension: "srt"
        )
        let assBytes = Data(sampleASS.utf8)
        let burnCollector = FMP4Collector()
        let burnRC: Int32 = assBytes.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
            return dk_cast_remux_stream_burnin_ts(activeRemuxer, 0.0, ptr, Int32(assBytes.count), 1080, { opaque, data, len in
                guard let opaque, let data, len > 0 else { return -1 }
                Unmanaged<FMP4Collector>.fromOpaque(opaque).takeUnretainedValue().data.append(data, count: Int(len))
                return len
            }, Unmanaged.passUnretained(burnCollector).toOpaque())
        }
        #expect(burnRC == 0)
        #expect(burnCollector.data.count >= 188 * 4)
        #expect(burnCollector.data[0] == 0x47)
        #expect(burnCollector.data[188] == 0x47)
    }

    // MARK: - 7. Opt-In Live LAN Device Verification (DONBY_LIVE_CAST_TEST=1)

    @Test func liveLANDeviceVerification() async throws {
        guard ProcessInfo.processInfo.environment["DONBY_LIVE_CAST_TEST"] == "1" else { return }
        let ffmpegCandidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        let ffmpegPath = try #require(ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }))

        let controller = await MainActor.run { DonbyCastController.shared }
        await MainActor.run { controller.startDiscovery() }
        try await Task.sleep(nanoseconds: 3_500_000_000)
        let devices = await MainActor.run { controller.discoveredDevices }
        print("[LIVE-CAST] Discovered \(devices.count) device(s):")
        for d in devices {
            print("  - \(d.name) | \(d.protocolBadge) | \(d.host):\(d.port) | model=\(d.model ?? "-")")
        }
        #expect(!devices.isEmpty)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("donby-live-cast-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mkvHevc10Opus = tempDir.appendingPathComponent("sample_1080p_hevc10_opus.mkv")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=duration=14:size=1920x1080:rate=24",
            "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
            "-t", "14", "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-pix_fmt", "p010le",
            "-b:v", "4000k", "-g", "24", "-c:a", "libopus", "-b:a", "96k", mkvHevc10Opus.path
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let meta = CastMediaDescriptor(
            itemId: "live-hevc10-mkv", title: "Donby 1080p HEVC 10-bit Lossless Test",
            durationSeconds: 14, containerExtension: "mkv", videoCodec: "hevc", audioCodec: "opus", startPositionSeconds: 0
        )

        // Test 1: Pick AirPlay entry on Xiaoming Q2 Pro -> verifies automatic failover to same-host DLNA lossless fMP4 + Seek!
        if let ap = devices.first(where: { $0.protocolKind == .airPlayV1 && $0.name.contains("小明") }) {
            print("[LIVE-CAST] Starting cast to AirPlay entry: \(ap.name) (\(ap.host):\(ap.port))")
            await controller.startCasting(device: ap, media: meta, source: .localFile(mkvHevc10Opus), subtitle: nil, deliveryMode: .auto)
            try await Task.sleep(nanoseconds: 4_000_000_000)
            let snap1 = await MainActor.run { (controller.phase, controller.activeDevice?.name, controller.activeDevice?.protocolBadge, controller.activeDeliverySummary, controller.remoteStatus) }
            print("[LIVE-CAST] After start (t+4s): phase=\(snap1.0) dev=\(snap1.1 ?? "-") [\(snap1.2 ?? "-")] summary=\(snap1.3) status=\(snap1.4)")
            #expect(snap1.0.isActive)

            await MainActor.run { controller.seek(to: 6.0) }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let snap2 = await MainActor.run { (controller.phase, controller.remoteStatus) }
            print("[LIVE-CAST] After seek(6s): phase=\(snap2.0) status=\(snap2.1)")
            #expect(snap2.1.positionSeconds >= 5.0)

            let finalPos = await controller.stopCasting()
            print("[LIVE-CAST] Stopped cleanly at \(String(format: "%.1f", finalPos))s")
        }
        await MainActor.run { controller.stopDiscovery() }
    }

    // MARK: - 8. Cross-Host Redirect Auth Header Stripping

    @Test func crossHostRedirectStripsSensitiveAuthHeaders() {
        let origin = URL(string: "https://emby.example.com/videos/1/stream.mkv")!
        let sameHostTarget = URL(string: "https://EMBY.EXAMPLE.COM/videos/1/direct.mkv")!
        let crossHostTarget = URL(string: "https://cdn.thirdparty.test/object.mkv")!

        func makeRedirectRequest(to url: URL) -> URLRequest {
            var req = URLRequest(url: url)
            req.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
            req.setValue("MediaBrowser Token=\"tok\"", forHTTPHeaderField: "X-Emby-Authorization")
            req.setValue("tok", forHTTPHeaderField: "X-Emby-Token")
            req.setValue("tok2", forHTTPHeaderField: "x-mediabrowser-token")
            req.setValue("sid=abc", forHTTPHeaderField: "Cookie")
            req.setValue("Basic xyz", forHTTPHeaderField: "Proxy-Authorization")
            req.setValue("Donby/Test", forHTTPHeaderField: "User-Agent")
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            return req
        }

        let sameSanitized = CrossHostAuthRedirectPolicy.sanitizedRedirectRequest(
            from: origin, responseURL: origin, newRequest: makeRedirectRequest(to: sameHostTarget)
        )
        #expect(sameSanitized.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(sameSanitized.value(forHTTPHeaderField: "X-Emby-Token") == "tok")
        #expect(sameSanitized.value(forHTTPHeaderField: "Cookie") == "sid=abc")

        let crossSanitized = CrossHostAuthRedirectPolicy.sanitizedRedirectRequest(
            from: origin, responseURL: origin, newRequest: makeRedirectRequest(to: crossHostTarget)
        )
        #expect(crossSanitized.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(crossSanitized.value(forHTTPHeaderField: "X-Emby-Authorization") == nil)
        #expect(crossSanitized.value(forHTTPHeaderField: "X-Emby-Token") == nil)
        #expect(crossSanitized.value(forHTTPHeaderField: "X-MediaBrowser-Token") == nil)
        #expect(crossSanitized.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(crossSanitized.value(forHTTPHeaderField: "Proxy-Authorization") == nil)
        #expect(crossSanitized.value(forHTTPHeaderField: "User-Agent") == "Donby/Test")
        #expect(crossSanitized.value(forHTTPHeaderField: "Range") == "bytes=0-1023")

        let crossSchemeTarget = URL(string: "http://emby.example.com/Videos/1/stream")!
        let crossSchemeSanitized = CrossHostAuthRedirectPolicy.sanitizedRedirectRequest(
            from: origin, responseURL: origin, newRequest: makeRedirectRequest(to: crossSchemeTarget)
        )
        #expect(crossSchemeSanitized.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(crossSchemeSanitized.value(forHTTPHeaderField: "X-Emby-Token") == nil)
        #expect(crossSchemeSanitized.value(forHTTPHeaderField: "Cookie") == nil)

        let crossPortTarget = URL(string: "https://emby.example.com:8443/Videos/1/stream")!
        let crossPortSanitized = CrossHostAuthRedirectPolicy.sanitizedRedirectRequest(
            from: origin, responseURL: origin, newRequest: makeRedirectRequest(to: crossPortTarget)
        )
        #expect(crossPortSanitized.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(crossPortSanitized.value(forHTTPHeaderField: "X-Emby-Token") == nil)
        #expect(crossPortSanitized.value(forHTTPHeaderField: "Cookie") == nil)
    }

    // MARK: - 9. Cast HTTP Hardening (Connection Cap, Header Timeout, No Wildcard CORS)

    @Test func localMediaServerHardeningHeadersCapAndTimeout() async throws {
        #expect(CastLocalMediaServer.maxActiveConnections == 32)
        #expect(CastLocalMediaServer.headerReadTimeoutSeconds == 5.0)

        let hdr = String(decoding: CastHTTPHelper.buildHeader(statusLine: "200 OK", contentType: "text/plain", contentLength: 2), as: UTF8.self)
        #expect(!hdr.lowercased().contains("access-control-allow-origin"))

        let server = CastLocalMediaServer()
        defer { server.stop() }
        let port = try server.start()

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var optReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/cast/tok/media.mp4")!)
        optReq.httpMethod = "OPTIONS"
        let (_, optResp) = try await session.data(for: optReq)
        let optHTTP = try #require(optResp as? HTTPURLResponse)
        #expect(optHTTP.statusCode == 204)
        #expect(optHTTP.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == nil)

        func openRawSocket(port: UInt16) -> Int32 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return -1 }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if !ok { close(fd); return -1 }
            return fd
        }

        var fds: [Int32] = []
        defer { fds.forEach { close($0) } }
        for _ in 0..<(CastLocalMediaServer.maxActiveConnections + 8) {
            let fd = openRawSocket(port: port)
            if fd >= 0 { fds.append(fd) }
        }
        try await Task.sleep(nanoseconds: 250_000_000)

        var closedCount = 0
        for fd in fds {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            if poll(&pfd, 1, 0) > 0 {
                var byte: UInt8 = 0
                if recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) <= 0 { closedCount += 1 }
            }
        }
        #expect(closedCount >= 1)

        // Wait for header-read timeout on an open idle socket (5s + margin)
        let idleFD = fds.first { fd in
            var byte: UInt8 = 0
            return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0
        }
        if let idleFD {
            var tv = timeval(tv_sec: 7, tv_usec: 0)
            setsockopt(idleFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf: UInt8 = 0
            let n = recv(idleFD, &buf, 1, 0)
            #expect(n == 0)
        }
    }
}
