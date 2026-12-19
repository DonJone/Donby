import Foundation
import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

extension AppState {
    public func updateServerInList(_ updated: EmbyServerConfig) {
        if let idx = servers.firstIndex(where: { $0.id == updated.id }) {
            let old = servers[idx]
            var nextServers = servers
            nextServers[idx] = updated
            servers = (old.isPinned != updated.isPinned)
                ? SidebarOrderingPolicy.normalizedServers(nextServers)
                : nextServers
            if old.strmUsePath != updated.strmUsePath
                || old.cache302Request != updated.cache302Request
                || old.mainLineURL != updated.mainLineURL {
                let serverId = updated.id
                Task { await EmbyClient.shared.invalidatePlaybackCaches(serverId: serverId) }
            }
        } else {
            servers = SidebarOrderingPolicy.normalizedServers(servers + [updated])
        }
    }

    public func toggleServerPin(_ server: EmbyServerConfig) {
        guard let existing = servers.first(where: { $0.id == server.id }) else { return }
        let willPin = !existing.isPinned
        let updated = SidebarOrderingPolicy.togglingServerPin(id: server.id, in: servers)
        performWithoutHomeShelfRefresh {
            servers = updated
        }
        showToast(willPin ? L10n.t("server.app.text.002", "已置顶") : L10n.t("server.app.text.001", "已取消置顶"), icon: willPin ? "pin.fill" : "pin.slash")
    }

    public func moveServer(draggedId: UUID, toTargetId: UUID, persist: Bool = true) {
        let updated = SidebarOrderingPolicy.movingServer(
            draggedId: draggedId,
            toTargetId: toTargetId,
            in: servers
        )
        guard updated != servers else { return }
        performWithoutHomeShelfRefresh {
            if persist {
                servers = updated
            } else {
                performWithoutServerDiskSave {
                    servers = updated
                }
            }
        }
    }

    func updateServerLastWatchedDate(for serverId: UUID, date: Date) {
        guard let idx = servers.firstIndex(where: { $0.id == serverId }) else { return }
        performWithoutHomeShelfRefresh {
            servers[idx].lastWatchedDate = date
        }
    }

    public func deleteServer(_ server: EmbyServerConfig) {
        var updatedServers = servers
        updatedServers.removeAll { $0.id == server.id }
        var nextActiveId = activeServerId
        var nextOpenedId = openedServerId
        if updatedServers.isEmpty {
            let emptySlot = DemoServerData.makeDefaultUHDServer()
            updatedServers = [emptySlot]
            nextActiveId = emptySlot.id
        }
        if nextOpenedId == server.id { nextOpenedId = nil }
        if nextActiveId == server.id { nextActiveId = updatedServers.first?.id }
        performBatchedHomeShelfUpdate {
            servers = updatedServers
            if activeServerId != nextActiveId { activeServerId = nextActiveId }
            if openedServerId != nextOpenedId { openedServerId = nextOpenedId }
        }
        syncSingleServerDefaultStartupIfNeeded()
        showToast(L10n.f("server.app.toast.003", "已删除服务器 %@", "\(server.name)"), icon: "trash.fill")
    }

    func syncSingleServerDefaultStartupIfNeeded() {
        let configured = servers.filter { !$0.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if configured.count == 1, let sole = configured.first {
            let soleId = sole.id.uuidString
            if defaultStartupServerId != soleId {
                defaultStartupServerId = soleId
            }
        } else if !defaultStartupServerId.isEmpty,
                  !configured.contains(where: { $0.id.uuidString == defaultStartupServerId }) {
            defaultStartupServerId = ""
        }
    }

    public func importServerFromClipboard(into existingSlot: EmbyServerConfig? = nil) {
        guard let raw = NSPasteboard.general.string(forType: .string),
              let parsed = ServerTextParser.parseClipboardText(raw) else {
            showToast(L10n.t("server.app.toast.004", "剪贴板中未识别到服务器地址"), icon: "exclamationmark.circle.fill", isError: true)
            return
        }
        let targetSlot = existingSlot ?? servers.first(where: { $0.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        var draft = targetSlot ?? EmbyServerConfig(name: "UHDNow", host: "", port: 443, isHttps: true, username: "", iconURL: "uhd")
        draft.apply(parsed: parsed, overwriteName: true)
        presentServerEditor(for: draft)
        showToast(L10n.f("server.app.toast.005", "已识别服务器「%@」", "\(draft.name)"), icon: "wand.and.stars")
    }

    public func setDefaultHomeServer(_ server: EmbyServerConfig) {
        let wasDefault = server.isDefaultHome
        var updatedServers = servers
        for i in updatedServers.indices {
            updatedServers[i].isDefaultHome = wasDefault ? false : (updatedServers[i].id == server.id)
        }
        performWithoutHomeShelfRefresh {
            servers = updatedServers
        }
        defaultStartupServerId = wasDefault ? "" : server.id.uuidString
        showToast(wasDefault ? L10n.t("server.app.text.007", "已取消默认首页") : L10n.t("server.app.text.006", "已设为默认首页"), icon: "house.fill")
    }

    public func connectAndSaveServer(
        _ draft: EmbyServerConfig,
        uhdLoginCode: String? = nil,
        customEndpointOverride: String? = nil
    ) async throws {
        var server = draft
        server.isDemoServer = false
        if server.note == "待配置服务器地址与账号" {
            server.note = ""
        }

        let hasToken = !server.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPassword = !server.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasUsername = !server.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var usedChinaOptimizedLine = false

        if isUsingUHDExtension(for: server), let ext = DonbyAppExtensionCenter.shared.plugin {
            let result = try await ext.authenticateAndConfigureServer(
                draft: server,
                loginCode: uhdLoginCode,
                customEndpointOverride: customEndpointOverride,
                autoSyncDomains: autoSyncDomains,
                appState: self
            )
            server = result.server
            usedChinaOptimizedLine = result.usedChinaOptimizedLine
        } else {
            if server.iconURL == "uhd" {
                server.iconURL = server.type.rawValue
            }
            if hasUsername && hasPassword {
                let auth = try await EmbyClient.shared.authenticate(
                    baseURL: server.activeBaseURL,
                    username: server.username,
                    password: server.password,
                    serverType: server.type
                )
                server.accessToken = auth.accessToken ?? server.accessToken
                if let uid = auth.user?.id, !uid.isEmpty { server.userId = uid }
                if let sId = auth.serverId ?? auth.user?.serverId, !sId.isEmpty { server.serverId = sId }
            } else if hasToken {
                let users = await EmbyClient.shared.fetchUsersWithToken(
                    baseURL: server.activeBaseURL,
                    token: server.accessToken,
                    serverType: server.type
                )
                if let matched = users.first(where: { !server.username.isEmpty && $0.name.lowercased() == server.username.lowercased() }) ?? users.first {
                    server.userId = matched.id
                    if server.username.isEmpty { server.username = matched.name }
                    if let sId = matched.serverId, !sId.isEmpty { server.serverId = sId }
                } else if server.userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw NSError(
                        domain: "DonbyServerAuth",
                        code: 403,
                        userInfo: [NSLocalizedDescriptionKey: L10n.t("server.app.text.008", "无法通过该访问令牌获取用户 ID，请改用账号密码登录")]
                    )
                }
            } else if hasUsername && !hasPassword {
                let auth = try await EmbyClient.shared.authenticate(
                    baseURL: server.activeBaseURL,
                    username: server.username,
                    password: "",
                    serverType: server.type
                )
                server.accessToken = auth.accessToken ?? ""
                if let uid = auth.user?.id, !uid.isEmpty { server.userId = uid }
                if let sId = auth.serverId ?? auth.user?.serverId, !sId.isEmpty { server.serverId = sId }
            } else {
                throw NSError(
                    domain: "DonbyServerAuth",
                    code: 400,
                    userInfo: [NSLocalizedDescriptionKey: L10n.t("server.app.text.009", "请填写用户名和密码，或在高级选项中填写访问令牌")]
                )
            }

            if let sysInfo = try? await EmbyClient.shared.fetchSystemInfo(server: server) {
                let remoteName = (sysInfo.serverName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                server.serverName = remoteName.isEmpty ? server.name : remoteName
                server.serverVersion = sysInfo.version ?? ""
                if let sId = sysInfo.id, !sId.isEmpty && server.serverId.isEmpty { server.serverId = sId }
            }
            server.name = EmbyServerConfig.resolvedDisplayName(
                customName: server.name,
                remoteServerName: server.serverName,
                host: server.host,
                type: server.type
            )
            if autoSyncDomains,
               let domains = await EmbyClient.shared.fetchExtServerDomains(
                baseURL: server.activeBaseURL,
                token: server.accessToken,
                userId: server.userId,
                serverType: server.type
               ) {
                server.mergeExtDomains(domains)
            }
        }

        server.lastWatchedDate = Date()
        if server.lastLoginDate == nil {
            server.lastLoginDate = Date()
        }
        var updatedServers = servers
        if !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updatedServers.removeAll { $0.id != server.id && $0.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        if let selId = server.selectedLineId, !server.backupLines.contains(where: { $0.id == selId }) {
            server.selectedLineId = server.backupLines.first?.id
        }
        if let idx = updatedServers.firstIndex(where: { $0.id == server.id }) {
            updatedServers[idx] = server
        } else if let matchIdx = EmbyServerConfig.matchingUHDAccountIndex(for: server, in: updatedServers) {
            let oldDraftId = server.id
            let merged = server.mergedWithExistingUHDAccount(updatedServers[matchIdx])
            server = merged
            updatedServers[matchIdx] = merged
            if let caps = serverCapabilities.removeValue(forKey: oldDraftId) {
                serverCapabilities[merged.id] = caps
            }
        } else {
            updatedServers.append(server)
        }
        performBatchedHomeShelfUpdate {
            servers = SidebarOrderingPolicy.normalizedServers(updatedServers)
            activeServerId = server.id
            openedServerId = server.id
        }
        await EmbyClient.shared.invalidatePlaybackCaches(serverId: server.id)
        syncSingleServerDefaultStartupIfNeeded()
        selectedLibrary = nil
        detailStack.removeAll()
        detailOfflineFocusIds.removeAll()
        detailFocusedEpisodeMemory.removeAll()
        detailServerIdBySeriesKey.removeAll()

        let syncedCount = server.autoSyncedLineCount
        if isUsingUHDExtension(for: server) && usedChinaOptimizedLine {
            showToast(L10n.f("server.app.toast.010", "已登录 %@ · 中国大陆 CDN", "\(server.name)"), icon: "checkmark.circle.fill")
        } else if syncedCount > 0 {
            showToast(L10n.f("server.app.toast.011", "已登录 %1$@ · %2$@ 条线路", "\(server.name)", "\(syncedCount)"), icon: "checkmark.circle.fill")
        } else {
            showToast(L10n.f("server.app.toast.012", "已登录 %@", "\(server.name)"), icon: "checkmark.circle.fill")
        }

        await loadActiveServerHome(syncDomains: false, forceRefresh: true)
    }

    public func isUsingUHDExtension(for server: EmbyServerConfig) -> Bool {
        DonbyAppExtensionCenter.shared.isActive(for: server)
    }

    /// Seamlessly transitions active server views between UHD extension mode and standard Emby mode
    /// whenever the user toggles the optional UHDNow module in Settings.
    public func reloadAfterModuleToggle() {
        homeErrorMessage = nil
        selectedLibrary = nil
        detailStack.removeAll()
        detailServerIdBySeriesKey.removeAll()
        if let srv = activeServer {
            ServerHomeCacheStore.shared.clear(for: srv.id)
            performBatchedHomeShelfUpdate {
                libraryViews = []
                resumeItems = []
                nextUpItems = []
                favoriteItems = []
                latestByLibrary = [:]
            }
            carouselItems = []
            Task {
                await loadActiveServerHome(syncDomains: true, forceRefresh: true)
            }
        }
    }

    public func syncExtDomains(for serverId: UUID, showFeedback: Bool = false) async {
        guard let idx = servers.firstIndex(where: { $0.id == serverId }) else { return }
        var server = servers[idx]
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if showFeedback { showToast(L10n.t("server.app.toast.013", "请先配置服务器"), icon: "exclamationmark.triangle.fill", isError: true) }
            return
        }
        activeSyncDomainsCount += 1
        if !isSyncingDomains { isSyncingDomains = true }
        defer {
            activeSyncDomainsCount = max(0, activeSyncDomainsCount - 1)
            let next = activeSyncDomainsCount > 0
            if isSyncingDomains != next { isSyncingDomains = next }
        }

        if isUsingUHDExtension(for: server), let ext = DonbyAppExtensionCenter.shared.plugin {
            await ext.syncPlaybackDomains(for: serverId, appState: self, showFeedback: showFeedback)
            return
        }

        if server.accessToken.isEmpty && !server.username.isEmpty && !server.password.isEmpty {
            if let auth = try? await EmbyClient.shared.authenticate(baseURL: server.activeBaseURL, username: server.username, password: server.password) {
                server.accessToken = auth.accessToken ?? ""
                if let uid = auth.user?.id { server.userId = uid }
                if let currentIdx = servers.firstIndex(where: { $0.id == serverId }) {
                    var patched = servers[currentIdx]
                    patched.accessToken = server.accessToken
                    if !server.userId.isEmpty { patched.userId = server.userId }
                    performWithoutHomeShelfRefresh {
                        servers[currentIdx] = patched
                    }
                }
            }
        }

        guard !server.accessToken.isEmpty else {
            if showFeedback { showToast(L10n.t("server.app.toast.014", "请先登录服务器后再同步线路"), icon: "exclamationmark.triangle.fill", isError: true) }
            return
        }

        if let domains = await EmbyClient.shared.fetchExtServerDomains(
            baseURL: server.activeBaseURL,
            token: server.accessToken,
            userId: server.userId
        ) {
            if let currentIdx = servers.firstIndex(where: { $0.id == serverId }) {
                servers[currentIdx].mergeExtDomains(domains)
            }
            if showFeedback { showToast(L10n.f("server.app.toast.015", "已同步 %@ 条 UHD 云端线路", "\(domains.count)"), icon: "icloud.and.arrow.down.fill") }
            await pingAllLines(for: serverId)
        } else if showFeedback {
            showToast(L10n.t("server.app.toast.016", "当前服务端未部署 ServerDomains 扩展，保持现有线路"), icon: "info.circle.fill")
        }
    }

    public func switchLineImmediate(to lineId: UUID?, for serverId: UUID, triggerReload: Bool = true) {
        guard let idx = servers.firstIndex(where: { $0.id == serverId }) else { return }
        let sType = servers[idx].type
        servers[idx].selectedLineId = lineId
        let updatedServer = servers[idx]
        if let ext = DonbyMediaServiceRegistry.shared.provider(for: sType) {
            Task { await ext.invalidateCaches(serverId: serverId) }
        } else {
            Task { await EmbyClient.shared.invalidatePlaybackCaches(serverId: serverId) }
        }
        ArtworkDownloadManager.shared.clearNegativeCache()
        HomeArtworkPrewarmer.shared.cancelAll()
        if let baseURL = URL(string: updatedServer.activeBaseURL) {
            ArtworkDownloadManager.shared.prewarmOrigin(for: baseURL, server: updatedServer)
        }
        PlaybackIntentCoordinator.shared.warmServerOnConnectOrLaunch(server: updatedServer)
        let newLineName = servers[idx].activeLineName
        showToast(L10n.f("server.app.toast.017", "已切换至线路：%@", "\(newLineName)"), icon: "checkmark.circle.fill")

        if triggerReload, activeServer?.id == serverId {
            Task { await loadActiveServerHome(syncDomains: false, forceRefresh: true) }
        }
    }

    public func pingAllLines(for serverId: UUID) async {
        guard let idx = servers.firstIndex(where: { $0.id == serverId }) else { return }
        let server = servers[idx]
        guard !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        activePingLinesCount += 1
        if !isPingingLines { isPingingLines = true }
        defer {
            activePingLinesCount = max(0, activePingLinesCount - 1)
            let next = activePingLinesCount > 0
            if isPingingLines != next { isPingingLines = next }
        }

        let mainURL = server.mainLineURL
        let token = server.accessToken
        let backupSnapshot = server.backupLines
        let pingTimeout = TimeInterval(max(1, pingTimeoutSeconds))
        let extProvider = DonbyMediaServiceRegistry.shared.provider(for: server.type)

        async let mainPing: Int? = { [extProvider] in
            if let extProvider {
                return await extProvider.pingLine(server: server, line: nil)
            } else {
                return await EmbyClient.shared.pingLine(baseURL: mainURL, token: token, timeout: pingTimeout)
            }
        }()

        var linePings: [UUID: Int?] = [:]
        await withTaskGroup(of: (UUID, Int?).self) { group in
            for line in backupSnapshot {
                group.addTask {
                    let ms: Int? = if let extProvider {
                        await extProvider.pingLine(server: server, line: line)
                    } else {
                        await EmbyClient.shared.pingLine(baseURL: line.url, token: token, timeout: pingTimeout)
                    }
                    return (line.id, ms)
                }
            }
            for await (id, ms) in group { linePings[id] = ms }
        }

        let resolvedMainPing = await mainPing
        guard let currentIdx = servers.firstIndex(where: { $0.id == serverId }) else { return }
        var updatedServer = servers[currentIdx]
        updatedServer.mainLineLatencyMs = resolvedMainPing
        let checkedAt = Date()
        for i in updatedServer.backupLines.indices {
            let lineId = updatedServer.backupLines[i].id
            if let pingVal = linePings[lineId] {
                updatedServer.backupLines[i].latencyMs = pingVal
                updatedServer.backupLines[i].lastCheckedAt = checkedAt
            }
        }
        performWithoutHomeShelfRefresh {
            servers[currentIdx] = updatedServer
        }
    }

    public func handleIncomingURL(_ url: URL) {
        if TraktSyncManager.shared.handleIncomingAuthCallback(url) {
            return
        }
        if DonbyAppExtensionCenter.shared.plugin?.handleIncomingExtensionURL(url, appState: self) == true {
            return
        }

        if url.scheme?.lowercased() == "donby", url.host?.lowercased() == "watchparty" {
            WatchPartySessionManager.shared.bindAppState(self)
            if WatchPartySessionManager.shared.handleDeepLinkURL(url) == false {
                showToast(L10n.t("watchparty.error.room_not_found", "Watch Party room not found or expired"), icon: "exclamationmark.triangle.fill", isError: true)
            }
            return
        }

        if url.host?.lowercased() == "open",
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let viewName = comps.queryItems?.first(where: { $0.name == "view" })?.value {
            if viewName == "emby", let first = servers.first { openServer(first) }
            else if viewName == "servers" { selectSidebarModule(.servers) }
            else if viewName == "files" { selectSidebarModule(.files) }
            else if viewName == "records" { selectSidebarModule(.records) }
            else if viewName == "downloads" { selectSidebarModule(.downloads) }
            else if viewName == "iptv" { selectSidebarModule(.iptv) }
            else if viewName == "search" { selectSidebarModule(.search) }
            else if viewName == "settings" { selectSidebarModule(.settings) }
            else if viewName == "detail" {
                if let item = allLoadedMediaItems.first ?? resumeItems.first {
                    openDetail(for: item)
                }
            }
            return
        }

        if let parsed = ServerTextParser.parseURLScheme(url) {
            let newServer = EmbyServerConfig(
                name: parsed.name,
                note: parsed.note,
                type: parsed.type,
                host: parsed.host,
                port: parsed.port,
                isHttps: parsed.isHttps,
                path: parsed.path,
                username: parsed.username,
                password: parsed.password,
                iconURL: parsed.iconURL.isEmpty ? "uhd" : parsed.iconURL,
                backupLines: parsed.backupLines
            )
            Task {
                do {
                    try await connectAndSaveServer(newServer)
                } catch {
                    updateServerInList(newServer)
                    showToast(L10n.f("server.app.toast.018", "成功导入服务器 %@", "\(newServer.name)"), icon: "server.rack")
                }
            }
            return
        }

        if url.host?.lowercased() == "importicon",
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let iconsetURLStr = comps.queryItems?.first(where: { $0.name == "iconset" })?.value,
           let iconsetURL = URL(string: iconsetURLStr) {
            Task {
                if let (data, _) = try? await URLSession.shared.data(from: iconsetURL),
                   let iconSet = try? JSONDecoder().decode(IconLibrarySet.self, from: data) {
                    if !iconSets.contains(where: { $0.name == iconSet.name }) { iconSets.append(iconSet) }
                    showToast(L10n.f("server.app.toast.019", "成功导入图标库 %@", "\(iconSet.name)"), icon: "photo.on.rectangle.angled")
                }
            }
        }
    }
}
