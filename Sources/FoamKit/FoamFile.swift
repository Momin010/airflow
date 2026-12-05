import Foundation
#if canImport(simd)
import simd
#endif

/// Errors surfaced while reading an OpenFOAM file.
public enum FoamError: LocalizedError {
    case unreadable(String)
    case badHeader(String)
    case unexpected(String, at: Int)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let p):      return "Could not read \(p)"
        case .badHeader(let p):       return "No FoamFile header in \(p)"
        case .unexpected(let w, let i): return "Expected \(w) at byte \(i)"
        case .unsupported(let w):     return "Unsupported: \(w)"
        }
    }
}

/// The `FoamFile { ... }` dictionary at the top of every OpenFOAM file.
public struct FoamHeader: Sendable {
    public var format: String = "ascii"
    public var className: String = ""
    public var object: String = ""
    public var labelBytes: Int = 4
    public var scalarBytes: Int = 8
    public var isBinary: Bool { format == "binary" }
}

/// A cursor over an OpenFOAM file. These files are ASCII text with raw binary
/// blobs spliced in, so the reader has to switch between the two as it goes.
public final class FoamFile {
    public let data: [UInt8]
    public private(set) var pos: Int = 0
    public private(set) var header = FoamHeader()
    public let path: String

    public init(path: String) throws {
        guard let d = FileManager.default.contents(atPath: path) else {
            throw FoamError.unreadable(path)
        }
        self.path = path
        self.data = [UInt8](d)
        try readHeader()
    }

    // MARK: - character helpers

    @inline(__always) private func isSpace(_ c: UInt8) -> Bool {
        c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09
    }

    /// Advance past whitespace, `// line` comments and `/* block */` comments.
    public func skipSpace() {
        while pos < data.count {
            let c = data[pos]
            if isSpace(c) { pos += 1; continue }
            if c == 0x2F, pos + 1 < data.count {           // '/'
                let n = data[pos + 1]
                if n == 0x2F {                              // "//"
                    while pos < data.count && data[pos] != 0x0A { pos += 1 }
                    continue
                }
                if n == 0x2A {                              // "/*"
                    pos += 2
                    while pos + 1 < data.count && !(data[pos] == 0x2A && data[pos + 1] == 0x2F) { pos += 1 }
                    pos = min(pos + 2, data.count)
                    continue
                }
            }
            break
        }
    }

    /// Read a bare word / number token. Punctuation returns as a 1-char token.
    public func token() -> String {
        skipSpace()
        guard pos < data.count else { return "" }
        let c = data[pos]
        if c == 0x7B || c == 0x7D || c == 0x28 || c == 0x29 || c == 0x3B || c == 0x5B || c == 0x5D {
            pos += 1
            return String(UnicodeScalar(c))
        }
        let start = pos
        while pos < data.count {
            let d = data[pos]
            if isSpace(d) || d == 0x7B || d == 0x7D || d == 0x28 || d == 0x29 || d == 0x3B { break }
            pos += 1
        }
        return String(decoding: data[start..<pos], as: UTF8.self)
    }

    /// Look at the next token without consuming it.
    public func peek() -> String {
        let save = pos
        let t = token()
        pos = save
        return t
    }

    public func expect(_ s: String) throws {
        let t = token()
        guard t == s else { throw FoamError.unexpected("'\(s)' but found '\(t)'", at: pos) }
    }

    public func readInt() throws -> Int {
        let t = token()
        guard let v = Int(t) else { throw FoamError.unexpected("integer, found '\(t)'", at: pos) }
        return v
    }

    /// Skip forward to just past the next occurrence of `word` as a token.
    @discardableResult
    public func seek(_ word: String) -> Bool {
        while pos < data.count {
            let save = pos
            let t = token()
            if t.isEmpty { pos = save; return false }
            if t == word { return true }
        }
        return false
    }

    // MARK: - header

    private func readHeader() throws {
        guard seek("FoamFile") else { throw FoamError.badHeader(path) }
        try expect("{")
        while true {
            let k = token()
            if k == "}" || k.isEmpty { break }
            var vals: [String] = []
            while true {
                let v = token()
                if v == ";" || v.isEmpty { break }
                vals.append(v)
            }
            let v = vals.joined(separator: " ")
            switch k {
            case "format":  header.format = v
            case "class":   header.className = v
            case "object":  header.object = v
            case "arch":
                // e.g. "LSB;label=32;scalar=64"
                if let r = v.range(of: "label=") {
                    let n = v[r.upperBound...].prefix { $0.isNumber }
                    header.labelBytes = (Int(n) ?? 32) / 8
                }
                if let r = v.range(of: "scalar=") {
                    let n = v[r.upperBound...].prefix { $0.isNumber }
                    header.scalarBytes = (Int(n) ?? 64) / 8
                }
            default: break
            }
        }
    }

    // MARK: - binary blobs

    /// Consume `count * stride` raw bytes wrapped in parentheses.
    private func binaryBlob(count: Int, stride: Int) throws -> ArraySlice<UInt8> {
        skipSpace()
        guard pos < data.count, data[pos] == 0x28 else {
            throw FoamError.unexpected("'(' before binary block", at: pos)
        }
        pos += 1
        let start = pos
        let end = start + count * stride
        guard end <= data.count else { throw FoamError.unexpected("binary block of \(count) elements", at: pos) }
        pos = end
        skipSpace()
        if pos < data.count, data[pos] == 0x29 { pos += 1 }   // ')'
        return data[start..<end]
    }

    // MARK: - typed list readers
    //
    // Each reader accepts `<count>( ... )` in binary or ascii, and also the
    // `uniform <value>` shorthand that OpenFOAM uses for constant fields.

    public func readLabelList() throws -> [Int32] {
        skipSpace()
        let n = try readInt()
        if header.isBinary {
            let raw = try binaryBlob(count: n, stride: header.labelBytes)
            var out = [Int32](repeating: 0, count: n)
            if header.labelBytes == 4 {
                raw.withUnsafeBytes { buf in
                    let p = buf.bindMemory(to: Int32.self)
                    for i in 0..<n { out[i] = Int32(littleEndian: p[i]) }
                }
            } else {
                raw.withUnsafeBytes { buf in
                    let p = buf.bindMemory(to: Int64.self)
                    for i in 0..<n { out[i] = Int32(truncatingIfNeeded: Int64(littleEndian: p[i])) }
                }
            }
            return out
        }
        try expect("(")
        var out = [Int32](repeating: 0, count: n)
        for i in 0..<n { out[i] = Int32(try readInt()) }
        try expect(")")
        return out
    }

    public func readScalarList() throws -> [Float] {
        skipSpace()
        let n = try readInt()
        if header.isBinary {
            let raw = try binaryBlob(count: n, stride: header.scalarBytes)
            var out = [Float](repeating: 0, count: n)
            raw.withUnsafeBytes { buf in
                if header.scalarBytes == 8 {
                    let p = buf.bindMemory(to: Float64.self)
                    for i in 0..<n { out[i] = Float(p[i]) }
                } else {
                    let p = buf.bindMemory(to: Float32.self)
                    for i in 0..<n { out[i] = p[i] }
                }
            }
            return out
        }
        try expect("(")
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n { out[i] = Float(token()) ?? 0 }
        try expect(")")
        return out
    }

    public func readVectorList() throws -> [SIMD3<Float>] {
        skipSpace()
        let n = try readInt()
        if header.isBinary {
            let raw = try binaryBlob(count: n, stride: header.scalarBytes * 3)
            var out = [SIMD3<Float>](repeating: .zero, count: n)
            raw.withUnsafeBytes { buf in
                if header.scalarBytes == 8 {
                    let p = buf.bindMemory(to: Float64.self)
                    for i in 0..<n {
                        out[i] = SIMD3<Float>(Float(p[3*i]), Float(p[3*i+1]), Float(p[3*i+2]))
                    }
                } else {
                    let p = buf.bindMemory(to: Float32.self)
                    for i in 0..<n {
                        out[i] = SIMD3<Float>(p[3*i], p[3*i+1], p[3*i+2])
                    }
                }
            }
            return out
        }
        try expect("(")
        var out = [SIMD3<Float>](repeating: .zero, count: n)
        for i in 0..<n {
            try expect("(")
            let x = Float(token()) ?? 0, y = Float(token()) ?? 0, z = Float(token()) ?? 0
            try expect(")")
            out[i] = SIMD3<Float>(x, y, z)
        }
        try expect(")")
        return out
    }

    /// Read the `internalField` of a vol*Field, handling `uniform` and `nonuniform`.
    /// `cellCount` is used to expand a uniform value.
    public func readInternalVectorField(cellCount: Int) throws -> [SIMD3<Float>] {
        guard seek("internalField") else { throw FoamError.unsupported("no internalField in \(path)") }
        let kind = token()
        if kind == "uniform" {
            try expect("(")
            let x = Float(token()) ?? 0, y = Float(token()) ?? 0, z = Float(token()) ?? 0
            try expect(")")
            return [SIMD3<Float>](repeating: SIMD3(x, y, z), count: cellCount)
        }
        // nonuniform List<vector>
        _ = token()                       // "List<vector>"
        return try readVectorList()
    }

    // MARK: - boundaryField
    //
    // A patch entry carries its face values under `value`, but only when the BC
    // is a `calculated`/`fixedValue` kind. `zeroGradient` and `noSlip` patches
    // have no value list at all, so callers get nil and must fall back to the
    // owner-cell value (which for zeroGradient is exactly right).
    //
    // The dictionary has to be walked properly rather than scanned for the patch
    // name: earlier patches may contain raw binary blobs whose bytes can look
    // like braces, so tokenising past them would desynchronise the cursor.

    private enum PatchValue {
        case scalars([Float])
        case vectors([SIMD3<Float>])
        case none
    }

    /// Walk `boundaryField` and return the `value` entry of one patch.
    private func patchValue(_ patchName: String, vector: Bool) throws -> PatchValue {
        pos = 0
        guard seek("boundaryField") else { return .none }
        try expect("{")
        while true {
            let name = token()
            if name == "}" || name.isEmpty { break }
            try expect("{")
            var found = PatchValue.none
            while true {
                let k = token()
                if k == "}" || k.isEmpty { break }
                if k == "value" {
                    found = try readValueEntry(vector: vector)
                    continue
                }
                // skip an uninteresting entry, blob-safely
                while true {
                    let v = peek()
                    if v == ";" { _ = token(); break }
                    if v.isEmpty || v == "}" { break }
                    if v == "nonuniform" || v == "uniform" {
                        _ = try readValueEntry(vector: vector)
                        continue
                    }
                    _ = token()
                }
            }
            if name == patchName { return found }
        }
        return .none
    }

    /// Parse `uniform <v>` or `nonuniform List<t> n(...)`, consuming the `;`.
    private func readValueEntry(vector: Bool) throws -> PatchValue {
        let kind = token()
        if kind == "uniform" {
            if vector {
                try expect("(")
                let x = Float(token()) ?? 0, y = Float(token()) ?? 0, z = Float(token()) ?? 0
                try expect(")")
                if peek() == ";" { _ = token() }
                // A uniform patch value has no per-face length here; the caller
                // expands it once it knows the face count.
                return .vectors([SIMD3<Float>(x, y, z)])
            }
            let s = Float(token()) ?? 0
            if peek() == ";" { _ = token() }
            return .scalars([s])
        }
        guard kind == "nonuniform" else {
            // some other BC keyword (zeroGradient, noSlip, ...) — skip to ';'
            while true { let v = token(); if v == ";" || v.isEmpty { break } }
            return .none
        }
        if peek().hasPrefix("List<") { _ = token() }
        let out: PatchValue = vector ? .vectors(try readVectorList())
                                     : .scalars(try readScalarList())
        if peek() == ";" { _ = token() }
        return out
    }

    /// Per-face scalar values on `patch`, or nil if the BC stores no value list.
    /// A `uniform` entry is expanded to `faceCount`.
    public func readPatchScalarField(_ patch: String, faceCount: Int) throws -> [Float]? {
        guard case .scalars(let v) = try patchValue(patch, vector: false) else { return nil }
        if v.count == 1 && faceCount != 1 { return [Float](repeating: v[0], count: faceCount) }
        return v
    }

    /// Per-face vector values on `patch`, or nil if the BC stores no value list.
    public func readPatchVectorField(_ patch: String, faceCount: Int) throws -> [SIMD3<Float>]? {
        guard case .vectors(let v) = try patchValue(patch, vector: true) else { return nil }
        if v.count == 1 && faceCount != 1 { return [SIMD3<Float>](repeating: v[0], count: faceCount) }
        return v
    }

    public func readInternalScalarField(cellCount: Int) throws -> [Float] {
        guard seek("internalField") else { throw FoamError.unsupported("no internalField in \(path)") }
        let kind = token()
        if kind == "uniform" {
            return [Float](repeating: Float(token()) ?? 0, count: cellCount)
        }
        _ = token()                       // "List<scalar>"
        return try readScalarList()
    }
}
