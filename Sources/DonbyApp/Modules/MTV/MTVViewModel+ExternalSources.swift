import Foundation
import DonbyCore
import DonbyMTVModule

@MainActor
extension MTVViewModel {
    func syncExternalDraftToStore(_ draft: MTVExternalSourceDraft, secretInput: String?) {
        let uuid = UUID(uuidString: draft.id) ?? UUID()
        let trimmedSecret = secretInput?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch draft.kind {
        case .subsonic:
            let cfg = MTVSubsonicAccountConfig(
                id: uuid,
                name: draft.name,
                serverURL: draft.baseURLString,
                username: draft.username,
                isEnabled: draft.isEnabled
            )
            MTVExternalSourceStore.shared.saveSubsonicAccount(
                cfg,
                password: (trimmedSecret?.isEmpty == false) ? trimmedSecret : nil
            )
        case .webdav:
            let authMode: MTVWebDAVAuthMode = {
                if draft.username.isEmpty && (trimmedSecret?.isEmpty == false) {
                    return .bearer
                }
                if !draft.username.isEmpty || (trimmedSecret?.isEmpty == false) {
                    return .basic
                }
                return .none
            }()
            let cfg = MTVWebDAVAccountConfig(
                id: uuid,
                name: draft.name,
                baseURL: draft.baseURLString,
                username: draft.username,
                authMode: authMode,
                isEnabled: draft.isEnabled
            )
            MTVExternalSourceStore.shared.saveWebDAVAccount(
                cfg,
                password: authMode == .basic ? trimmedSecret : nil,
                bearerToken: authMode == .bearer ? trimmedSecret : nil
            )
        case .m3u:
            let cfg = MTVM3USourceConfig(
                id: uuid,
                name: draft.name,
                location: draft.baseURLString,
                format: .auto,
                isEnabled: draft.isEnabled
            )
            MTVExternalSourceStore.shared.saveM3USource(cfg)
        default:
            break
        }
        if let trimmedSecret, !trimmedSecret.isEmpty {
            onCommitExternalSecret?(draft.id, trimmedSecret)
        }
    }

    func removeExternalDraftFromStore(id: String, kind: MTVSourceKind?) {
        if let uuid = UUID(uuidString: id) {
            switch kind {
            case .subsonic:
                MTVExternalSourceStore.shared.deleteSubsonicAccount(id: uuid)
            case .webdav:
                MTVExternalSourceStore.shared.deleteWebDAVAccount(id: uuid)
            case .m3u:
                MTVExternalSourceStore.shared.deleteM3USource(id: uuid)
            default:
                break
            }
        }
        onDeleteExternalSecret?(id)
    }

    func syncAppleMusicConfigToStore(enabled: Bool, country: String) {
        var storeCfg = MTVExternalSourceStore.shared.loadAppleMusicConfig()
        storeCfg.isEnabled = enabled
        storeCfg.countryCode = country.uppercased()
        MTVExternalSourceStore.shared.saveAppleMusicConfig(storeCfg)
    }
}
