import CryptoKit
import Darwin
import Foundation
import Security

/// Encrypted rendezvous with the Jetson hub through a public MQTT broker (MQTT 3.1.1 over wss).
/// Used when the hub's TCP port cannot be reached (CGNAT, no port forward). Wire format matches
/// DiscordClient.cs (Windows) and runRendezvousBridge (server/main.go):
/// client publishes AES-256-GCM(nonce12|ct|tag16) JSON {"cid","kind":"punch"|"rpc",...} to
/// fluxp2p/<topic>/c2s and listens on fluxp2p/<topic>/s2c/<cid>.
@MainActor
final class MqttLink {
    static let brokers = ["wss://broker.emqx.io:8084/mqtt", "wss://broker.hivemq.com:8884/mqtt", "wss://test.mosquitto.org:8081/mqtt"]

    let cid: String
    private let topic: String
    private let key: SymmetricKey
    private let task: URLSessionWebSocketTask
    private var buf = Data()
    private var pingTimer: Timer?
    private var closed = false
    var onJSON: ((JSON) -> Void)?
    var onClose: (() -> Void)?

    init(session: URLSession, url: URL, topic: String, aeadKey: [UInt8]) {
        var r = [UInt8](repeating: 0, count: 5)
        _ = SecRandomCopyBytes(kSecRandomDefault, 5, &r)
        cid = "fp_" + r.map { String(format: "%02x", $0) }.joined()
        self.topic = topic
        key = SymmetricKey(data: aeadKey)
        task = session.webSocketTask(with: url, protocols: ["mqtt"])
        task.maximumMessageSize = 64 * 1024 * 1024
    }

    static func topic(secret: String) -> String {
        P2PCrypto.derive("fluxp2p-topic-v1", secret).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func start() {
        task.resume()
        var body = Data()
        body.append(Self.str("MQTT"))
        body.append(contentsOf: [4, 0x02, 0, 30]) // 3.1.1, clean session, keepalive 30 s
        body.append(Self.str(cid))
        sendPacket(0x10, body)
        var sub = Data([0, 1])
        sub.append(Self.str("fluxp2p/\(topic)/s2c/\(cid)"))
        sub.append(0)
        sendPacket(0x82, sub)
        receive()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sendRawFrame(Data([0xC0, 0x00])) }
        }
    }

    func close() {
        closed = true
        pingTimer?.invalidate(); pingTimer = nil
        task.cancel(with: .goingAway, reason: nil)
    }

    /// Sends an RPC to the hub (same JSON the direct WebSocket carries).
    func sendRpc(_ j: JSON) { publish(["cid": cid, "kind": "rpc", "rpc": j]) }

    func sendPunch(ip: String, port: Int) {
        publish(["cid": cid, "kind": "punch", "stun_ip": ip, "ports": [port]])
    }

    private func publish(_ env: JSON) {
        guard let plain = try? JSONSerialization.data(withJSONObject: env),
              let sealed = try? AES.GCM.seal(plain, using: key), let enc = sealed.combined else { return }
        var body = Self.str("fluxp2p/\(topic)/c2s")
        body.append(enc)
        sendPacket(0x30, body)
    }

    private func sendPacket(_ type: UInt8, _ body: Data) { sendRawFrame(Self.packet(type, body)) }

    private func sendRawFrame(_ d: Data) {
        guard !closed else { return }
        task.send(.data(d)) { _ in }
    }

    nonisolated static func str(_ s: String) -> Data {
        let u = Data(s.utf8)
        var d = Data([UInt8(u.count >> 8), UInt8(u.count & 0xFF)])
        d.append(u)
        return d
    }

    private func receive() {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                switch result {
                case .failure:
                    self.closed = true
                    self.pingTimer?.invalidate()
                    self.onClose?()
                case .success(let msg):
                    if case .data(let d) = msg { self.buf.append(d) }
                    self.drain()
                    self.receive()
                }
            }
        }
    }

    private func drain() {
        for payload in Self.takePublishPayloads(&buf) {
            guard let box = try? AES.GCM.SealedBox(combined: payload),
                  let plain = try? AES.GCM.open(box, using: key),
                  let j = (try? JSONSerialization.jsonObject(with: plain)) as? JSON else { continue }
            onJSON?(j)
        }
    }

    /// Splits complete MQTT packets off the front of the stream and returns the PUBLISH payloads.
    /// Partial packets stay in buf; acks and PINGRESP are dropped.
    nonisolated static func takePublishPayloads(_ buf: inout Data) -> [Data] {
        var out: [Data] = []
        while buf.count >= 2 {
            let b = [UInt8](buf.prefix(5))
            var mult = 1, rem = 0, pos = 1, complete = false
            while pos < b.count && pos <= 4 {
                let c = b[pos]
                rem += Int(c & 0x7F) * mult
                mult *= 128
                pos += 1
                if c & 0x80 == 0 { complete = true; break }
            }
            guard complete, buf.count >= pos + rem else { break }
            let bytes = [UInt8](buf.prefix(pos + rem))
            buf = Data(buf.dropFirst(pos + rem))
            let hdr = bytes[0]
            guard hdr >> 4 == 3 else { continue }
            var off = pos
            guard off + 2 <= bytes.count else { continue }
            let tlen = Int(bytes[off]) << 8 | Int(bytes[off + 1])
            off += 2 + tlen
            if (hdr >> 1) & 0x03 > 0 { off += 2 }
            if off < bytes.count { out.append(Data(bytes[off...])) }
        }
        return out
    }

    /// A complete MQTT packet: fixed header byte, remaining length, body.
    nonisolated static func packet(_ type: UInt8, _ body: Data) -> Data {
        var p = Data([type])
        var n = body.count
        repeat {
            var c = UInt8(n % 128)
            n /= 128
            if n > 0 { c |= 0x80 }
            p.append(c)
        } while n > 0
        p.append(body)
        return p
    }
}

enum Stun {
    /// Public IPv4:port of a fresh UDP socket as seen by a STUN server, or nil.
    static func query() -> (String, Int)? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        for (host, port) in [("stun.cloudflare.com", 3478), ("stun.l.google.com", 19302)] {
            guard let ip = MediaSocket.resolveIPv4(host) else { continue }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            inet_pton(AF_INET, ip, &addr.sin_addr)
            var req = [UInt8](repeating: 0, count: 20)
            req[1] = 1
            req[4] = 0x21; req[5] = 0x12; req[6] = 0xA4; req[7] = 0x42
            var tid = [UInt8](repeating: 0, count: 12)
            _ = SecRandomCopyBytes(kSecRandomDefault, 12, &tid)
            req.replaceSubrange(8..<20, with: tid)
            let sent = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, req, req.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard sent == req.count else { continue }
            var resp = [UInt8](repeating: 0, count: 512)
            let n = recv(fd, &resp, resp.count, 0)
            guard n >= 20, resp[0] == 1, resp[1] == 1 else { continue }
            var p = 20
            while p + 4 <= n {
                let at = Int(resp[p]) << 8 | Int(resp[p + 1])
                let al = Int(resp[p + 2]) << 8 | Int(resp[p + 3])
                if p + 4 + al > n { break }
                if at == 0x0020 && al >= 8 {
                    let xport = (Int(resp[p + 6]) << 8 | Int(resp[p + 7])) ^ 0x2112
                    let ipb = [resp[p + 8] ^ 0x21, resp[p + 9] ^ 0x12, resp[p + 10] ^ 0xA4, resp[p + 11] ^ 0x42]
                    return (ipb.map(String.init).joined(separator: "."), xport)
                }
                p += 4 + ((al + 3) & ~3)
            }
        }
        return nil
    }
}
