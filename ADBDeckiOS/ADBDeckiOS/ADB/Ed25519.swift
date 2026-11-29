import Foundation

/// Edwards25519 group arithmetic for SPAKE2 pairing (CryptoKit does not expose raw points).
/// Field elements use sixteen signed 16-bit limbs, following TweetNaCl.
enum Ed25519 {
    typealias Field = [Int64]

    struct Point {
        var x: Field, y: Field, z: Field, t: Field

        static let identity = Point(x: FieldMath.zero, y: FieldMath.one, z: FieldMath.one, t: FieldMath.zero)
        static let base = Point(encoded: [0x58] + [UInt8](repeating: 0x66, count: 31))!

        /// Decodes a compressed point like BoringSSL's `x25519_ge_frombytes_vartime`.
        init?<Bytes: Collection>(encoded bytes: Bytes) where Bytes.Element == UInt8 {
            let s = [UInt8](bytes)
            guard s.count == 32 else { return nil }
            let y = FieldMath.unpack(s)
            let y2 = FieldMath.square(y)
            let u = FieldMath.sub(y2, FieldMath.one)
            let v = FieldMath.add(FieldMath.mul(y2, FieldMath.d), FieldMath.one)
            let v3 = FieldMath.mul(FieldMath.square(v), v)
            let uv7 = FieldMath.mul(u, FieldMath.mul(FieldMath.square(v3), v))
            var x = FieldMath.mul(FieldMath.mul(u, v3), FieldMath.pow2523(uv7))
            let vxx = FieldMath.mul(v, FieldMath.square(x))
            if !FieldMath.isZero(FieldMath.sub(vxx, u)) {
                guard FieldMath.isZero(FieldMath.add(vxx, u)) else { return nil }
                x = FieldMath.mul(x, FieldMath.sqrtMinusOne)
            }
            if FieldMath.isNegative(x) != (s[31] >> 7 == 1) { x = FieldMath.sub(FieldMath.zero, x) }
            self.init(x: x, y: y, z: FieldMath.one, t: FieldMath.mul(x, y))
        }

        init(x: Field, y: Field, z: Field, t: Field) {
            self.x = x; self.y = y; self.z = z; self.t = t
        }

        var encoded: [UInt8] {
            let inverse = FieldMath.invert(z)
            var out = FieldMath.pack(FieldMath.mul(y, inverse))
            if FieldMath.isNegative(FieldMath.mul(x, inverse)) { out[31] ^= 0x80 }
            return out
        }

        var negated: Point {
            Point(x: FieldMath.sub(FieldMath.zero, x), y: y, z: z, t: FieldMath.sub(FieldMath.zero, t))
        }

        /// Unified extended-coordinates addition (also valid for doubling).
        static func + (p: Point, q: Point) -> Point {
            let a = FieldMath.mul(FieldMath.sub(p.y, p.x), FieldMath.sub(q.y, q.x))
            let b = FieldMath.mul(FieldMath.add(p.x, p.y), FieldMath.add(q.x, q.y))
            let c = FieldMath.mul(FieldMath.mul(p.t, q.t), FieldMath.d2)
            var d = FieldMath.mul(p.z, q.z)
            d = FieldMath.add(d, d)
            let e = FieldMath.sub(b, a), f = FieldMath.sub(d, c), g = FieldMath.add(d, c), h = FieldMath.add(b, a)
            return Point(x: FieldMath.mul(e, f), y: FieldMath.mul(h, g), z: FieldMath.mul(g, f), t: FieldMath.mul(e, h))
        }

        static func - (p: Point, q: Point) -> Point { p + q.negated }

        /// `scalar · self` for a 32-byte little-endian scalar, processing all 256 bits.
        func multiplied<Bytes: Collection>(by scalar: Bytes) -> Point where Bytes.Element == UInt8 {
            let s = [UInt8](scalar)
            precondition(s.count == 32)
            var result = Point.identity
            for bit in stride(from: 255, through: 0, by: -1) {
                result = result + result
                let sum = result + self
                if (s[bit / 8] >> (bit & 7)) & 1 == 1 { result = sum }
            }
            return result
        }

        func isEqual(to other: Point) -> Bool { encoded == other.encoded }
    }

    /// Scalars modulo the prime subgroup order ℓ = 2^252 + 27742317777372353535851937790883648493.
    enum Scalar {
        static let order: [UInt8] = [0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
                                     0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10]

        /// Reduces a 64-byte little-endian integer modulo ℓ (`x25519_sc_reduce`).
        static func reduce<Bytes: Collection>(_ wide: Bytes) -> [UInt8] where Bytes.Element == UInt8 {
            var x = [UInt8](wide).map(Int64.init)
            precondition(x.count == 64)
            let l = order.map(Int64.init)
            for i in stride(from: 63, through: 32, by: -1) {
                var carry: Int64 = 0
                var j = i - 32
                while j < i - 12 {
                    x[j] += carry - 16 * x[i] * l[j - (i - 32)]
                    carry = (x[j] + 128) >> 8
                    x[j] -= carry << 8
                    j += 1
                }
                x[j] += carry
                x[i] = 0
            }
            var carry: Int64 = 0
            for j in 0..<32 {
                x[j] += carry - (x[31] >> 4) * l[j]
                carry = x[j] >> 8
                x[j] &= 255
            }
            for j in 0..<32 { x[j] -= carry * l[j] }
            var out = [UInt8](repeating: 0, count: 32)
            for i in 0..<32 {
                x[i + 1] += x[i] >> 8
                out[i] = UInt8(x[i] & 255)
            }
            return out
        }

        /// 256-bit little-endian addition, discarding any carry out of the top byte.
        static func add(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
            var carry = 0
            return (0..<32).map { i in
                let sum = Int(a[i]) + Int(b[i]) + carry
                carry = sum >> 8
                return UInt8(sum & 0xff)
            }
        }

        static func shiftedLeft3(_ n: [UInt8]) -> [UInt8] {
            var carry: UInt8 = 0
            return n.map { byte in
                defer { carry = byte >> 5 }
                return byte << 3 | carry
            }
        }
    }
}

/// Arithmetic modulo p = 2^255 − 19.
enum FieldMath {
    typealias Field = Ed25519.Field

    static let zero = Field(repeating: 0, count: 16)
    static let one: Field = [1] + Field(repeating: 0, count: 15)
    static let d: Field = sub(zero, mul(small(121_665), invert(small(121_666))))
    static let d2: Field = add(d, d)
    /// 2^((p−1)/4), a square root of −1.
    static let sqrtMinusOne: Field = {
        var result = one
        let two = small(2)
        for bit in stride(from: 252, through: 0, by: -1) {
            result = square(result)
            if bit != 2 { result = mul(result, two) }
        }
        return result
    }()

    static func small(_ value: Int64) -> Field {
        var f = zero
        f[0] = value & 0xffff
        f[1] = value >> 16
        return f
    }

    static func carry(_ o: inout Field) {
        for i in 0..<16 {
            o[i] += 1 << 16
            let c = o[i] >> 16
            if i < 15 { o[i + 1] += c - 1 } else { o[0] += 38 * (c - 1) }
            o[i] -= c << 16
        }
    }

    static func add(_ a: Field, _ b: Field) -> Field { (0..<16).map { a[$0] + b[$0] } }
    static func sub(_ a: Field, _ b: Field) -> Field { (0..<16).map { a[$0] - b[$0] } }

    static func mul(_ a: Field, _ b: Field) -> Field {
        var t = [Int64](repeating: 0, count: 31)
        a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in
                for i in 0..<16 {
                    for j in 0..<16 { t[i + j] += a[i] * b[j] }
                }
            }
        }
        for i in 0..<15 { t[i] += 38 * t[i + 16] }
        var o = Array(t[0..<16])
        carry(&o)
        carry(&o)
        return o
    }

    static func square(_ a: Field) -> Field { mul(a, a) }

    /// a^(p−2).
    static func invert(_ a: Field) -> Field {
        var c = a
        for bit in stride(from: 253, through: 0, by: -1) {
            c = square(c)
            if bit != 2 && bit != 4 { c = mul(c, a) }
        }
        return c
    }

    /// a^((p−5)/8).
    static func pow2523(_ a: Field) -> Field {
        var c = a
        for bit in stride(from: 250, through: 0, by: -1) {
            c = square(c)
            if bit != 1 { c = mul(c, a) }
        }
        return c
    }

    static func unpack(_ bytes: [UInt8]) -> Field {
        var o = (0..<16).map { Int64(bytes[2 * $0]) + Int64(bytes[2 * $0 + 1]) << 8 }
        o[15] &= 0x7fff
        return o
    }

    /// Canonical little-endian encoding (fully reduced modulo p).
    static func pack(_ n: Field) -> [UInt8] {
        var t = n
        carry(&t); carry(&t); carry(&t)
        var m = zero
        for _ in 0..<2 {
            m[0] = t[0] - 0xffed
            for i in 1..<15 {
                m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1)
                m[i - 1] &= 0xffff
            }
            m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1)
            let borrow = (m[15] >> 16) & 1
            m[14] &= 0xffff
            if borrow == 0 { t = m }
        }
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<16 {
            out[2 * i] = UInt8(t[i] & 0xff)
            out[2 * i + 1] = UInt8((t[i] >> 8) & 0xff)
        }
        return out
    }

    static func isZero(_ a: Field) -> Bool { pack(a).allSatisfy { $0 == 0 } }
    static func isNegative(_ a: Field) -> Bool { pack(a)[0] & 1 == 1 }
}
