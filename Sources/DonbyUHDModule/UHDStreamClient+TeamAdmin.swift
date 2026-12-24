import Foundation
import DonbyCore
import DonbyNetwork

private struct UHDTeamSettingsDTO: Decodable {
    let activeVideoDeliveryLimit: Int
    let allowDownload: Bool

    enum CodingKeys: String, CodingKey {
        case activeVideoDeliveryLimit = "active_video_delivery_limit"
        case allowDownload = "allow_download"
    }
}

private struct UHDTeamOverviewDTO: Decodable {
    let expiresAt: String
    let memberCount: Int
    let memberLimit: Int
    let trafficLimitBytes: Int64
    let trafficUsedBytes: Int64
    let renewDay: Int
    let settings: UHDTeamSettingsDTO

    enum CodingKeys: String, CodingKey {
        case expiresAt = "expires_at"
        case memberCount = "member_count"
        case memberLimit = "member_limit"
        case trafficLimitBytes = "traffic_limit_bytes"
        case trafficUsedBytes = "traffic_used_bytes"
        case renewDay = "renew_day"
        case settings
    }
}

public struct UHDTeamMemberCreateRequest: Encodable, Sendable {
    public let username: String
    public let password: String
    public let expiresAt: String
    public let trafficLimitBytes: Int64
    public let renewDay: Int?
    public let activeVideoDeliveryLimit: Int?
    public let allowDownload: Bool?

    public init(
        username: String,
        password: String,
        expiresAt: String,
        trafficLimitBytes: Int64,
        renewDay: Int? = nil,
        activeVideoDeliveryLimit: Int? = nil,
        allowDownload: Bool? = nil
    ) {
        self.username = username
        self.password = password
        self.expiresAt = expiresAt
        self.trafficLimitBytes = trafficLimitBytes
        self.renewDay = renewDay
        self.activeVideoDeliveryLimit = activeVideoDeliveryLimit
        self.allowDownload = allowDownload
    }

    enum CodingKeys: String, CodingKey {
        case username, password
        case expiresAt = "expires_at"
        case trafficLimitBytes = "traffic_limit_bytes"
        case renewDay = "renew_day"
        case activeVideoDeliveryLimit = "active_video_delivery_limit"
        case allowDownload = "allow_download"
    }
}

public struct UHDTeamMemberUpdateRequest: Encodable, Sendable {
    public let expiresAt: String?
    public let trafficLimitBytes: Int64?
    public let renewDay: Int?
    public let activeVideoDeliveryLimit: Int?
    public let allowDownload: Bool?

    public init(
        expiresAt: String? = nil,
        trafficLimitBytes: Int64? = nil,
        renewDay: Int? = nil,
        activeVideoDeliveryLimit: Int? = nil,
        allowDownload: Bool? = nil
    ) {
        self.expiresAt = expiresAt
        self.trafficLimitBytes = trafficLimitBytes
        self.renewDay = renewDay
        self.activeVideoDeliveryLimit = activeVideoDeliveryLimit
        self.allowDownload = allowDownload
    }

    enum CodingKeys: String, CodingKey {
        case expiresAt = "expires_at"
        case trafficLimitBytes = "traffic_limit_bytes"
        case renewDay = "renew_day"
        case activeVideoDeliveryLimit = "active_video_delivery_limit"
        case allowDownload = "allow_download"
    }
}

public enum UHDTeamMemberSortBy: String, Sendable {
    case id
    case expiresAt = "expires_at"
    case trafficUsedBytes = "traffic_used_bytes"
}

public enum UHDTeamSortOrder: String, Sendable {
    case asc
    case desc
}

private struct UHDTeamMemberDTO: Decodable {
    let id: String
    let username: String
    let expiresAt: String
    let trafficLimitBytes: Int64
    let trafficUsedBytes: Int64
    let renewDay: Int
    let activeVideoDeliveryLimit: Int
    let allowDownload: Bool
    let sessionCount: Int

    enum CodingKeys: String, CodingKey {
        case id, username
        case expiresAt = "expires_at"
        case trafficLimitBytes = "traffic_limit_bytes"
        case trafficUsedBytes = "traffic_used_bytes"
        case renewDay = "renew_day"
        case activeVideoDeliveryLimit = "active_video_delivery_limit"
        case allowDownload = "allow_download"
        case sessionCount = "session_count"
    }
}

private struct UHDTeamMemberPageDTO: Decodable {
    let items: [UHDTeamMemberDTO]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

private struct UHDTeamCollectionCoverDTO: Decodable {
    let id: String
    let name: String
    let hasCustomCover: Bool
    let posterURL: String

    enum CodingKeys: String, CodingKey {
        case id, name
        case hasCustomCover = "has_custom_cover"
        case posterURL = "poster_url"
    }
}

private struct UHDTeamCoverUploadResultDTO: Decodable {
    let posterURL: String

    enum CodingKeys: String, CodingKey {
        case posterURL = "poster_url"
    }
}

extension UHDStreamClient {
    // MARK: - Team Management API v2 (Platform API Key / Owner Only)

    public func fetchTeamOverview(server: EmbyServerConfig) async throws -> UHDTeamOverview {
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team",
            token: server.accessToken,
            timeout: 10
        )
        let dto = try await performRequest(UHDTeamOverviewDTO.self, request: req, priority: .normal)
        return UHDTeamOverview(
            expiresAt: dto.expiresAt,
            memberCount: dto.memberCount,
            memberLimit: dto.memberLimit,
            trafficLimitBytes: dto.trafficLimitBytes,
            trafficUsedBytes: dto.trafficUsedBytes,
            renewDay: dto.renewDay,
            settings: UHDTeamSettings(
                activeVideoDeliveryLimit: dto.settings.activeVideoDeliveryLimit,
                allowDownload: dto.settings.allowDownload
            )
        )
    }

    public func fetchTeamMembers(
        server: EmbyServerConfig,
        query: String? = nil,
        expired: Bool? = nil,
        sortBy: UHDTeamMemberSortBy? = nil,
        sortOrder: UHDTeamSortOrder? = nil,
        limit: Int = 50,
        cursor: String? = nil
    ) async throws -> (items: [UHDTeamMember], nextCursor: String?) {
        var qItems = [URLQueryItem(name: "limit", value: "\(max(1, min(100, limit)))")]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            qItems.append(URLQueryItem(name: "q", value: query.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let expired {
            qItems.append(URLQueryItem(name: "expired", value: expired ? "true" : "false"))
        }
        if let sortBy {
            qItems.append(URLQueryItem(name: "sort_by", value: sortBy.rawValue))
        }
        if let sortOrder {
            qItems.append(URLQueryItem(name: "sort_order", value: sortOrder.rawValue))
        }
        if let cursor, !cursor.isEmpty {
            qItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members",
            queryItems: qItems,
            token: server.accessToken
        )
        let dto = try await performRequest(UHDTeamMemberPageDTO.self, request: req, priority: .normal)
        let members = dto.items.map(mapTeamMember)
        return (members, dto.nextCursor)
    }

    public func createTeamMember(server: EmbyServerConfig, request body: UHDTeamMemberCreateRequest) async throws -> UHDTeamMember {
        let data = try JSONEncoder().encode(body)
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members",
            method: "POST",
            token: server.accessToken,
            bodyData: data
        )
        let dto = try await performRequest(UHDTeamMemberDTO.self, request: req, priority: .normal)
        return mapTeamMember(dto)
    }

    public func fetchTeamMemberDetail(server: EmbyServerConfig, memberId: String) async throws -> UHDTeamMember {
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members/\(memberId)",
            token: server.accessToken
        )
        let dto = try await performRequest(UHDTeamMemberDTO.self, request: req, priority: .normal)
        return mapTeamMember(dto)
    }

    public func updateTeamMember(
        server: EmbyServerConfig,
        memberId: String,
        request body: UHDTeamMemberUpdateRequest
    ) async throws -> UHDTeamMember {
        let data = try JSONEncoder().encode(body)
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members/\(memberId)",
            method: "PATCH",
            token: server.accessToken,
            bodyData: data
        )
        let dto = try await performRequest(UHDTeamMemberDTO.self, request: req, priority: .normal)
        return mapTeamMember(dto)
    }

    public func deleteTeamMember(server: EmbyServerConfig, memberId: String) async throws {
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members/\(memberId)",
            method: "DELETE",
            token: server.accessToken
        )
        try await performAction(request: req, priority: .normal)
    }

    public func setTeamMemberPassword(server: EmbyServerConfig, memberId: String, password: String) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["password": password])
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members/\(memberId)/password",
            method: "PUT",
            token: server.accessToken,
            bodyData: data
        )
        try await performAction(request: req, priority: .normal)
    }

    private func mapTeamMember(_ m: UHDTeamMemberDTO) -> UHDTeamMember {
        UHDTeamMember(
            id: m.id,
            username: m.username,
            expiresAt: m.expiresAt,
            trafficLimitBytes: m.trafficLimitBytes,
            trafficUsedBytes: m.trafficUsedBytes,
            renewDay: m.renewDay,
            activeVideoDeliveryLimit: m.activeVideoDeliveryLimit,
            allowDownload: m.allowDownload,
            sessionCount: m.sessionCount
        )
    }

    public func updateTeamSettings(
        server: EmbyServerConfig,
        activeVideoDeliveryLimit: Int? = nil,
        allowDownload: Bool? = nil
    ) async throws -> UHDTeamSettings {
        var payload: [String: Any] = [:]
        if let activeVideoDeliveryLimit { payload["active_video_delivery_limit"] = activeVideoDeliveryLimit }
        if let allowDownload { payload["allow_download"] = allowDownload }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/settings",
            method: "PATCH",
            token: server.accessToken,
            bodyData: body
        )
        let dto = try await performRequest(UHDTeamSettingsDTO.self, request: req, priority: .normal)
        return UHDTeamSettings(
            activeVideoDeliveryLimit: dto.activeVideoDeliveryLimit,
            allowDownload: dto.allowDownload
        )
    }

    public func setTeamMemberTrafficUsage(server: EmbyServerConfig, memberId: String, usedBytes: Int64) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["traffic_used_bytes": max(0, usedBytes)])
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/members/\(memberId)/traffic-usage",
            method: "PUT",
            token: server.accessToken,
            bodyData: body
        )
        try await performAction(request: req, priority: .normal)
    }

    // MARK: - Team Collection Covers (Team API v2)

    /// Lists configurable collections and their active team or public covers (`GET /api/v2/team/collections`).
    public func fetchTeamCollections(server: EmbyServerConfig) async throws -> [UHDTeamCollectionCover] {
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/collections",
            token: server.accessToken
        )
        let dtos = try await performRequest([UHDTeamCollectionCoverDTO].self, request: req, priority: .normal)
        let base = apiBase(for: server)
        return dtos.map { dto in
            UHDTeamCollectionCover(
                id: dto.id,
                name: dto.name,
                hasCustomCover: dto.hasCustomCover,
                posterURL: resolveAbsoluteImageURL(apiBase: base, relativeOrAbsolute: dto.posterURL) ?? dto.posterURL
            )
        }
    }

    /// Uploads or replaces a team custom collection cover (`PUT /api/v2/team/collections/{id}/cover`, static WebP <= 3 MiB).
    public func uploadTeamCollectionCover(
        server: EmbyServerConfig,
        collectionId: String,
        webpData: Data,
        filename: String = "cover.webp"
    ) async throws -> String {
        let maxBytes = 3 * 1024 * 1024
        guard !webpData.isEmpty, webpData.count <= maxBytes else {
            throw EmbyClientError.httpStatus(400, L10n.t("uhd.error.badRequest", "请求参数无效"))
        }
        let boundary = "DonbyBoundary-\(UUID().uuidString)"
        let safeFilename = filename.replacingOccurrences(of: "\"", with: "_")
        var multipart = Data()
        multipart.append("--\(boundary)\r\n".data(using: .utf8)!)
        multipart.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFilename)\"\r\n".data(using: .utf8)!)
        multipart.append("Content-Type: image/webp\r\n\r\n".data(using: .utf8)!)
        multipart.append(webpData)
        multipart.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/collections/\(collectionId)/cover",
            method: "PUT",
            token: server.accessToken,
            timeout: 30
        )
        req.httpBody = multipart
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let dto = try await performRequest(UHDTeamCoverUploadResultDTO.self, request: req, priority: .normal)
        return resolveAbsoluteImageURL(apiBase: apiBase(for: server), relativeOrAbsolute: dto.posterURL) ?? dto.posterURL
    }

    /// Restores the public default cover for a collection (`DELETE /api/v2/team/collections/{id}/cover`).
    public func resetTeamCollectionCover(server: EmbyServerConfig, collectionId: String) async throws {
        let req = try makeRequest(
            baseURL: apiBase(for: server),
            path: "/api/v2/team/collections/\(collectionId)/cover",
            method: "DELETE",
            token: server.accessToken
        )
        try await performAction(request: req, priority: .normal)
    }
}
