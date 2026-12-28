import Foundation
import DonbyCore

// MARK: - MTV Module Bootstrap & Lifecycle

public enum DonbyMTVModule {
    public static let moduleIdentifier = "com.don.Donby.module.mtv"
    public static let enabledDefaultsKey = "donby.module.mtv.enabled"
    public static let aggregateServersDefaultsKey = "donby.module.mtv.aggregateServers"
    public static let disabledSourceIdsDefaultsKey = "donby.module.mtv.disabledSourceIds.v1"
    public static let uhdCustomPartitionsDefaultsKey = "donby.module.mtv.uhdCustomPartitions.v1"
    public static let localMusicFoldersDefaultsKey = "donby.module.mtv.localMusicFolders.v1"
    public static let selectedSingleSourceIdDefaultsKey = "donby.module.mtv.selectedSingleSourceId.v1"

    private static let lifecycleLock = NSLock()
    private static var installedFlag = false
    private static var installedSourceKinds: Set<MTVSourceKind> = []

    /// Installs the optional MTV module and registers any supplied catalog providers
    /// into `DonbyMTVSourceRegistry.shared`. Safe to call repeatedly (idempotent).
    public static func install(
        providers: [any DonbyMTVSourceCatalogProvider] = [],
        registry: DonbyMTVSourceRegistry = .shared
    ) {
        lifecycleLock.lock()
        installedFlag = true
        for provider in providers {
            installedSourceKinds.insert(provider.sourceKind)
        }
        lifecycleLock.unlock()

        for provider in providers {
            registry.register(provider)
        }
    }

    /// Uninstalls the optional MTV module and removes all MTV catalog providers from the registry.
    public static func uninstall(registry: DonbyMTVSourceRegistry = .shared) {
        lifecycleLock.lock()
        installedFlag = false
        let kindsToUnregister = installedSourceKinds.union(MTVSourceKind.allCases)
        installedSourceKinds.removeAll()
        lifecycleLock.unlock()

        for kind in kindsToUnregister {
            registry.unregister(sourceKind: kind)
        }
    }

    public static var isInstalled: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return installedFlag
    }
}

// MARK: - Persistent Module Settings

public struct MTVModuleSettingsSnapshot: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var aggregateServers: Bool
    public var disabledSourceIds: Set<String>
    public var uhdCustomPartitions: [String: [String]]
    public var localMusicFolders: [String]
    public var selectedSingleSourceId: String?

    public init(
        isEnabled: Bool = true,
        aggregateServers: Bool = true,
        disabledSourceIds: Set<String> = [],
        uhdCustomPartitions: [String: [String]] = [:],
        localMusicFolders: [String] = [],
        selectedSingleSourceId: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.aggregateServers = aggregateServers
        self.disabledSourceIds = disabledSourceIds
        self.uhdCustomPartitions = uhdCustomPartitions
        self.localMusicFolders = localMusicFolders
        self.selectedSingleSourceId = selectedSingleSourceId
    }
}

/// Thread-safe UserDefaults-backed settings store for `DonbyMTVModule`.
/// Supports injectable `UserDefaults` instances for isolated unit testing.
public final class MTVModuleSettingsStore: @unchecked Sendable {
    public static let shared = MTVModuleSettingsStore()

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if defaults.object(forKey: DonbyMTVModule.enabledDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: DonbyMTVModule.enabledDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: DonbyMTVModule.enabledDefaultsKey)
            lock.unlock()
        }
    }

    public var aggregateServers: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if defaults.object(forKey: DonbyMTVModule.aggregateServersDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: DonbyMTVModule.aggregateServersDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: DonbyMTVModule.aggregateServersDefaultsKey)
            lock.unlock()
        }
    }

    public var disabledSourceIds: Set<String> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return readStringSetLocked(forKey: DonbyMTVModule.disabledSourceIdsDefaultsKey)
        }
        set {
            let cleaned = newValue
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let sorted = Array(Set(cleaned)).sorted()
            lock.lock()
            if sorted.isEmpty {
                defaults.removeObject(forKey: DonbyMTVModule.disabledSourceIdsDefaultsKey)
            } else {
                defaults.set(sorted, forKey: DonbyMTVModule.disabledSourceIdsDefaultsKey)
            }
            lock.unlock()
        }
    }

    public func isSourceEnabled(_ sourceId: String) -> Bool {
        !disabledSourceIds.contains(sourceId)
    }

    public func setSourceEnabled(_ sourceId: String, enabled: Bool) {
        let trimmed = sourceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var current = disabledSourceIds
        if enabled {
            current.remove(trimmed)
        } else {
            current.insert(trimmed)
        }
        disabledSourceIds = current
    }

    public var uhdCustomPartitions: [String: [String]] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return readPartitionMapLocked(forKey: DonbyMTVModule.uhdCustomPartitionsDefaultsKey)
        }
        set {
            var sanitized: [String: [String]] = [:]
            for (rawKey, rawValues) in newValue {
                let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                let values = Self.deduplicatedTrimmedStrings(rawValues)
                if !values.isEmpty {
                    sanitized[key] = values
                }
            }
            lock.lock()
            if sanitized.isEmpty {
                defaults.removeObject(forKey: DonbyMTVModule.uhdCustomPartitionsDefaultsKey)
            } else if let encoded = try? JSONEncoder().encode(sanitized) {
                defaults.set(encoded, forKey: DonbyMTVModule.uhdCustomPartitionsDefaultsKey)
            }
            lock.unlock()
        }
    }

    public func customPartitionIds(for serverKey: String) -> Set<String> {
        let trimmed = serverKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return Set(uhdCustomPartitions[trimmed] ?? [])
    }

    public func setCustomPartitionIds(_ partitionIds: [String], for serverKey: String) {
        let trimmed = serverKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var map = uhdCustomPartitions
        let cleaned = Self.deduplicatedTrimmedStrings(partitionIds)
        if cleaned.isEmpty {
            map.removeValue(forKey: trimmed)
        } else {
            map[trimmed] = cleaned
        }
        uhdCustomPartitions = map
    }

    public var localMusicFolders: [String] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return readStringArrayLocked(forKey: DonbyMTVModule.localMusicFoldersDefaultsKey)
        }
        set {
            let cleaned = Self.deduplicatedTrimmedStrings(newValue)
            lock.lock()
            if cleaned.isEmpty {
                defaults.removeObject(forKey: DonbyMTVModule.localMusicFoldersDefaultsKey)
            } else {
                defaults.set(cleaned, forKey: DonbyMTVModule.localMusicFoldersDefaultsKey)
            }
            lock.unlock()
        }
    }

    public func addLocalMusicFolder(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var folders = localMusicFolders
        if !folders.contains(trimmed) {
            folders.append(trimmed)
            localMusicFolders = folders
        }
    }

    public func removeLocalMusicFolder(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var folders = localMusicFolders
        folders.removeAll { $0 == trimmed }
        localMusicFolders = folders
    }

    public var selectedSingleSourceId: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            let raw = defaults.string(forKey: DonbyMTVModule.selectedSingleSourceIdDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? raw : nil
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            lock.lock()
            if let trimmed, !trimmed.isEmpty {
                defaults.set(trimmed, forKey: DonbyMTVModule.selectedSingleSourceIdDefaultsKey)
            } else {
                defaults.removeObject(forKey: DonbyMTVModule.selectedSingleSourceIdDefaultsKey)
            }
            lock.unlock()
        }
    }

    public func snapshot() -> MTVModuleSettingsSnapshot {
        MTVModuleSettingsSnapshot(
            isEnabled: isEnabled,
            aggregateServers: aggregateServers,
            disabledSourceIds: disabledSourceIds,
            uhdCustomPartitions: uhdCustomPartitions,
            localMusicFolders: localMusicFolders,
            selectedSingleSourceId: selectedSingleSourceId
        )
    }

    public func resetToDefaults() {
        lock.lock()
        defaults.removeObject(forKey: DonbyMTVModule.enabledDefaultsKey)
        defaults.removeObject(forKey: DonbyMTVModule.aggregateServersDefaultsKey)
        defaults.removeObject(forKey: DonbyMTVModule.disabledSourceIdsDefaultsKey)
        defaults.removeObject(forKey: DonbyMTVModule.uhdCustomPartitionsDefaultsKey)
        defaults.removeObject(forKey: DonbyMTVModule.localMusicFoldersDefaultsKey)
        defaults.removeObject(forKey: DonbyMTVModule.selectedSingleSourceIdDefaultsKey)
        lock.unlock()
    }

    // MARK: - Private Decoding Helpers

    private func readStringSetLocked(forKey key: String) -> Set<String> {
        Set(readStringArrayLocked(forKey: key))
    }

    private func readStringArrayLocked(forKey key: String) -> [String] {
        if let arr = defaults.stringArray(forKey: key) {
            return Self.deduplicatedTrimmedStrings(arr)
        }
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return Self.deduplicatedTrimmedStrings(decoded)
        }
        return []
    }

    private func readPartitionMapLocked(forKey key: String) -> [String: [String]] {
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            var cleaned: [String: [String]] = [:]
            for (k, v) in decoded {
                let keyTrimmed = k.trimmingCharacters(in: .whitespacesAndNewlines)
                let vals = Self.deduplicatedTrimmedStrings(v)
                if !keyTrimmed.isEmpty, !vals.isEmpty {
                    cleaned[keyTrimmed] = vals
                }
            }
            return cleaned
        }
        if let dict = defaults.dictionary(forKey: key) as? [String: [String]] {
            var cleaned: [String: [String]] = [:]
            for (k, v) in dict {
                let keyTrimmed = k.trimmingCharacters(in: .whitespacesAndNewlines)
                let vals = Self.deduplicatedTrimmedStrings(v)
                if !keyTrimmed.isEmpty, !vals.isEmpty {
                    cleaned[keyTrimmed] = vals
                }
            }
            return cleaned
        }
        return [:]
    }

    private static func deduplicatedTrimmedStrings(_ input: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(input.count)
        for raw in input {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
