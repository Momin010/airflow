import Foundation
import simd

/// Perceptual colour maps, expanded to a 256-entry LUT for the shaders.
enum Colormap: String, CaseIterable, Identifiable {
    case turbo    = "Turbo"
    case viridis  = "Viridis"
    case inferno  = "Inferno"
    case coolWarm = "Cool → Warm"
    case ice      = "Ice"

    var id: String { rawValue }

    /// Control points, linearly interpolated into the LUT.
    private var stops: [SIMD3<Float>] {
        switch self {
        case .turbo:
            return [SIMD3(0.19,0.07,0.23), SIMD3(0.27,0.31,0.71), SIMD3(0.10,0.63,0.86),
                    SIMD3(0.14,0.85,0.51), SIMD3(0.62,0.96,0.24), SIMD3(0.96,0.83,0.19),
                    SIMD3(0.98,0.51,0.13), SIMD3(0.85,0.20,0.07), SIMD3(0.48,0.02,0.01)]
        case .viridis:
            return [SIMD3(0.267,0.005,0.329), SIMD3(0.283,0.141,0.458), SIMD3(0.254,0.265,0.530),
                    SIMD3(0.207,0.372,0.553), SIMD3(0.164,0.471,0.558), SIMD3(0.128,0.567,0.551),
                    SIMD3(0.135,0.659,0.518), SIMD3(0.267,0.749,0.441), SIMD3(0.478,0.821,0.318),
                    SIMD3(0.741,0.873,0.150), SIMD3(0.993,0.906,0.144)]
        case .inferno:
            return [SIMD3(0.001,0.000,0.014), SIMD3(0.159,0.044,0.329), SIMD3(0.397,0.083,0.433),
                    SIMD3(0.624,0.165,0.388), SIMD3(0.834,0.288,0.257), SIMD3(0.960,0.490,0.084),
                    SIMD3(0.988,0.717,0.155), SIMD3(0.988,0.998,0.645)]
        case .coolWarm:
            return [SIMD3(0.230,0.299,0.754), SIMD3(0.552,0.690,0.996), SIMD3(0.866,0.866,0.866),
                    SIMD3(0.968,0.647,0.510), SIMD3(0.706,0.016,0.150)]
        case .ice:
            return [SIMD3(0.015,0.02,0.09), SIMD3(0.05,0.18,0.42), SIMD3(0.08,0.42,0.71),
                    SIMD3(0.24,0.68,0.86), SIMD3(0.60,0.87,0.94), SIMD3(0.94,0.99,1.00)]
        }
    }

    /// 256 RGBA entries for upload as a constant buffer.
    func lut() -> [SIMD4<Float>] {
        let s = stops
        return (0..<256).map { i in
            let t = Float(i) / 255.0 * Float(s.count - 1)
            let a = min(Int(t), s.count - 1)
            let b = min(a + 1, s.count - 1)
            let c = simd_mix(s[a], s[b], SIMD3<Float>(repeating: t - Float(a)))
            return SIMD4<Float>(c.x, c.y, c.z, 1)
        }
    }

    /// SwiftUI gradient preview of the same ramp.
    var previewStops: [SIMD3<Float>] { stops }
}
