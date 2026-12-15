import simd

/// Unity uses positive Z for north. The Layers camera looks south along positive display Z.
struct LayerWorldFrame: Sendable {
    private let center: SIMD3<Float>
    private let tower: Bool

    init(minimum: SIMD3<Float>, maximum: SIMD3<Float>, level: String) {
        tower = level == "indie_dg007"
        let mid = (minimum + maximum) * 0.5
        center = SIMD3(mid.x, (Self.displayY(minimum.y, tower) + Self.displayY(maximum.y, tower)) * 0.5, mid.z)
    }

    private static func displayY(_ y: Float, _ tower: Bool) -> Float {
        guard tower, y > 300 else { return y }
        return y >= 2140 ? y - 1740 : 300 + (y - 300) * (100 / 1840)
    }

    /// Maps destination-local coordinates into the source renderer's frame.
    func translation(from destination: LayerWorldFrame, sourceLevel: String, destinationLevel: String, portal: LayerPortal?, fallback: SIMD3<Float>) -> SIMD3<Float> {
        // The bundled regional manifests share game coordinates in the map01 and map02 outdoor scenes.
        for prefix in ["map01_lv", "map02_lv"] where sourceLevel.hasPrefix(prefix) && destinationLevel.hasPrefix(prefix) {
            return world(.zero) - destination.world(.zero)
        }
        if let portal { return world(portal.position) - destination.world(portal.arrival) }
        return fallback
    }

    func worldY(_ gameY: Float) -> Float { (Self.displayY(gameY, tower) - center.y) * 1.6 }

    func gameY(_ worldY: Float) -> Float {
        let y = worldY / 1.6 + center.y
        guard tower, y > 300 else { return y }
        return y >= 400 ? y + 1740 : 300 + (y - 300) * (1840 / 100)
    }

    func offsetWorldY(_ y: Float, metres: Float) -> Float { worldY(gameY(y) + metres) }

    func world(_ point: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(point.x - center.x, worldY(point.y), center.z - point.z)
    }
}
