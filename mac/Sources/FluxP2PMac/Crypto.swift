import CryptoKit
import Foundation

/// Room key derivation and media encryption, byte-compatible with the Windows client and the Jetson hub.
enum P2PCrypto {
    /// SHA256(tag + ":" + secret), same as DeriveSha256 / deriveBytes on the other sides.
    static func derive(_ tag: String, _ secret: String) -> [UInt8] {
        Array(SHA256.hash(data: Data((tag + ":" + secret).utf8)))
    }

    static func hmacHex(key: [UInt8], _ message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: XChaCha20-Poly1305 (IETF), built from HChaCha20 + CryptoKit ChaChaPoly

    @inline(__always) private static func rotl(_ v: UInt32, _ n: UInt32) -> UInt32 { (v << n) | (v >> (32 - n)) }

    @inline(__always) private static func le32(_ b: UnsafePointer<UInt8>, _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    private static func hchacha20(key: [UInt8], nonce16: UnsafePointer<UInt8>) -> [UInt8] {
        var s0: UInt32 = 0x6170_7865, s1: UInt32 = 0x3320_646E, s2: UInt32 = 0x7962_2D32, s3: UInt32 = 0x6B20_6574
        var s4: UInt32 = 0, s5: UInt32 = 0, s6: UInt32 = 0, s7: UInt32 = 0, s8: UInt32 = 0, s9: UInt32 = 0, s10: UInt32 = 0, s11: UInt32 = 0
        key.withUnsafeBufferPointer { k in
            let p = k.baseAddress!
            s4 = le32(p, 0); s5 = le32(p, 4); s6 = le32(p, 8); s7 = le32(p, 12)
            s8 = le32(p, 16); s9 = le32(p, 20); s10 = le32(p, 24); s11 = le32(p, 28)
        }
        var s12 = le32(nonce16, 0), s13 = le32(nonce16, 4), s14 = le32(nonce16, 8), s15 = le32(nonce16, 12)

        @inline(__always) func qr(_ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32) {
            a &+= b; d ^= a; d = rotl(d, 16)
            c &+= d; b ^= c; b = rotl(b, 12)
            a &+= b; d ^= a; d = rotl(d, 8)
            c &+= d; b ^= c; b = rotl(b, 7)
        }
        for _ in 0..<10 {
            qr(&s0, &s4, &s8, &s12); qr(&s1, &s5, &s9, &s13); qr(&s2, &s6, &s10, &s14); qr(&s3, &s7, &s11, &s15)
            qr(&s0, &s5, &s10, &s15); qr(&s1, &s6, &s11, &s12); qr(&s2, &s7, &s8, &s13); qr(&s3, &s4, &s9, &s14)
        }
        var out = [UInt8](repeating: 0, count: 32)
        for (i, w) in [s0, s1, s2, s3, s12, s13, s14, s15].enumerated() {
            out[i * 4] = UInt8(truncatingIfNeeded: w)
            out[i * 4 + 1] = UInt8(truncatingIfNeeded: w >> 8)
            out[i * 4 + 2] = UInt8(truncatingIfNeeded: w >> 16)
            out[i * 4 + 3] = UInt8(truncatingIfNeeded: w >> 24)
        }
        return out
    }

    private static func split(key: [UInt8], nonce24: [UInt8]) -> (SymmetricKey, ChaChaPoly.Nonce)? {
        let sub = nonce24.withUnsafeBufferPointer { hchacha20(key: key, nonce16: $0.baseAddress!) }
        var n12 = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { n12[4 + i] = nonce24[16 + i] }
        guard let nonce = try? ChaChaPoly.Nonce(data: n12) else { return nil }
        return (SymmetricKey(data: sub), nonce)
    }

    /// Returns ciphertext || tag(16).
    static func seal(key: [UInt8], nonce24: [UInt8], plain: Data, aad: Data) -> Data? {
        guard let kn = split(key: key, nonce24: nonce24),
              let box = try? ChaChaPoly.seal(plain, using: kn.0, nonce: kn.1, authenticating: aad) else { return nil }
        return box.ciphertext + box.tag
    }

    /// `cipherAndTag` = ciphertext || tag(16).
    static func open(key: [UInt8], nonce24: [UInt8], cipherAndTag: Data, aad: Data) -> Data? {
        guard cipherAndTag.count >= 16, let kn = split(key: key, nonce24: nonce24) else { return nil }
        let ct = cipherAndTag.prefix(cipherAndTag.count - 16)
        let tag = cipherAndTag.suffix(16)
        guard let box = try? ChaChaPoly.SealedBox(nonce: kn.1, ciphertext: ct, tag: tag) else { return nil }
        return try? ChaChaPoly.open(box, using: kn.0, authenticating: aad)
    }
}
