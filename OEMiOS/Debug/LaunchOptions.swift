#if DEBUG
import Foundation
import UIKit

/// Launch-only fixtures are excluded from release builds. Existing flags remain
/// stable for the visual and performance validation scripts.
enum LaunchOptions {
    enum AuthPreview: String { case welcome, sheet, password, register, forgot, reset, profile }
    enum ProgressFixture: String { case normal, conflict }
    enum ContributionsFixture: String {
        case guest, empty, populated, error
        case reviewHistory = "review-history"
        case editConflict = "edit-conflict"
    }
    enum LocatorFixture: String { case unbound, roles, bound, active }
    enum PointDetailFixture: String { case populated, guest, errors, conflict }
    enum PointDetailTarget: String { case none, comment, image }
    enum PointDetailHost: String { case map, layer }

    static let layerPresented = Notification.Name("OEMiOS.layerFixturePresented")
    private static let arguments = ProcessInfo.processInfo.arguments
    static let cards = arguments.contains("--parity-cards")
    static let darkCards = arguments.contains("--parity-dark")
    static let themeCycle = arguments.contains("--parity-theme-cycle")
    static let developmentLogin = arguments.contains("--dev-login")
    static let authPreview = value("--auth-preview=").flatMap(AuthPreview.init(rawValue:))
    static let authLast = value("--auth-last=").flatMap(AuthMethod.init(rawValue:))
    static let authTheme = value("--auth-theme=").flatMap { ["dark", "light"].contains($0) ? $0 : nil }
    static let authEmail = "navigator@example.com"
    static let announcements = value("--panel=") == "announcements"
    static let announcementsEmpty = announcements && arguments.contains("--announcements-empty")
    static let notifications = value("--panel=") == "notifications"
    static let notificationsFixture = value("--notifications-fixture=").flatMap(NotificationsFixtureMode.init(rawValue:))
    static let notificationsLanguage = value("--notifications-language=")
    static let notificationsTheme = value("--notifications-theme=").flatMap { ["dark", "light", "auto"].contains($0) ? $0 : nil }
    static let stage5Panel: AppPanel? = value("--panel=").flatMap(AppPanel.init(rawValue:)).flatMap {
        [.settings, .language, .account, .contributions, .locator].contains($0) ? $0 : nil
    }
    @MainActor static let panelLanguage = value("--panel-language=").flatMap {
        Localization.bundled.catalogs[$0] == nil ? nil : $0
    }
    static let panelTheme = value("--panel-theme=").flatMap { ["dark", "light", "auto"].contains($0) ? $0 : nil }
    static let drawerSnap = value("--drawer-snap=").flatMap(Int.init)
    static let progressFixture = value("--progress-fixture=").flatMap(ProgressFixture.init(rawValue:))
    static let contributionsFixture = value("--contributions-fixture=").flatMap(ContributionsFixture.init(rawValue:))
    static let locatorFixture = value("--locator-fixture=").flatMap(LocatorFixture.init(rawValue:))
    static let fixtureNow = Date(timeIntervalSince1970: 1_797_000_000)
    static let pointDetailFixture: PointDetailFixture? = {
        if let fixture = value("--point-detail-fixture=") { return PointDetailFixture(rawValue: fixture) ?? .populated }
        if arguments.contains("--point-detail-fixture") || value("--point-detail-target=") != nil || value("--point-detail-host=") != nil {
            return .populated
        }
        return nil
    }()
    static let pointDetailTarget = value("--point-detail-target=").flatMap(PointDetailTarget.init(rawValue:)) ?? .none
    static let pointDetailHost = value("--point-detail-host=").flatMap(PointDetailHost.init(rawValue:)) ?? .map
    static let pointDetailEmptyComments = arguments.contains("--point-detail-empty-comments")
    static let detailPointID = "2100050112"
    static let detailCommentID = "fixture-deep-reply"
    static let detailImageID = "fixture-portrait"
    @MainActor static let pointDetailDefaults: UserDefaults = {
        let suite = "com.terraonline.oemios.point-detail-preview"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()
    @MainActor static let drawerDefaults: UserDefaults = {
        let suite = "com.terraonline.oemios.drawer-preview"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()

    @MainActor static func detailImage(named name: String) -> UIImage? {
        switch name {
        case "landscape": return detailLandscape
        case "portrait": return detailPortrait
        default: return nil
        }
    }

    @MainActor private static let detailLandscape = renderDetailImage(size: CGSize(width: 640, height: 360), portrait: false)
    @MainActor private static let detailPortrait = renderDetailImage(size: CGSize(width: 384, height: 480), portrait: true)

    @MainActor private static func renderDetailImage(size: CGSize, portrait: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            UIColor(red: 0.76, green: 0.79, blue: 0.77, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for layer in 0..<5 {
                let ridge = size.height * (0.32 + CGFloat(layer) * 0.12)
                let shade = 0.63 - CGFloat(layer) * 0.09
                UIColor(red: shade * 0.87, green: shade, blue: shade * 0.94, alpha: 1).setFill()
                context.move(to: CGPoint(x: 0, y: ridge))
                for step in 1...16 {
                    let x = CGFloat(step) * size.width / 16
                    let phase = CGFloat(step) * (portrait ? 0.49 : 0.73) + CGFloat(layer)
                    let y = ridge + sin(phase) * size.height * 0.13 + cos(phase * 2.1) * size.height * 0.04
                    context.addLine(to: CGPoint(x: x, y: y))
                }
                context.addLine(to: CGPoint(x: size.width, y: size.height))
                context.addLine(to: CGPoint(x: 0, y: size.height))
                context.closePath()
                context.fillPath()
            }
        }
    }
    @MainActor static let stage5Defaults: UserDefaults = {
        let suite = "com.terraonline.oemios.stage5-preview"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()
    static let fixtureRoles: [OEMAPI.Role] = [
        .init(serverId: 1, roleId: "10001329", nickname: "Navigator", serverName: "America", level: 61, isDefault: true),
        .init(serverId: 2, roleId: "10004572", nickname: "Endministrator", serverName: "Asia", level: 28, isDefault: false)
    ]
    static let pointID = value("--parity-point=")
    static let zoomBenchmark = arguments.contains("--map-zoom-benchmark")
    static let inertiaBenchmark = arguments.contains("--map-inertia-benchmark")
    static let panBenchmark = arguments.contains("--map-pan-benchmark") || zoomBenchmark || inertiaBenchmark
    static let benchmarkRegion = value("--benchmark-region=")
    static let benchmarkSelectAll = panBenchmark && arguments.contains("--benchmark-select-all")
    static let benchmarkUnclustered = panBenchmark && arguments.contains("--benchmark-unclustered")
    static let benchmarkFactor = value("--benchmark-factor=").flatMap(Double.init)
        .flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    static let dialRegion = value("--parity-layer-mode=") == "dial"
        ? value("--parity-layer-region=").flatMap { DialScenePack.regions.contains($0) ? $0 : nil }
        : nil
    static let dialBenchmark = value("--dial-benchmark=")
    static let dialBenchmarkSeconds = value("--dial-benchmark-seconds=").flatMap(Double.init)
        .flatMap { $0.isFinite && $0 > 0 ? min($0, 120) : nil }
    static let dialExactWebFit = arguments.contains("--dial-exact-web-fit")
    static let layerRegionLocator = arguments.contains("--parity-layer-region-locator")
    static let layerFixture = layerRegionLocator || ["region", "mesh"].contains(value("--parity-layer-mode=") ?? "")
    static let layerExactWebFit = arguments.contains("--layer-exact-web-fit") || dialExactWebFit
    static let traceMapInteraction = arguments.contains("--trace-map-interaction")

    static func value(_ prefix: String) -> String? {
        arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    @MainActor static let contributionImage = UIGraphicsImageRenderer(size: CGSize(width: 360, height: 180)).image { context in
        UIColor.systemTeal.withAlphaComponent(0.20).setFill()
        context.fill(CGRect(x: 0, y: 0, width: 360, height: 180))
        UIImage(systemName: "photo", withConfiguration: UIImage.SymbolConfiguration(pointSize: 42))?
            .withTintColor(.systemTeal, renderingMode: .alwaysOriginal)
            .draw(in: CGRect(x: 153, y: 65, width: 54, height: 50))
    }

    static func fixtureContributions(kind: String, status: String, latest: Bool, edits: [String: String],
                                     deleted: Set<String>, markerID: String?) throws -> OEMAPI.Contributions {
        let mode = contributionsFixture ?? .populated
        if mode == .error { throw URLError(.notConnectedToInternet) }
        guard mode != .empty, mode != .guest else { return .init(items: [], nextCursor: nil) }
        let iso = ISO8601DateFormatter()
        let submitted = iso.string(from: fixtureNow.addingTimeInterval(-7200))
        let reviewed = iso.string(from: fixtureNow.addingTimeInterval(-3600))
        let statuses = mode == .editConflict ? ["active"] : ["active", "pending_openai", "pending_audit", "flagged", "stale", "rejected"]
        let items = statuses.enumerated().compactMap { index, reviewStatus -> OEMAPI.Contribution? in
            let id = "preview-\(kind)-\(index)"
            guard !deleted.contains(id), status.isEmpty || status == reviewStatus else { return nil }
            let published = reviewStatus == "active" || reviewStatus == "flagged"
            let snapshot = "snapshot-\(index)-\(latest ? 2 : 1)"
            let history: [OEMAPI.Contribution.Review.Event] = mode == .reviewHistory ? [
                .init(id: "ai-\(index)", snapshotId: snapshot, from: "pending_openai", to: "pending_audit",
                      source: "ai", note: "Marker and region verified.", at: reviewed),
                .init(id: "manual-\(index)", snapshotId: snapshot, from: "pending_audit", to: reviewStatus,
                      source: "manual", note: "The route was checked against the current map.", at: reviewed)
            ] : []
            let comment = latest ? "Use the east entrance after clearing the path." : "The entrance is on the east side."
            return .init(id: id, kind: kind, markerId: markerID ?? "preview-marker", poiType: "",
                         content: kind == "comment" ? edits[id] ?? comment : nil,
                         previewUrl: nil, status: published ? "active" : reviewStatus,
                         snapshotId: snapshot, reviewStatus: reviewStatus, visibility: published ? "public" : "private",
                         createdAt: submitted, deletedAt: reviewStatus == "stale" ? reviewed : nil,
                         authorDeletedAt: nil, adminDeletedAt: nil, review: .init(events: history,
                             path: [.init(key: "uploaded", at: submitted), .init(key: "ai", at: reviewed),
                                    .init(key: "manual", at: published ? reviewed : nil), .init(key: "public", at: published ? reviewed : nil)],
                             manual: true, published: published))
        }
        return .init(items: items, nextCursor: nil)
    }
}
#endif
