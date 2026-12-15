import Foundation

final class CountingDefaults: UserDefaults, @unchecked Sendable {
    var writes = 0
    override func set(_ value: Any?, forKey key: String) {
        if key == "mapState" { writes += 1 }
        super.set(value, forKey: key)
    }
}

/// Run against the production MapState implementation, with isolated UserDefaults.
@main struct MarkerStateCheck {
    @MainActor static func main() throws {
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let suite = "OEMMarkerStateCheck-" + UUID().uuidString
        let defaults = CountingDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let map = MapState(defaults: defaults, catalog: catalog)
        let collectibles = catalog.points.values.joined().filter { map.isCollectible($0) }
        let types = Dictionary(grouping: collectibles, by: \.type)
        let singles = types.values.filter { $0.count == 1 }.map { $0[0] }
        precondition(!singles.isEmpty && singles.allSatisfy { map.detailProgress(for: $0) == nil },
                     "A unique point needs only its collection toggle")
        let unique = singles[0]
        map.toggleCollected(unique)
        precondition(map.isCollected(unique) && map.detailProgress(for: unique) == nil)
        let localSingle = map.points.first { candidate in
            guard let group = types[candidate.type], group.count > 1 else { return false }
            return group.filter { $0.subregion == candidate.subregion }.count == 1
        }!
        precondition(map.detailProgress(for: localSingle)?.last?.total == 1,
                     "One in this subregion still needs progress when the type exists elsewhere")
        let point = catalog.points["Valley_4"]!.first { $0.type == "crate_i" }!
        let allCrates = catalog.points.values.joined().filter { $0.type == point.type }
        let localCrates = map.points.filter { $0.type == point.type }
        let nearbyCrates = localCrates.filter { $0.subregion == point.subregion }
        let sample = Set(allCrates.enumerated().compactMap { $0.offset.isMultiple(of: 3) ? $0.element.id : nil })
        let complete = Set(catalog.points.values.joined().map(\.id))
        for (region, index) in map.regionPointIndex {
            for ids in [Set<String>(), sample, complete] {
                let expected = Set(catalog.points[region]!.filter { ids.contains($0.id) && map.isCollectible($0) }.map(\.id))
                var seen: Set<String> = []
                index.forEachCollected(in: ids) { precondition(seen.insert($0.id).inserted) }
                precondition(seen == expected)
            }
        }
        map.replaceCollected(sample.union(["unknown-future-id"]))
        let expected = [allCrates, localCrates, nearbyCrates].map { points in
            ProgressCount(collected: points.filter { sample.contains($0.id) }.count, total: points.count)
        }
        precondition(map.detailProgress(for: point) == expected,
                     "Indexed world, region and subregion counts must match the raw catalog")
        map.replaceCollected([])
        let group = catalog.groups.max { $0.items.count < $1.items.count }!
        map.clusterEnabled = false
        defaults.writes = 0
        map.setSelected(group.items, selected: true)
        precondition(defaults.writes == 1, "Batch selection writes once")
        precondition(!map.clusterEnabled, "Batch selection must preserve the manual cluster setting")
        let order = map.selectionOrder
        defaults.writes = 0
        map.setSelected(group.items, selected: true)
        precondition(defaults.writes == 0 && map.selectionOrder == order, "No-op selection preserves order without writing")
        precondition(!map.clusterEnabled, "No-op selection must preserve the manual cluster setting")
        defaults.writes = 0
        map.setSelected(group.items, selected: false)
        precondition(defaults.writes == 1 && !map.clusterEnabled, "Batch deselection writes once and preserves manual clustering")
        defaults.writes = 0
        map.replaceCollected(["unknown-future-id"])
        defaults.writes = 0
        map.clickMarker(point)
        precondition(defaults.writes == 1, "Marker tap persists its complete state once")
        precondition(map.highlighted == [point.id] && !map.collected.contains(point.id), "First tap must only highlight")
        precondition(map.selected.contains(point.type) && !map.selected.contains(point.id), "Point and type selections must remain separate")
        map.detail = nil
        precondition(map.highlighted.contains(point.id), "Closing details must not clear a selected point")
        let restored = MapState(defaults: defaults, catalog: catalog)
        precondition(restored.highlighted.contains(point.id) && restored.collected == ["unknown-future-id"], "Highlight and progress must survive restart independently")
        restored.clickMarker(point)
        precondition(!restored.highlighted.contains(point.id) && restored.collected.contains(point.id), "Second tap collects and clears highlight")
        restored.clickMarker(point)
        precondition(!restored.highlighted.contains(point.id) && !restored.collected.contains(point.id), "Third tap uncollects")
        precondition(restored.collected.contains("unknown-future-id"), "Unknown existing progress must be preserved")
        let area = catalog.regions["Wuling"]!.areas!.first!
        restored.selectSubregion(area.id, in: "Wuling")
        precondition(restored.region == "Wuling" && restored.currentSubregion == area.id && restored.cameraTarget?.zoom == 1, "Subregion uses source center and zoom")
        precondition(restored.cameraTarget?.x == area.x && restored.cameraTarget?.y == area.y)
        restored.setSelected(point.type, selected: false)
        let revision = restored.detailNavigationRevision
        let target = ContentTarget(kind: .comment, id: "comment-1")
        defaults.writes = 0
        precondition(!restored.openMarker("missing") && defaults.writes == 0)
        precondition(restored.openMarker(point.id, content: target))
        precondition(restored.region == "Valley_4" && restored.cameraTarget?.region == "Valley_4" && restored.detail?.id == point.id)
        precondition(restored.navigationTarget?.content == target && restored.detailNavigationRevision == revision + 1)
        precondition(defaults.writes == 1, "Cross-region navigation saves the final state once")
        let opened = MapState(defaults: defaults, catalog: catalog)
        precondition(opened.region == restored.region && opened.currentSubregion == point.subregion && opened.selected.contains(point.type))
        defaults.writes = 0
        restored.show(point)
        precondition(restored.navigationTarget == nil && restored.detailNavigationRevision == revision + 2 && defaults.writes == 1,
                     "Opening the same point from search clears the deep link and reveals details again")
        precondition(restored.currentSubregion == point.subregion && restored.cameraTarget?.zoom == 3, "Point navigation updates region scope and target zoom")
        precondition(!restored.highlighted.contains(point.id), "Navigation focus must not simulate a click")
        restored.clickMarker(point)
        restored.toggleCollected(point)
        precondition(!restored.highlighted.contains(point.id) && restored.collected.contains(point.id), "Detail collection action clears the pending highlight")
        var legacy = try JSONSerialization.jsonObject(with: defaults.data(forKey: "mapState")!) as! [String: Any]
        legacy.removeValue(forKey: "highlighted")
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "mapState")
        let migrated = MapState(defaults: defaults, catalog: catalog)
        precondition(migrated.highlighted.isEmpty && migrated.collected.contains(point.id), "Legacy records start with no highlights and retain collected points")
        legacy["preferences"] = ["sidebar": false, "filterOrder": false, "triggers": false, "viewState": false,
                                 "markerProgress": false, "autoCluster": false, "performanceMode": true]
        legacy["region"] = "Wuling"
        legacy["subregion"] = area.id
        legacy["layer"] = "_b2"
        legacy["satellite"] = true
        legacy["selection"] = ["crate_iii", "aurylene", "unknown-type"]
        legacy["collected"] = [point.id, "unknown-future-id"]
        legacy["highlighted"] = ["pending-future-id"]
        legacy["readArchives"] = ["unknown-archive-id"]
        legacy["archiveProgressOwner"] = "archive-owner"
        legacy["progressOwner"] = "marker-owner"
        legacy["theme"] = "dark"
        legacy["language"] = "ja-JP"
        legacy["hideCompleted"] = true
        legacy["clusterEnabled"] = false
        legacy["boundaryEnabled"] = true
        legacy["labelsEnabled"] = false
        legacy["categoryExpansion"] = ["collection": false, "exploration": true]
        legacy["categoryOrder"] = ["exploration", "collection"]
        legacy["viewports"] = ["Wuling": ["scale": 2.5, "x": 123.0, "y": -456.0],
                               "Valley_4": ["scale": 1.5, "x": -12.0, "y": 34.0]]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "mapState")
        defaults.writes = 0
        let alwaysSaving = MapState(defaults: defaults, catalog: catalog)
        precondition(defaults.writes == 0, "Restoration must not write a partially restored state")
        precondition(alwaysSaving.region == "Wuling" && alwaysSaving.currentSubregion == area.id && alwaysSaving.layer == "_b2" && alwaysSaving.satellite, "Legacy false view preference must not block restoring map scope")
        precondition(alwaysSaving.viewports.count == 2 && alwaysSaving.viewports["Wuling"]?.scale == 2.5 && alwaysSaving.viewports["Wuling"]?.x == 123 && alwaysSaving.viewports["Wuling"]?.y == -456 && alwaysSaving.viewports["Valley_4"]?.scale == 1.5, "Legacy false view preference must not block restoring cameras")
        precondition(alwaysSaving.selectionOrder == ["crate_iii", "aurylene"] && alwaysSaving.selected == ["crate_iii", "aurylene"], "Selection order must survive migration while unknown types remain excluded")
        precondition(alwaysSaving.collected == [point.id, "unknown-future-id"] && alwaysSaving.highlighted == ["pending-future-id"] && alwaysSaving.readArchives == ["unknown-archive-id"], "All progress states, including unknown IDs, must survive migration")
        precondition(alwaysSaving.archiveProgressOwner == "archive-owner" && alwaysSaving.progressOwner == "marker-owner", "Migration must retain independent account owners")
        precondition(alwaysSaving.theme == "dark" && alwaysSaving.language == "ja-JP" && alwaysSaving.hideCompleted, "Appearance, language and completed filter must survive migration")
        precondition(!alwaysSaving.clusterEnabled && alwaysSaving.boundaryEnabled && !alwaysSaving.labelsEnabled, "Legacy false trigger preference must not block restoring manual triggers")
        precondition(alwaysSaving.categoryExpansion == ["collection": false, "exploration": true] && alwaysSaving.categoryOrder == ["exploration", "collection"], "Legacy false UI preferences must not block restoring sidebar state")

        alwaysSaving.region = "Valley_4"
        alwaysSaving.currentSubregion = catalog.regions["Valley_4"]!.areas!.first!.id
        alwaysSaving.layer = "_l1"
        alwaysSaving.satellite = false
        alwaysSaving.setSelected(alwaysSaving.selectionOrder, selected: false)
        alwaysSaving.setSelected(["crate_ii", "crate_i"], selected: true)
        alwaysSaving.mergeCollected(["another-unknown-id"])
        alwaysSaving.replaceHighlighted([point.id])
        alwaysSaving.replaceReadArchives(["another-archive-id"])
        alwaysSaving.archiveProgressOwner = "new-archive-owner"
        alwaysSaving.progressOwner = "new-marker-owner"
        alwaysSaving.theme = "light"
        alwaysSaving.language = "en-US"
        alwaysSaving.hideCompleted = false
        alwaysSaving.clusterEnabled = true
        alwaysSaving.boundaryEnabled = false
        alwaysSaving.labelsEnabled = true
        alwaysSaving.categoryExpansion = ["collection": true, "exploration": false]
        alwaysSaving.moveCategory("collection", before: "exploration")
        let firstOrder = alwaysSaving.orderedCategories.map(\.id)
        alwaysSaving.moveCategory("collection", to: firstOrder.last!)
        precondition(alwaysSaving.categoryOrder == firstOrder.filter { $0 != "collection" } + ["collection"],
                     "Moving down must insert after the target, including the bottom slot")
        alwaysSaving.moveCategory("collection", to: "exploration")
        precondition(alwaysSaving.categoryOrder == firstOrder, "Moving up must insert before the target")
        alwaysSaving.saveViewport(scale: 3, offset: CGSize(width: -20, height: 40), in: "Wuling")
        alwaysSaving.saveViewport(scale: 4, offset: CGSize(width: 80, height: -160))
        let saved = try JSONSerialization.jsonObject(with: defaults.data(forKey: "mapState")!) as! [String: Any]
        precondition(saved["preferences"] == nil, "New saves must drop obsolete preferences")
        let roundTrip = MapState(defaults: defaults, catalog: catalog)
        precondition(roundTrip.region == alwaysSaving.region && roundTrip.currentSubregion == alwaysSaving.currentSubregion && roundTrip.layer == alwaysSaving.layer && roundTrip.satellite == alwaysSaving.satellite, "Map scope changes must persist after migrating false preferences")
        precondition(roundTrip.selectionOrder == ["crate_ii", "crate_i"] && roundTrip.selected == alwaysSaving.selected, "Selection changes and their order must persist")
        precondition(roundTrip.collected == alwaysSaving.collected && roundTrip.highlighted == alwaysSaving.highlighted && roundTrip.readArchives == alwaysSaving.readArchives, "All progress changes must persist after migrating false preferences")
        precondition(roundTrip.archiveProgressOwner == alwaysSaving.archiveProgressOwner && roundTrip.progressOwner == alwaysSaving.progressOwner, "Account owner changes must persist")
        precondition(roundTrip.theme == alwaysSaving.theme && roundTrip.language == alwaysSaving.language && roundTrip.hideCompleted == alwaysSaving.hideCompleted, "Appearance, language and completed filter changes must persist")
        precondition(roundTrip.clusterEnabled && !roundTrip.boundaryEnabled && roundTrip.labelsEnabled, "Manual trigger changes must persist")
        precondition(roundTrip.categoryExpansion == alwaysSaving.categoryExpansion && roundTrip.categoryOrder == alwaysSaving.categoryOrder, "Sidebar expansion and order changes must persist")
        precondition(roundTrip.viewports.count == 2 && roundTrip.viewports["Wuling"]?.scale == 3 && roundTrip.viewports["Wuling"]?.x == -20 && roundTrip.viewports["Wuling"]?.y == 40 && roundTrip.viewports["Valley_4"]?.scale == 4 && roundTrip.viewports["Valley_4"]?.x == 80 && roundTrip.viewports["Valley_4"]?.y == -160, "Camera changes must persist for explicit and current regions")
        let nonCollectiblePoints = ["natural", "combat", "facility"].map { category in
            let types = Set(catalog.items.filter { $0.category == category }.map(\.id))
            return catalog.points["Valley_4"]!.first { types.contains($0.type) }!
        }
        let priorProgress = roundTrip.collected
        roundTrip.replaceHighlighted([])
        for marker in nonCollectiblePoints {
            precondition(!roundTrip.isCollectible(marker))
            let revision = roundTrip.detailNavigationRevision
            roundTrip.clickMarker(marker)
            precondition(roundTrip.highlighted == [marker.id] && roundTrip.collected == priorProgress, "First tap only highlights")
            precondition(roundTrip.detail?.id == marker.id && roundTrip.detailNavigationRevision == revision + 1
                         && roundTrip.selected.contains(marker.type), "Tap still opens detail and selects the type")
            defaults.writes = 0
            roundTrip.toggleCollected(marker)
            precondition(roundTrip.highlighted == [marker.id] && roundTrip.collected == priorProgress && defaults.writes == 0,
                         "Collect action is a no-op")
            roundTrip.clickMarker(marker)
            precondition(roundTrip.highlighted.isEmpty && roundTrip.collected == priorProgress, "Second tap clears only the highlight")
        }

        let legacyIDs = Set(nonCollectiblePoints.map(\.id))
        roundTrip.mergeCollected(legacyIDs)
        let synced = MapState(defaults: defaults, catalog: catalog)
        for marker in nonCollectiblePoints {
            precondition(!synced.isCollected(marker) && synced.detailProgress(for: marker) == nil,
                         "Legacy IDs do not count toward iOS progress")
            synced.clickMarker(marker)
            precondition(synced.highlighted == [marker.id] && !synced.isCollected(marker), "Legacy IDs still allow highlights")
            synced.toggleCollected(marker)
            synced.clickMarker(marker)
            precondition(synced.highlighted.isEmpty, "Second tap clears the highlight even with a legacy ID")
        }
        let syncedReload = MapState(defaults: defaults, catalog: catalog)
        precondition(syncedReload.collected == priorProgress.union(legacyIDs), "Non-collectible Web IDs survive interactions and persistence")
        print("PASS: collectible tap cycle, non-collectible highlight toggles, batch persistence, manual clustering, legacy migration, saved fields, lossless Web progress and account ownership")
    }
}
