import CryptoKit
import Foundation

/// `FluxCordP2P --selftest`: run in CI to check crypto and Opus without a GUI.
enum SelfTest {
    static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    static func run() -> Bool {
        var ok = true
        // draft-irtf-cfrg-xchacha-03, A.3.1 (AEAD_XChaCha20_Poly1305)
        let pt = Data("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let aad = Data(hex("50515253c0c1c2c3c4c5c6c7"))
        let key = hex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
        let iv = hex("404142434445464748494a4b4c4d4e4f5051525354555657")
        if let ct = P2PCrypto.seal(key: key, nonce24: iv, plain: pt, aad: aad) {
            let tag = ct.suffix(16).map { String(format: "%02x", $0) }.joined()
            let head = ct.prefix(8).map { String(format: "%02x", $0) }.joined()
            let good = tag == "c0875924c1c7987947deafd8780acf49" && head == "bd6d179d3e83d43b"
            print("xchacha20poly1305 vector: \(good ? "ok" : "FAIL") tag=\(tag) head=\(head)")
            ok = ok && good
            let back = P2PCrypto.open(key: key, nonce24: iv, cipherAndTag: ct, aad: aad)
            print("xchacha open: \(back == pt ? "ok" : "FAIL")")
            ok = ok && back == pt
        } else { print("seal FAIL"); ok = false }

        let k = P2PCrypto.derive("fluxp2p-aead-v1", "test")
        print("derive len \(k.count), hmac \(P2PCrypto.hmacHex(key: k, "fluxp2p-auth-v1").prefix(16))")

        // Rendezvous: AES-GCM layout nonce12|ct|tag16 (vector from Python cryptography, same as Go hub),
        // MQTT framing split across WebSocket frames, topic derivation.
        let topic = MqttLink.topic(secret: "test")
        print("rendezvous topic \(topic == "5a1fe22c0e41b49c84b0f9b0" ? "ok" : "FAIL") \(topic)")
        ok = ok && topic == "5a1fe22c0e41b49c84b0f9b0"
        let combined = Data(hex("000102030405060708090a0bb73e3f0fe35c6f2ffdc1d663b2acc4b17eaa1be95a8fa9795cdfce93b94428a715d0d78040bb"))
        var body = MqttLink.str("fluxp2p/t/s2c/c")
        body.append(combined)
        let pub = MqttLink.packet(0x30, body)
        var stream = Data([0xD0, 0x00]) + pub.prefix(7)
        var got = MqttLink.takePublishPayloads(&stream)
        stream.append(pub.dropFirst(7))
        got += MqttLink.takePublishPayloads(&stream)
        var plainOk = false
        if got.count == 1, let box = try? AES.GCM.SealedBox(combined: got[0]),
           let plain = try? AES.GCM.open(box, using: SymmetricKey(data: k)) {
            plainOk = String(data: plain, encoding: .utf8) == "{\"op\":\"welcome\",\"n\":1}"
        }
        print("rendezvous mqtt+aesgcm: \(plainOk && stream.isEmpty ? "ok" : "FAIL") payloads=\(got.count)")
        ok = ok && plainOk && stream.isEmpty
        if let sealed = try? AES.GCM.seal(Data("x".utf8), using: SymmetricKey(data: k)), let c = sealed.combined {
            print("aesgcm combined len \(c.count == 12 + 1 + 16 ? "ok" : "FAIL")")
            ok = ok && c.count == 29
        }

        if let enc = OpusEncoderBox(), let dec = OpusDecoderBox() {
            var pcm = [Float](repeating: 0, count: kFrame * 2)
            for i in 0..<kFrame { let v = Float(sin(Double(i) * 2 * .pi * 440 / 48000) * 0.3); pcm[i * 2] = v; pcm[i * 2 + 1] = v }
            var outCount = 0
            for _ in 0..<5 { if let p = enc.encode(pcm) { outCount = dec.decode(p).count } }
            print("opus roundtrip samples \(outCount) \(outCount == kFrame * 2 ? "ok" : "FAIL")")
            ok = ok && outCount == kFrame * 2
        } else { print("opus create FAIL"); ok = false }
        return ok
    }
}
