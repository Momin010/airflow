import Foundation
#if canImport(simd)
import simd
#endif

/// An OpenFOAM case directory: time folders, fields, and the mesh.
public struct FoamCase: Sendable {
    public let root: URL
    public let times: [String]           // sorted ascending, "0" first
    public let name: String

    public init?(root: URL) {
        let fm = FileManager.default
        let poly = root.appendingPathComponent("constant/polyMesh/points")
        guard fm.fileExists(atPath: poly.path) else { return nil }
        self.root = root
        self.name = root.lastPathComponent

        let kids = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        // A time directory is one whose name parses as a number.
        let t = kids.filter { Double($0) != nil }
                    .filter { var d: ObjCBool = false
                              _ = fm.fileExists(atPath: root.appendingPathComponent($0).path, isDirectory: &d)
                              return d.boolValue }
        self.times = t.sorted { (Double($0) ?? 0) < (Double($1) ?? 0) }
    }

    public var latestTime: String? { times.last }

    /// Field names available at a given time.
    public func fields(at time: String) -> [String] {
        let dir = root.appendingPathComponent(time)
        let kids = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return kids.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".gz") }.sorted()
    }

    public func fieldURL(_ name: String, at time: String) -> URL {
        root.appendingPathComponent(time).appendingPathComponent(name)
    }

    public var polyMeshDir: String {
        root.appendingPathComponent("constant/polyMesh").path
    }

    /// Find plausible cases at or just below a chosen folder.
    public static func discover(at url: URL) -> [FoamCase] {
        if let c = FoamCase(root: url) { return [c] }
        let kids = (try? FileManager.default.contentsOfDirectory(at: url,
                        includingPropertiesForKeys: nil)) ?? []
        return kids.compactMap { FoamCase(root: $0) }
    }
}
