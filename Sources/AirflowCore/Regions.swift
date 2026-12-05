import Foundation
#if canImport(simd)
import simd
#endif
import FoamKit

/// Which part of the airframe a wall face belongs to. Worked out from geometry
/// alone — the STL carries no part names by the time it reaches the solver.
public enum Region: String, Codable, CaseIterable, Sendable {
    case nose
    case body
    case fins
    case base
    case interior

    public var label: String {
        switch self {
        case .nose:     return "Nose cone"
        case .body:     return "Body tube"
        case .fins:     return "Fins"
        case .base:     return "Base / aft face"
        case .interior: return "Interior (mesh leak)"
        }
    }
}

/// Axial/radial frame of the airframe, plus a region label per wall face.
public struct Segmentation: Sendable {
    /// Distance aft of the nose tip, per face. Metres.
    public var station: [Double]
    /// Distance from the body axis, per face. Metres.
    public var radius: [Double]
    public var region: [Region]

    public var length: Double
    public var maxRadius: Double
    /// Radius of the cylindrical body tube, ignoring fins.
    public var bodyRadius: Double
    public var noseLength: Double
    public var finStart: Double
    public var finEnd: Double
    public var axisOrigin: SIMD3<Double>
    public var axisDirection: SIMD3<Double>

    public var finenessRatio: Double { bodyRadius > 0 ? length / (2 * bodyRadius) : 0 }

    /// Faces belonging to a region.
    public func indices(_ r: Region) -> [Int] {
        (0..<region.count).filter { region[$0] == r }
    }
}

public enum Segmenter {

    /// Build the airframe frame and classify faces.
    ///
    /// The rules are deliberately simple and geometric:
    /// fins are whatever sticks out past the tube radius, the base is the
    /// aft-facing cap, the nose runs from the tip until the radius plateaus,
    /// and anything at small radius behind the nose is an interior surface
    /// that only exists because the STL was not watertight.
    public static func segment(_ w: PolyMesh.WallFaces, flow: SIMD3<Double>) -> Segmentation {
        let n = w.count
        let d = simd_normalize(flow)

        var centres = [SIMD3<Double>](repeating: .zero, count: n)
        var areaSum = 0.0
        var weighted = SIMD3<Double>.zero
        for i in 0..<n {
            let c = SIMD3<Double>(Double(w.centre[i].x), Double(w.centre[i].y), Double(w.centre[i].z))
            centres[i] = c
            let a = Double(w.area[i])
            weighted += c * a
            areaSum += a
        }
        let centroid = areaSum > 0 ? weighted / areaSum : .zero

        // Nose tip is the most upstream point; stations grow going aft.
        var sRaw = [Double](repeating: 0, count: n)
        var sMin = Double.greatestFiniteMagnitude, sMax = -Double.greatestFiniteMagnitude
        for i in 0..<n {
            let s = simd_dot(centres[i], d)
            sRaw[i] = s
            sMin = min(sMin, s); sMax = max(sMax, s)
        }
        let length = max(sMax - sMin, 1e-9)

        var station = [Double](repeating: 0, count: n)
        var radius = [Double](repeating: 0, count: n)
        var maxRadius = 0.0
        // Axis line: through the area centroid, along the flow direction.
        let axisOrigin = centroid - d * simd_dot(centroid, d) + d * sMin
        for i in 0..<n {
            station[i] = sRaw[i] - sMin
            let rel = centres[i] - axisOrigin
            let r = simd_length(rel - d * simd_dot(rel, d))
            radius[i] = r
            maxRadius = max(maxRadius, r)
        }

        // Body-tube radius: per-station median radius, then a high percentile
        // across stations. Median kills the fins inside a bin; the percentile
        // picks the plateau rather than the nose taper.
        let nBins = 200
        var bins = [[Double]](repeating: [], count: nBins)
        for i in 0..<n {
            let b = min(nBins - 1, max(0, Int(station[i] / length * Double(nBins))))
            bins[b].append(radius[i])
        }
        var binMedian = [Double](repeating: 0, count: nBins)
        for b in 0..<nBins where !bins[b].isEmpty {
            let s = bins[b].sorted()
            binMedian[b] = s[s.count / 2]
        }
        let occupied = binMedian.filter { $0 > 0 }.sorted()
        let bodyRadius = occupied.isEmpty ? maxRadius
                       : occupied[min(Int(Double(occupied.count) * 0.75), occupied.count - 1)]

        // Nose ends where the median radius first reaches the tube radius.
        var noseBin = 0
        for b in 0..<nBins where binMedian[b] >= bodyRadius * 0.95 { noseBin = b; break }
        let noseLength = Double(noseBin) / Double(nBins) * length

        // Fin span: the axial extent of everything sticking out past the tube.
        let finThreshold = bodyRadius * 1.12
        var finStart = length, finEnd = 0.0
        for i in 0..<n where radius[i] > finThreshold {
            finStart = min(finStart, station[i]); finEnd = max(finEnd, station[i])
        }
        if finEnd <= finStart { finStart = length; finEnd = length }

        var region = [Region](repeating: .body, count: n)
        for i in 0..<n {
            let nrm = SIMD3<Double>(Double(w.normal[i].x), Double(w.normal[i].y), Double(w.normal[i].z))
            let aftFacing = simd_dot(nrm, d)

            if radius[i] > finThreshold {
                region[i] = .fins
            } else if aftFacing > 0.7 && station[i] > length * 0.6 {
                region[i] = .base
            } else if station[i] <= noseLength {
                region[i] = .nose
            } else if radius[i] < bodyRadius * 0.85 {
                // well inside the outer skin, behind the nose: this is a face
                // the mesher only reached because the geometry has open shells
                region[i] = .interior
            } else {
                region[i] = .body
            }
        }

        return Segmentation(station: station, radius: radius, region: region,
                            length: length, maxRadius: maxRadius, bodyRadius: bodyRadius,
                            noseLength: noseLength, finStart: finStart, finEnd: finEnd,
                            axisOrigin: axisOrigin, axisDirection: d)
    }
}
