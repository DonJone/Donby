import Foundation
import DonbyCore

/// Host-source adapter that exposes UHDNow concert/music partitions to `DonbyMTVModule`
/// exclusively through `DonbyMTVUHDHostBridge` (zero direct `DonbyUHDModule` import).
public struct UHDMTVSourceAdapter: DonbyMTVSourceCatalogProvider {
    public let sourceKind: MTVSourceKind = .uhd

    public static let sourceIdPrefix = "uhd:"

    public init() {}

    public static func makeSourceId(for serverId: UUID) -> String {
        "\(sourceIdPrefix)\(serverId.uuidString)"
    }

    public static func parseServerId(from sourceId: String) -> UUID? {
        guard sourceId.hasPrefix(sourceIdPrefix) else { return nil }
        let raw = String(sourceId.dropFirst(sourceIdPrefix.count))
        return UUID(uuidString: raw)
    }

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        guard DonbyMTVSourceRegistry.shared.uhdBridge() != nil else {
            return []
        }

        return host.servers.compactMap { server in
            guard server.type == .uhdNative else { return nil }
            let trimmedHost = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else { return nil }

            let displayName = server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "UHDNow"
                : server.name
            let subtitle = server.serverName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : server.serverName

            return MTVSourceDescriptor(
                id: Self.makeSourceId(for: server.id),
                kind: .uhd,
                displayName: displayName,
                subtitle: subtitle,
                serverId: server.id,
                isAvailable: !server.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
    }

    public func fetchPartitions(
        for source: MTVSourceDescriptor,
        host: MTVHostContextSnapshot
    ) async -> [MTVLibraryPartitionOption] {
        guard let bridge = DonbyMTVSourceRegistry.shared.uhdBridge(),
              let server = resolveServer(for: source, in: host) else {
            return []
        }
        return await bridge.fetchPartitions(server: server)
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        guard let bridge = DonbyMTVSourceRegistry.shared.uhdBridge(),
              let server = resolveServer(for: source, in: host) else {
            return []
        }

        let targetPartitionIds: Set<String>
        if let selectedPartitionIds, !selectedPartitionIds.isEmpty {
            targetPartitionIds = selectedPartitionIds
        } else {
            let partitions = await bridge.fetchPartitions(server: server)
            let matched = partitions.filter(\.isAutoMatchedConcert).map(\.id)
            targetPartitionIds = Set(matched)
        }

        guard !targetPartitionIds.isEmpty else {
            return []
        }

        return try await bridge.fetchItems(server: server, partitionIds: targetPartitionIds)
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        guard let bridge = DonbyMTVSourceRegistry.shared.uhdBridge(),
              let serverId = Self.parseServerId(from: item.sourceId),
              let server = host.servers.first(where: { $0.id == serverId && $0.type == .uhdNative }) else {
            return nil
        }
        return try await bridge.resolvePlayback(server: server, item: item)
    }

    private func resolveServer(
        for source: MTVSourceDescriptor,
        in host: MTVHostContextSnapshot
    ) -> EmbyServerConfig? {
        if let serverId = source.serverId ?? Self.parseServerId(from: source.id) {
            return host.servers.first { $0.id == serverId && $0.type == .uhdNative }
        }
        return nil
    }
}
