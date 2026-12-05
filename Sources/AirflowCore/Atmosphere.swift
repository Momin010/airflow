import Foundation

/// 1976 International Standard Atmosphere, troposphere branch (0–11 km).
/// Model-rocket altitudes never leave that branch, so no need for more.
public struct Atmosphere: Codable, Sendable {
    public var altitude: Double        // m
    public var temperature: Double     // K
    public var pressure: Double        // Pa
    public var density: Double         // kg/m^3
    public var soundSpeed: Double      // m/s
    public var kinematicViscosity: Double  // m^2/s
    public var dynamicViscosity: Double    // Pa.s

    public static let R = 287.058       // J/(kg.K), dry air
    public static let gamma = 1.4
    public static let cp = 1005.0        // J/(kg.K)
    public static let prandtl = 0.71

    public init(altitude h: Double = 0) {
        let T = 288.15 - 0.0065 * h
        let p = 101_325.0 * pow(T / 288.15, 5.25588)
        let rho = p / (Atmosphere.R * T)
        // Sutherland's law
        let mu = 1.458e-6 * pow(T, 1.5) / (T + 110.4)
        altitude = h
        temperature = T
        pressure = p
        density = rho
        soundSpeed = (Atmosphere.gamma * Atmosphere.R * T).squareRoot()
        dynamicViscosity = mu
        kinematicViscosity = mu / rho
    }
}
