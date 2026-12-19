import Foundation
import DonbyCore
import DonbyNetwork

extension WatchPartySessionManager {
    // MARK: - Room Lifecycle (Jellyfin SyncPlay)

    public func listJellyfinGroups(
        server: EmbyServerConfig,
        accessToken: String,
        userId: String,
        deviceId: String
    ) async {
        do {
            let client = JellyfinSyncPlayClient(server: server, deviceId: deviceId)
            let groups = try await client.listGroups()
            self.jellyfinGroups = groups
        } catch {
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty listJellyfinGroups failed: \(error.localizedDescription)", level: .warning, subsystem: "WatchParty")
        }
    }

    @discardableResult
    public func createJellyfinGroup(
        name: String,
        server: EmbyServerConfig,
        accessToken: String,
        userId: String,
        deviceId: String,
        item: EmbyItem? = nil
    ) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        guard await guardJellyfinBackend(server: server) else { return false }

        await DonbyAppExtensionCenter.shared.onBeforeStartUniversalWatchParty?()
        await teardownCurrentSession(notifyRemote: true)

        let client = JellyfinSyncPlayClient(server: server, deviceId: deviceId)

        do {
            connectionState = .connecting
            phase = .connecting
            try await client.createGroup(name: name)
            if let item {
                try? await client.setNewQueue(itemIds: [item.id], startPositionTicks: Int64(max(0, item.resumePositionSeconds) * 10_000_000))
            }
            let initialSnapshot = WatchPartyRoomSnapshot(
                roomCode: name,
                inviteCode: name,
                backend: .jellyfinSyncPlay,
                controlMode: .shared,
                hostMemberId: userId,
                localMemberId: userId,
                media: item.map { WatchPartyMediaMatcher.makeDescriptor(from: $0, serverURL: server.mainLineURL) }
            )
            attachTransport(client, initialSnapshot: initialSnapshot)
            return true
        } catch {
            connectionState = .disconnected
            phase = .error
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty createJellyfinGroup failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    @discardableResult
    public func joinJellyfinGroup(
        groupId: String,
        server: EmbyServerConfig,
        accessToken: String,
        userId: String,
        deviceId: String
    ) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        guard await guardJellyfinBackend(server: server) else { return false }

        await DonbyAppExtensionCenter.shared.onBeforeStartUniversalWatchParty?()
        await teardownCurrentSession(notifyRemote: true)

        let client = JellyfinSyncPlayClient(server: server, deviceId: deviceId)

        do {
            connectionState = .connecting
            phase = .connecting
            try await client.joinGroup(groupId: groupId)
            let initialSnapshot = WatchPartyRoomSnapshot(
                roomCode: groupId,
                inviteCode: groupId,
                backend: .jellyfinSyncPlay,
                controlMode: .shared,
                hostMemberId: "",
                localMemberId: userId
            )
            attachTransport(client, initialSnapshot: initialSnapshot)
            return true
        } catch {
            connectionState = .disconnected
            phase = .error
            lastError = error.localizedDescription
            DonbyLogger.shared.log("WatchParty joinJellyfinGroup failed: \(error.localizedDescription)", level: .error, subsystem: "WatchParty")
            return false
        }
    }

    /// Verifies the target server actually speaks Jellyfin SyncPlay before committing to that
    /// backend; on failure, surfaces a toast and tells the caller to fall back to Universal Relay.
    func guardJellyfinBackend(server: EmbyServerConfig) async -> Bool {
        let isJellyfin = await JellyfinSyncPlayClient.detectIsJellyfinServer(server: server)
        guard isJellyfin else {
            lastError = L10n.t("watchparty.error.not_jellyfin", "此服务器不支持 Jellyfin SyncPlay，已切换为通用中继")
            return false
        }
        return true
    }
}
