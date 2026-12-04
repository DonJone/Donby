import Foundation

/// Pure ordering, pinning, and drag-reorder policy for sidebar servers and navigation tabs.
public enum SidebarOrderingPolicy {
    public static let sidebarTabOrderKey = "donby.sidebarTabOrder.v1"
    public static let pinnedSidebarTabsKey = "donby.pinnedSidebarTabs.v1"

    public static var defaultSidebarTabOrder: [MainNavigationTab] {
        MainNavigationTab.allCases
    }

    // MARK: - Server Ordering

    /// Partitions servers into pinned-first followed by unpinned while preserving relative order.
    public static func normalizedServers(_ servers: [EmbyServerConfig]) -> [EmbyServerConfig] {
        normalized(servers, isPinned: \.isPinned)
    }

    /// Toggles `isPinned` for `id`, placing newly pinned servers at the end of the pinned zone
    /// and newly unpinned servers at the top of the unpinned zone.
    public static func togglingServerPin(id: UUID, in servers: [EmbyServerConfig]) -> [EmbyServerConfig] {
        let base = normalizedServers(servers)
        guard let idx = base.firstIndex(where: { $0.id == id }) else { return base }
        var target = base[idx]
        target.isPinned.toggle()
        return placeAtPinBoundary(target, replacingIndex: idx, in: base, isPinned: \.isPinned)
    }

    /// Reorders `draggedId` toward `toTargetId` within `draggedId`'s own pin zone.
    /// Cross-zone drags clamp to the boundary of `draggedId`'s pin zone without flipping `isPinned`,
    /// and hidden encrypted servers not involved in the move stay safely in place within their zone.
    public static func movingServer(
        draggedId: UUID,
        toTargetId targetId: UUID,
        in servers: [EmbyServerConfig]
    ) -> [EmbyServerConfig] {
        let base = normalizedServers(servers)
        guard draggedId != targetId,
              let draggedIdx = base.firstIndex(where: { $0.id == draggedId }),
              let targetIdx = base.firstIndex(where: { $0.id == targetId }) else {
            return base
        }
        return moveWithinPinZone(from: draggedIdx, to: targetIdx, in: base, isPinned: \.isPinned)
    }

    // MARK: - Navigation Tab Ordering

    /// Reconciles persisted tab order and pinned set against current `MainNavigationTab.allCases`:
    /// drops unknown/duplicate raw values, appends newly introduced tabs in default order, and
    /// normalizes pinned tabs ahead of unpinned tabs.
    public static func reconciledTabOrder(
        storedOrderRaw: [String],
        pinnedRaw: [String]
    ) -> (order: [MainNavigationTab], pinned: Set<MainNavigationTab>) {
        var seen = Set<MainNavigationTab>()
        var validOrder: [MainNavigationTab] = []
        for raw in storedOrderRaw {
            guard let tab = MainNavigationTab(rawValue: raw), seen.insert(tab).inserted else { continue }
            validOrder.append(tab)
        }
        for fallback in defaultSidebarTabOrder where seen.insert(fallback).inserted {
            validOrder.append(fallback)
        }

        let pinned = Set(pinnedRaw.compactMap(MainNavigationTab.init(rawValue:)))
        let normalizedOrder = normalized(validOrder, isPinned: { pinned.contains($0) })
        return (normalizedOrder, pinned)
    }

    /// Toggles pin state for `tab`, placing newly pinned tabs at the end of pinned tabs
    /// and newly unpinned tabs at the top of unpinned tabs.
    public static func togglingTabPin(
        _ tab: MainNavigationTab,
        order: [MainNavigationTab],
        pinned: Set<MainNavigationTab>
    ) -> (order: [MainNavigationTab], pinned: Set<MainNavigationTab>) {
        let base = normalized(order, isPinned: { pinned.contains($0) })
        var nextPinned = pinned
        if nextPinned.contains(tab) {
            nextPinned.remove(tab)
        } else {
            nextPinned.insert(tab)
        }
        guard let idx = base.firstIndex(of: tab) else {
            return (normalized(base, isPinned: { nextPinned.contains($0) }), nextPinned)
        }
        let nextOrder = placeAtPinBoundary(tab, replacingIndex: idx, in: base, isPinned: { nextPinned.contains($0) })
        return (nextOrder, nextPinned)
    }

    /// Reorders `dragged` toward `toTarget` within `dragged`'s own pin zone.
    public static func movingTab(
        dragged: MainNavigationTab,
        toTarget target: MainNavigationTab,
        order: [MainNavigationTab],
        pinned: Set<MainNavigationTab>
    ) -> [MainNavigationTab] {
        let base = normalized(order, isPinned: { pinned.contains($0) })
        guard dragged != target,
              let draggedIdx = base.firstIndex(of: dragged),
              let targetIdx = base.firstIndex(of: target) else {
            return base
        }
        return moveWithinPinZone(from: draggedIdx, to: targetIdx, in: base, isPinned: { pinned.contains($0) })
    }

    public static func hasCustomSidebarTabLayout(
        order: [MainNavigationTab],
        pinned: Set<MainNavigationTab>
    ) -> Bool {
        !pinned.isEmpty || order != defaultSidebarTabOrder
    }

    public static func loadSidebarTabLayout(
        from defaults: UserDefaults = .standard
    ) -> (order: [MainNavigationTab], pinned: Set<MainNavigationTab>) {
        let orderRaw = defaults.stringArray(forKey: sidebarTabOrderKey) ?? []
        let pinnedRaw = defaults.stringArray(forKey: pinnedSidebarTabsKey) ?? []
        return reconciledTabOrder(storedOrderRaw: orderRaw, pinnedRaw: pinnedRaw)
    }

    public static func saveSidebarTabLayout(
        order: [MainNavigationTab],
        pinned: Set<MainNavigationTab>,
        to defaults: UserDefaults = .standard
    ) {
        let normalizedOrder = normalized(order, isPinned: { pinned.contains($0) })
        defaults.set(normalizedOrder.map(\.rawValue), forKey: sidebarTabOrderKey)
        let orderedPinned = normalizedOrder.filter { pinned.contains($0) }.map(\.rawValue)
        defaults.set(orderedPinned, forKey: pinnedSidebarTabsKey)
    }

    public static func resetSidebarTabLayout(
        in defaults: UserDefaults = .standard
    ) -> (order: [MainNavigationTab], pinned: Set<MainNavigationTab>) {
        defaults.removeObject(forKey: sidebarTabOrderKey)
        defaults.removeObject(forKey: pinnedSidebarTabsKey)
        return (defaultSidebarTabOrder, [])
    }

    // MARK: - Shared Partition Helpers

    private static func normalized<T>(_ items: [T], isPinned: (T) -> Bool) -> [T] {
        var pinnedItems: [T] = []
        var unpinnedItems: [T] = []
        pinnedItems.reserveCapacity(items.count)
        unpinnedItems.reserveCapacity(items.count)
        for item in items {
            if isPinned(item) {
                pinnedItems.append(item)
            } else {
                unpinnedItems.append(item)
            }
        }
        return pinnedItems + unpinnedItems
    }

    /// Places `updatedItem` at the boundary between pinned and unpinned items
    /// (end of pinned when newly pinned, start of unpinned when newly unpinned).
    private static func placeAtPinBoundary<T>(
        _ updatedItem: T,
        replacingIndex idx: Int,
        in base: [T],
        isPinned: (T) -> Bool
    ) -> [T] {
        var pinnedOthers: [T] = []
        var unpinnedOthers: [T] = []
        for (i, item) in base.enumerated() where i != idx {
            if isPinned(item) {
                pinnedOthers.append(item)
            } else {
                unpinnedOthers.append(item)
            }
        }
        return pinnedOthers + [updatedItem] + unpinnedOthers
    }

    private static func moveWithinPinZone<T>(
        from draggedIdx: Int,
        to targetIdx: Int,
        in base: [T],
        isPinned: (T) -> Bool
    ) -> [T] {
        let pinnedCount = base.prefix(while: isPinned).count
        let draggedIsPinned = isPinned(base[draggedIdx])
        let targetIsPinned = isPinned(base[targetIdx])

        let effectiveTargetIdx: Int
        if draggedIsPinned == targetIsPinned {
            effectiveTargetIdx = targetIdx
        } else if draggedIsPinned {
            effectiveTargetIdx = max(0, pinnedCount - 1)
        } else {
            effectiveTargetIdx = pinnedCount
        }

        guard effectiveTargetIdx != draggedIdx else { return base }
        var result = base
        let destination = effectiveTargetIdx > draggedIdx ? effectiveTargetIdx + 1 : effectiveTargetIdx
        result.move(fromOffsets: IndexSet(integer: draggedIdx), toOffset: destination)
        return result
    }
}
