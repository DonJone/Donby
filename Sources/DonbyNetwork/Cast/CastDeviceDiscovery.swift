import Foundation
import Network
import Darwin
import DonbyCore

@MainActor
public final class CastDeviceDiscovery: ObservableObject {

    @Published public private(set) var devices: [CastDevice] = []
    @Published public private(set) var isScanning: Bool = false

    private let browserQueue = DispatchQueue(label: "com.donby.cast.discovery.bonjour", qos: .userInitiated)
    private let resolveQueue = DispatchQueue(label: "com.donby.cast.discovery.resolve", qos: .userInitiated, attributes: .concurrent)
    private let probeSession: URLSession
    private let teardownBox = DiscoveryTeardownBox()

    private var discoveryGeneration: UInt64 = 0
    private var airPlayDevices: [String: CastDevice] = [:]
    private var serviceNameToAirPlayID: [String: String] = [:]
    private var discoveredAirPlayResults: [String: NWBrowser.Result] = [:]
    private var airPlayProbeTasks: [String: Task<Void, Never>] = [:]

    private var dlnaDevices: [String: CastDevice] = [:]
    private var nonRendererLocationCache: [String: Date] = [:]
    private var ssdpLoopTask: Task<Void, Never>?
    private var ssdpBurstTask: Task<Void, Never>?

    private nonisolated static let ssdpMulticastGroup = "239.255.255.250"
    private nonisolated static let ssdpMulticastPort: UInt16 = 1900
    private static let ssdpRefreshIntervalNs: UInt64 = 12_000_000_000

    public init() {
        self.probeSession = CastNetworkUtilities.makeEphemeralSession(
            requestTimeout: 2.5,
            resourceTimeout: 3.0,
            maxConnectionsPerHost: 4
        )
    }

    deinit {
        teardownBox.cancelAll()
        probeSession.invalidateAndCancel()
    }

    // MARK: - Public Control

    public func startDiscovery() {
        if isScanning {
            refreshNow()
            return
        }
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        isScanning = true
        teardownBox.begin(generation: generation)

        DonbyLogger.shared.log("Cast discovery started (AirPlay + DLNA)", level: .info, subsystem: "Cast")
        startAirPlayBrowser(generation: generation)
        startSSDPLoop(generation: generation)
    }

    public func refreshNow() {
        let generation = discoveryGeneration
        teardownBox.begin(generation: generation)
        DonbyLogger.shared.log("Cast discovery manual refresh triggered", level: .debug, subsystem: "Cast")
        for (serviceName, result) in discoveredAirPlayResults {
            scheduleAirPlayProbe(serviceName: serviceName, result: result, generation: generation)
        }
        triggerSSDPBurst(generation: generation)
    }

    public func stopDiscovery() {
        guard isScanning || ssdpLoopTask != nil || ssdpBurstTask != nil else { return }
        discoveryGeneration &+= 1
        isScanning = false
        teardownBox.cancelAll()

        airPlayProbeTasks.values.forEach { $0.cancel() }
        airPlayProbeTasks.removeAll()
        ssdpBurstTask?.cancel()
        ssdpBurstTask = nil
        ssdpLoopTask?.cancel()
        ssdpLoopTask = nil

        DonbyLogger.shared.log("Cast discovery stopped", level: .info, subsystem: "Cast")
    }

    // MARK: - AirPlay Bonjour Discovery

    private func startAirPlayBrowser(generation: UInt64) {
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_airplay._tcp", domain: nil)
        let browser = NWBrowser(for: descriptor, using: params)

        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                DonbyLogger.shared.log("Cast AirPlay browser failed: \(error.localizedDescription)", level: .warning, subsystem: "Cast")
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, changes in
            Task { @MainActor [weak self] in
                guard let self, self.discoveryGeneration == generation else { return }
                self.handleAirPlayBrowseUpdate(results: results, changes: changes, generation: generation)
            }
        }

        teardownBox.setBrowser(browser)
        browser.start(queue: browserQueue)
    }

    private func handleAirPlayBrowseUpdate(
        results: Set<NWBrowser.Result>,
        changes: Set<NWBrowser.Result.Change>,
        generation: UInt64
    ) {
        for change in changes {
            switch change {
            case .removed(let oldResult):
                guard let name = serviceName(from: oldResult.endpoint) else { continue }
                airPlayProbeTasks.removeValue(forKey: name)?.cancel()
                discoveredAirPlayResults.removeValue(forKey: name)
                if let removedID = serviceNameToAirPlayID.removeValue(forKey: name) {
                    airPlayDevices.removeValue(forKey: removedID)
                    rebuildDevicesList()
                }
            case .added(let newResult), .changed(_, let newResult, _):
                guard let name = serviceName(from: newResult.endpoint) else { continue }
                discoveredAirPlayResults[name] = newResult
                scheduleAirPlayProbe(serviceName: name, result: newResult, generation: generation)
            case .identical:
                break
            @unknown default:
                break
            }
        }

        if changes.isEmpty && !results.isEmpty {
            for result in results {
                if let name = serviceName(from: result.endpoint), discoveredAirPlayResults[name] == nil {
                    discoveredAirPlayResults[name] = result
                    scheduleAirPlayProbe(serviceName: name, result: result, generation: generation)
                }
            }
        }
    }

    private func scheduleAirPlayProbe(serviceName: String, result: NWBrowser.Result, generation: UInt64) {
        airPlayProbeTasks[serviceName]?.cancel()
        let txt = extractTXTRecord(from: result.metadata)
        let endpoint = result.endpoint
        let session = self.probeSession
        let queue = self.resolveQueue

        airPlayProbeTasks[serviceName] = Task { [weak self] in
            guard let resolved = await Self.resolveEndpointToIPv4(endpoint: endpoint, queue: queue, timeoutSeconds: 2.5),
                  !Task.isCancelled else { return }

            let localIPs = CastNetworkUtilities.localIPv4Addresses()
            if localIPs.contains(resolved.host) || resolved.host == "127.0.0.1" || resolved.host.hasPrefix("127.") {
                DonbyLogger.shared.log(
                    "Cast discovery skipped local AirPlay receiver: \(serviceName) (\(resolved.host))",
                    level: .debug,
                    subsystem: "Cast"
                )
                return
            }

            let device = await Self.classifyAirPlayDevice(
                serviceName: serviceName, host: resolved.host, port: resolved.port, txt: txt, session: session
            )
            if Task.isCancelled { return }

            await MainActor.run { [weak self] in
                guard let self, self.discoveryGeneration == generation else { return }
                if let prevID = self.serviceNameToAirPlayID[serviceName], prevID != device.id {
                    self.airPlayDevices.removeValue(forKey: prevID)
                }
                self.serviceNameToAirPlayID[serviceName] = device.id
                self.airPlayDevices[device.id] = device
                self.rebuildDevicesList()
                DonbyLogger.shared.log(
                    "Cast discovered AirPlay device: \(device.name) [\(device.protocolKind.badgeTitle)] \(device.host):\(device.port)",
                    level: .info,
                    subsystem: "Cast"
                )
            }
        }
    }

    private func serviceName(from endpoint: NWEndpoint) -> String? {
        if case .service(let name, _, _, _) = endpoint { return name }
        return nil
    }

    private func extractTXTRecord(from metadata: NWBrowser.Result.Metadata) -> [String: String] {
        guard case .bonjour(let txtRecord) = metadata else { return [:] }
        var dict = txtRecord.dictionary
        for key in ["model", "srcvers", "protovers", "features", "deviceid", "flags", "manufacturer"] where dict[key] == nil {
            switch txtRecord.getEntry(for: key) {
            case .string(let value):
                dict[key] = value
            case .data(let data):
                if let value = String(data: data, encoding: .utf8) { dict[key] = value }
            default:
                break
            }
        }
        return dict
    }

    private nonisolated static func resolveEndpointToIPv4(
        endpoint: NWEndpoint,
        queue: DispatchQueue,
        timeoutSeconds: Double
    ) async -> (host: String, port: Int)? {
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }

        let connection = NWConnection(to: endpoint, using: params)
        let box = OneShotResolveBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation: continuation, connection: connection)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let resolved = connection.currentPath?.remoteEndpoint.flatMap(extractHostPort)
                        box.finish(with: resolved)
                    case .failed, .cancelled:
                        box.finish(with: nil)
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeoutSeconds) { box.finish(with: nil) }
            }
        } onCancel: {
            box.finish(with: nil)
        }
    }

    private nonisolated static func extractHostPort(from endpoint: NWEndpoint) -> (host: String, port: Int)? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let portInt = Int(port.rawValue)
        guard portInt > 0 else { return nil }

        switch host {
        case .ipv4(let ipv4):
            let b = [UInt8](ipv4.rawValue)
            guard b.count == 4 else { return nil }
            return ("\(b[0]).\(b[1]).\(b[2]).\(b[3])", portInt)
        case .name(let hostName, _):
            return CastNetworkUtilities.resolveHostToIPv4(hostName).map { ($0, portInt) }
        case .ipv6(let ipv6):
            let b = [UInt8](ipv6.rawValue)
            if b.count == 16, b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF {
                return ("\(b[12]).\(b[13]).\(b[14]).\(b[15])", portInt)
            }
            return nil
        @unknown default:
            return nil
        }
    }

    private nonisolated static func classifyAirPlayDevice(
        serviceName: String,
        host: String,
        port: Int,
        txt: [String: String],
        session: URLSession
    ) async -> CastDevice {
        var model = txt["model"]
        var srcvers = txt["srcvers"]
        var featuresRaw = txt["features"]
        var deviceID = txt["deviceid"]
        var serverInfoProtoVers: String?
        var serverInfoStatus = 0
        var serverInfoValidPlist = false

        if let url = URL(string: "http://\(host):\(port)/server-info") {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 1.5
            request.setValue("MediaControl/1.0", forHTTPHeaderField: "User-Agent")

            if let (data, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse {
                serverInfoStatus = http.statusCode
                if http.statusCode == 200, !data.isEmpty,
                   let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                    serverInfoValidPlist = true
                    serverInfoProtoVers = plist["protovers"] as? String
                    model = model ?? (plist["model"] as? String)
                    srcvers = srcvers ?? (plist["srcvers"] as? String)
                    deviceID = deviceID ?? (plist["deviceid"] as? String)
                    if featuresRaw == nil {
                        featuresRaw = (plist["features"] as? String)
                            ?? (plist["features"] as? NSNumber).map { String($0.uint64Value) }
                    }
                }
            }
        }

        let features64 = CastNetworkUtilities.parseAirPlayFeatures(featuresRaw)
        let hasAirPlay2Bit = (features64 & (UInt64(1) << 48)) != 0
        let srcMajor = Int(srcvers?.split(separator: ".").first ?? "") ?? 0

        let protocolKind: CastProtocolKind
        if serverInfoStatus == 200 && serverInfoProtoVers == "1.0" {
            protocolKind = .airPlayV1
        } else if hasAirPlay2Bit || (srcMajor >= 360 && (serverInfoStatus == 403 || serverInfoStatus == 404 || !serverInfoValidPlist)) {
            protocolKind = .airPlayV2
        } else if (serverInfoStatus == 200 && serverInfoValidPlist) || (srcMajor > 0 && srcMajor < 360 && !hasAirPlay2Bit) {
            protocolKind = .airPlayV1
        } else {
            protocolKind = .airPlayV2
        }

        let normalizedID = deviceID.flatMap { $0.isEmpty ? nil : "airplay:\($0.lowercased())" } ?? "airplay:\(host):\(port)"
        let capabilities: CastDeviceCapability = protocolKind == .airPlayV1
            ? [.video, .hls, .seek]
            : [.video, .hls, .seek, .externalSubtitle]

        return CastDevice(
            id: normalizedID,
            name: serviceName,
            protocolKind: protocolKind,
            host: host,
            port: port,
            model: model,
            manufacturer: txt["manufacturer"],
            airPlayDeviceID: deviceID,
            airPlaySrcVers: srcvers,
            airPlayFeaturesRaw: featuresRaw,
            dlnaControlURL: nil,
            dlnaRenderingControlURL: nil,
            capabilities: capabilities
        )
    }

    // MARK: - SSDP / DLNA Discovery

    private func startSSDPLoop(generation: UInt64) {
        ssdpLoopTask?.cancel()
        ssdpLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.discoveryGeneration == generation, self.isScanning else { return }
                await self.runSSDPScan(generation: generation)
                do {
                    try await Task.sleep(nanoseconds: Self.ssdpRefreshIntervalNs)
                } catch {
                    return
                }
            }
        }
    }

    private func triggerSSDPBurst(generation: UInt64) {
        ssdpBurstTask?.cancel()
        ssdpBurstTask = Task { [weak self] in
            guard let self else { return }
            await self.runSSDPScan(generation: generation)
        }
    }

    private func runSSDPScan(generation: UInt64) async {
        let teardown = self.teardownBox
        let responses = await Task.detached(priority: .utility) {
            Self.performSSDPMulticastScan(teardownBox: teardown, generation: generation, durationSeconds: 2.5)
        }.value

        if Task.isCancelled || discoveryGeneration != generation { return }

        let now = Date()
        nonRendererLocationCache = nonRendererLocationCache.filter { now.timeIntervalSince($0.value) < 60.0 }

        var prioritized: [String] = []
        var fallback: [String] = []
        var seen = Set<String>()
        for response in responses {
            guard let location = response.location, seen.insert(location).inserted,
                  nonRendererLocationCache[location] == nil else { continue }
            let hint = "\(response.st ?? "") \(response.usn ?? "")".lowercased()
            if hint.contains("mediarenderer") || hint.contains("avtransport") {
                prioritized.append(location)
            } else {
                fallback.append(location)
            }
        }

        let orderedLocations = Array((prioritized + fallback).prefix(24))
        guard !orderedLocations.isEmpty else { return }

        let session = self.probeSession
        await withTaskGroup(of: (location: String, device: CastDevice?).self) { group in
            for location in orderedLocations {
                group.addTask { (location, await Self.fetchAndParseDLNADevice(locationString: location, session: session)) }
            }
            for await result in group {
                if Task.isCancelled || discoveryGeneration != generation { group.cancelAll(); return }
                if let device = result.device {
                    let isNew = dlnaDevices[device.id] == nil
                    dlnaDevices[device.id] = device
                    rebuildDevicesList()
                    if isNew {
                        DonbyLogger.shared.log("Cast discovered DLNA device: \(device.name) \(device.host):\(device.port)", level: .info, subsystem: "Cast")
                    }
                } else {
                    nonRendererLocationCache[result.location] = Date()
                }
            }
        }
    }

    private struct SSDPResponse: Sendable {
        let location: String?
        let st: String?
        let usn: String?
    }

    private nonisolated static func performSSDPMulticastScan(
        teardownBox: DiscoveryTeardownBox,
        generation: UInt64,
        durationSeconds: Double
    ) -> [SSDPResponse] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        guard teardownBox.registerSSDPSocket(fd, generation: generation) else {
            close(fd)
            return []
        }
        defer {
            teardownBox.unregisterSSDPSocket(fd)
            close(fd)
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var ttl: UInt8 = 4
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        if let lanIP = CastNetworkUtilities.fallbackLANIPv4() {
            var ifaceAddr = in_addr()
            if lanIP.withCString({ inet_pton(AF_INET, $0, &ifaceAddr) == 1 }) {
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ifaceAddr, socklen_t(MemoryLayout<in_addr>.size))
            }
        }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr.s_addr = INADDR_ANY.bigEndian
        let bound = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard bound else { return [] }

        var recvTimeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout<timeval>.size))

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = ssdpMulticastPort.bigEndian
        _ = ssdpMulticastGroup.withCString { inet_pton(AF_INET, $0, &destAddr.sin_addr) }

        let targets = ["urn:schemas-upnp-org:device:MediaRenderer:1", "ssdp:all"]
        func sendBurst() {
            for target in targets {
                let packet = "M-SEARCH * HTTP/1.1\r\nHOST: \(ssdpMulticastGroup):\(ssdpMulticastPort)\r\n"
                    + "MAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(target)\r\nUSER-AGENT: Donby/1.0 UPnP/1.1\r\n\r\n"
                guard let data = packet.data(using: .utf8) else { continue }
                data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    withUnsafePointer(to: &destAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            _ = sendto(fd, base, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        let start = Date()
        let secondBurstTime = start.addingTimeInterval(0.3)
        let deadline = start.addingTimeInterval(durationSeconds)
        var sentSecond = false
        var responses: [SSDPResponse] = []
        var buffer = [UInt8](repeating: 0, count: 4096)

        sendBurst()

        while Date() < deadline && !Task.isCancelled && teardownBox.isActive(generation: generation) {
            if !sentSecond && Date() >= secondBurstTime { sendBurst(); sentSecond = true }
            var sender = sockaddr_storage()
            var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let bytesRead = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &senderLen) }
            }
            if bytesRead > 0 {
                let data = Data(buffer[0..<bytesRead])
                if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                   let parsed = parseSSDPDatagram(text) {
                    responses.append(parsed)
                }
            } else if bytesRead == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                break
            }
        }
        return responses
    }

    private nonisolated static func parseSSDPDatagram(_ text: String) -> SSDPResponse? {
        let headers = CastNetworkUtilities.parseSSDPHeaders(text)
        guard let location = headers["LOCATION"], !location.isEmpty else { return nil }
        return SSDPResponse(location: location, st: headers["ST"], usn: headers["USN"])
    }

    private nonisolated static func fetchAndParseDLNADevice(locationString: String, session: URLSession) async -> CastDevice? {
        guard let locationURL = URL(string: locationString),
              let scheme = locationURL.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let locationHost = locationURL.host, !locationHost.isEmpty else { return nil }

        var request = URLRequest(url: locationURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.5
        request.setValue("Donby/1.0 UPnP/1.1", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty,
              let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }

        let baseURL = CastNetworkUtilities.extractXMLTag("URLBase", from: xml)
            .flatMap(URL.init(string:))
            .flatMap { $0.host != nil ? $0 : nil } ?? locationURL

        var avTransportURL: URL?
        var renderingURL: URL?
        for block in CastNetworkUtilities.extractAllXMLBlocks("service", from: xml) {
            guard let serviceType = CastNetworkUtilities.extractXMLTag("serviceType", from: block)?.lowercased(),
                  let controlPath = CastNetworkUtilities.extractXMLTag("controlURL", from: block),
                  !controlPath.isEmpty else { continue }
            if serviceType.contains("avtransport:1") || serviceType.contains("avtransport:2") {
                avTransportURL = CastNetworkUtilities.resolveRelativeURL(controlPath, against: baseURL)
            } else if serviceType.contains("renderingcontrol:1") || serviceType.contains("renderingcontrol:2") {
                renderingURL = CastNetworkUtilities.resolveRelativeURL(controlPath, against: baseURL)
            }
        }

        guard let avTransportURL else { return nil }

        func nonEmptyTag(_ tag: String) -> String? {
            CastNetworkUtilities.extractXMLTag(tag, from: xml).flatMap { $0.isEmpty ? nil : $0 }
        }
        let friendlyName = nonEmptyTag("friendlyName") ?? locationHost
        let resolvedHost = avTransportURL.host ?? locationHost
        let resolvedPort = avTransportURL.port ?? locationURL.port ?? (scheme == "https" ? 443 : 80)
        if resolvedHost == "127.0.0.1" || resolvedHost.hasPrefix("127.") { return nil }

        let udnKey: String
        if let rawUDN = nonEmptyTag("UDN") {
            udnKey = rawUDN.lowercased().hasPrefix("uuid:") ? String(rawUDN.dropFirst(5)) : rawUDN
        } else {
            udnKey = "\(resolvedHost):\(resolvedPort)"
        }

        return CastDevice(
            id: "dlna:\(udnKey)",
            name: friendlyName,
            protocolKind: .dlna,
            host: resolvedHost,
            port: resolvedPort,
            model: nonEmptyTag("modelName"),
            manufacturer: nonEmptyTag("manufacturer"),
            dlnaControlURL: avTransportURL,
            dlnaRenderingControlURL: renderingURL,
            capabilities: [.video, .hls, .seek, .volumeControl, .externalSubtitle, .mkvDirectPlay]
        )
    }

    // MARK: - Deterministic Sorting

    private func rebuildDevicesList() {
        var merged = airPlayDevices
        for (id, device) in dlnaDevices { merged[id] = device }

        let all = Array(merged.values)
        var groupBestRank: [String: Int] = [:]
        for device in all {
            let key = device.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            groupBestRank[key] = min(groupBestRank[key] ?? Int.max, device.protocolKind.priorityRank)
        }

        devices = all.sorted { lhs, rhs in
            let lKey = lhs.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rKey = rhs.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let lBest = groupBestRank[lKey] ?? lhs.protocolKind.priorityRank
            let rBest = groupBestRank[rKey] ?? rhs.protocolKind.priorityRank
            if lBest != rBest { return lBest < rBest }

            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            if lhs.protocolKind.priorityRank != rhs.protocolKind.priorityRank {
                return lhs.protocolKind.priorityRank < rhs.protocolKind.priorityRank
            }
            return lhs.id < rhs.id
        }
    }
}

// MARK: - Thread-Safe Concurrency Helpers

private final class DiscoveryTeardownBox: @unchecked Sendable {
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var activeSSDPSockets: Set<Int32> = []
    private var currentGeneration: UInt64 = 0
    private var cancelled = false

    func begin(generation: UInt64) {
        lock.lock(); currentGeneration = generation; cancelled = false; lock.unlock()
    }

    func isActive(generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !cancelled && currentGeneration == generation
    }

    func setBrowser(_ newBrowser: NWBrowser) {
        lock.lock()
        let old = browser; browser = newBrowser
        lock.unlock()
        old?.cancel()
    }

    func registerSSDPSocket(_ fd: Int32, generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled && currentGeneration == generation else { return false }
        activeSSDPSockets.insert(fd)
        return true
    }

    func unregisterSSDPSocket(_ fd: Int32) {
        lock.lock(); activeSSDPSockets.remove(fd); lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        cancelled = true
        let currentBrowser = browser; browser = nil
        let sockets = activeSSDPSockets
        lock.unlock()
        currentBrowser?.cancel()
        for fd in sockets { _ = shutdown(fd, SHUT_RDWR) }
    }
}

private final class OneShotResolveBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(host: String, port: Int)?, Never>?
    private var connection: NWConnection?
    private var finished = false

    func install(continuation: CheckedContinuation<(host: String, port: Int)?, Never>, connection: NWConnection) {
        lock.lock()
        let done = finished
        if !done { self.continuation = continuation; self.connection = connection }
        lock.unlock()
        if done { connection.cancel(); continuation.resume(returning: nil) }
    }

    func finish(with value: (host: String, port: Int)?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation; let conn = connection
        continuation = nil; connection = nil
        lock.unlock()
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        cont?.resume(returning: value)
    }
}
