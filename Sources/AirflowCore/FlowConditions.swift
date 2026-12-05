import Foundation
#if canImport(simd)
import simd
#endif

/// Everything needed to turn raw field values into coefficients, plus the
/// freestream direction so the analysis knows which way is "aft".
public struct FlowConditions: Codable, Sendable {
    public var speed: Double              // m/s, freestream magnitude
    public var altitude: Double           // m
    public var angleOfAttackDeg: Double
    /// Unit vector the air travels along, i.e. nose -> tail.
    public var flowDirection: [Double]
    public var referenceArea: Double      // m^2, body frontal area
    public var referenceLength: Double    // m, body diameter
    public var atmosphere: Atmosphere

    public var dynamicPressure: Double { 0.5 * atmosphere.density * speed * speed }
    public var mach: Double { speed / atmosphere.soundSpeed }
    public var axis: SIMD3<Double> {
        let d = SIMD3(flowDirection[0], flowDirection[1], flowDirection[2])
        let n = simd_length(d)
        return n > 0 ? d / n : SIMD3(0, 0, -1)
    }
    public func reynolds(length: Double) -> Double {
        speed * length / atmosphere.kinematicViscosity
    }

    public init(speed: Double,
                altitude: Double = 0,
                angleOfAttackDeg: Double = 0,
                flowDirection: [Double] = [0, 0, -1],
                referenceArea: Double,
                referenceLength: Double) {
        self.speed = speed
        self.altitude = altitude
        self.angleOfAttackDeg = angleOfAttackDeg
        self.flowDirection = flowDirection
        self.referenceArea = referenceArea
        self.referenceLength = referenceLength
        self.atmosphere = Atmosphere(altitude: altitude)
    }
}
