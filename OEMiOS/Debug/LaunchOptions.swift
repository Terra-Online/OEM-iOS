#if DEBUG
import Foundation

/// Launch-only fixtures are excluded from release builds. Existing flags remain
/// stable for the visual and performance validation scripts.
enum LaunchOptions {
    private static let arguments = ProcessInfo.processInfo.arguments
    static let cards = arguments.contains("--parity-cards")
    static let darkCards = arguments.contains("--parity-dark")
    static let themeCycle = arguments.contains("--parity-theme-cycle")
    static let developmentLogin = arguments.contains("--dev-login")
    static let pointID = value("--parity-point=")
    static let zoomBenchmark = arguments.contains("--map-zoom-benchmark")
    static let inertiaBenchmark = arguments.contains("--map-inertia-benchmark")
    static let panBenchmark = arguments.contains("--map-pan-benchmark") || zoomBenchmark || inertiaBenchmark
    static let benchmarkRegion = value("--benchmark-region=")
    static let benchmarkSelectAll = panBenchmark && arguments.contains("--benchmark-select-all")
    static let benchmarkUnclustered = panBenchmark && arguments.contains("--benchmark-unclustered")
    static let benchmarkFactor = value("--benchmark-factor=").flatMap(Double.init)
        .flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    static let traceMapInteraction = arguments.contains("--trace-map-interaction")

    static func value(_ prefix: String) -> String? {
        arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
}
#endif
