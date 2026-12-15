import Foundation

enum LayerFraming {
    static let horizontalScale: Float = {
        #if DEBUG
        return LaunchOptions.layerExactWebFit ? 1 : 1.5
        #else
        return 1.5
        #endif
    }()

    static func scale(size: SIMD2<Float>, fill: SIMD2<Float>, extent: SIMD2<Float>, horizontal: Float) -> Float {
        min(horizontal * size.x * fill.x / max(1, extent.x), size.y * fill.y / max(1, extent.y))
    }
    static func limitPortals(_ scale: Float, size: SIMD2<Float>, span: SIMD2<Float>) -> Float {
        let inset = min(18, size.x * 0.1, size.y * 0.1)
        return min(scale, (size.x - 2 * inset) / max(1, span.x), (size.y - 2 * inset) / max(1, span.y))
    }
}
