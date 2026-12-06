import Darwin
import Foundation

/// One UDP socket to the Jetson media router (:37401): IP discovery, keepalive, encrypted RTP in/out.
/// Wire format matches native/src/VoiceTransport.cpp (xchacha20_poly1305 rtpsize style):
/// 12-byte RTP header in clear (AAD) | ciphertext+tag | 4-byte little-endian nonce counter.
final class MediaSocket {
    struct RtpPacket {
        let payloadType: UInt8
        let marker: Bool
        let seq: UInt16
        let timestamp: UInt32
        let ssrc: UInt32
        let payload: Data
    }

    private var fd: Int32 = -1
    private var remote = sockaddr_in()
    private let key: [UInt8]
    let ssrc: UInt32
    private var nonceCounter: UInt32 = 1
    private let txLock = NSLock()
    private var thread: Thread?
    private var running = false
    private(set) var discovered = false
    private(set) var lastRxTick: TimeInterval = 0
    var onRtp: ((RtpPacket) -> Void)?

    init?(host: String, port: Int, ssrc: UInt32, key: [UInt8]) {
        self.key = key
        self.ssrc = ssrc
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var big: Int32 = 4 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = in_port_t(UInt16(port).bigEndian)
        let ip = inet_pton(AF_INET, host, &remote.sin_addr) == 1 ? host : (MediaSocket.resolveIPv4(host) ?? "")
        if ip.isEmpty || inet_pton(AF_INET, ip, &remote.sin_addr) != 1 {
            close(fd)
            return nil
        }
    }

    static func resolveIPv4(_ host: String) -> String? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_DGRAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let r = res else { return nil }
        defer { freeaddrinfo(res) }
        var addr = r.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buf = [CChar](repeating: 0, count: 64)
        inet_ntop(AF_INET, &addr, &buf, 64)
        return String(cString: buf)
    }

    func start() {
        running = true
        let t = Thread { [weak self] in self?.rxLoop() }
        t.qualityOfService = .userInteractive
        t.name = "fluxp2p.media.rx"
        thread = t
        t.start()
        sendDiscovery()
    }

    func stop() {
        running = false
        if fd >= 0 { close(fd); fd = -1 }
    }

    deinit { stop() }

    private func rawSend(_ bytes: UnsafeRawPointer, _ len: Int) {
        guard fd >= 0 else { return }
        withUnsafePointer(to: &remote) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = sendto(fd, bytes, len, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// 74-byte IP discovery (0x0001, len 70, ssrc): binds this socket's NAT mapping to our SSRC on the hub.
    func sendDiscovery() {
        var pkt = [UInt8](repeating: 0, count: 74)
        pkt[0] = 0x00; pkt[1] = 0x01; pkt[2] = 0x00; pkt[3] = 70
        pkt[4] = UInt8(ssrc >> 24); pkt[5] = UInt8((ssrc >> 16) & 0xFF); pkt[6] = UInt8((ssrc >> 8) & 0xFF); pkt[7] = UInt8(ssrc & 0xFF)
        pkt.withUnsafeBytes { rawSend($0.baseAddress!, 74) }
    }

    func sendRtp(payloadType: UInt8, seq: UInt16, timestamp: UInt32, marker: Bool, payload: Data) {
        var hdr = [UInt8](repeating: 0, count: 12)
        hdr[0] = 0x80
        hdr[1] = (marker ? 0x80 : 0) | (payloadType & 0x7F)
        hdr[2] = UInt8(seq >> 8); hdr[3] = UInt8(seq & 0xFF)
        hdr[4] = UInt8(timestamp >> 24); hdr[5] = UInt8((timestamp >> 16) & 0xFF); hdr[6] = UInt8((timestamp >> 8) & 0xFF); hdr[7] = UInt8(timestamp & 0xFF)
        hdr[8] = UInt8(ssrc >> 24); hdr[9] = UInt8((ssrc >> 16) & 0xFF); hdr[10] = UInt8((ssrc >> 8) & 0xFF); hdr[11] = UInt8(ssrc & 0xFF)
        txLock.lock()
        let ctr = nonceCounter
        nonceCounter &+= 1
        txLock.unlock()
        var nonce = [UInt8](repeating: 0, count: 24)
        nonce[0] = UInt8(ctr & 0xFF); nonce[1] = UInt8((ctr >> 8) & 0xFF); nonce[2] = UInt8((ctr >> 16) & 0xFF); nonce[3] = UInt8(ctr >> 24)
        let aad = Data(hdr)
        guard let sealed = P2PCrypto.seal(key: key, nonce24: nonce, plain: payload, aad: aad) else { return }
        var pkt = Data(capacity: 12 + sealed.count + 4)
        pkt.append(aad)
        pkt.append(sealed)
        pkt.append(contentsOf: nonce[0..<4])
        pkt.withUnsafeBytes { rawSend($0.baseAddress!, pkt.count) }
    }

    private func rxLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        var lastDiscovery = Date().timeIntervalSince1970
        while running && fd >= 0 {
            let now = Date().timeIntervalSince1970
            // Re-announce until the hub answers, then keep the NAT mapping warm.
            if now - lastDiscovery > (discovered ? 10 : 1) {
                lastDiscovery = now
                sendDiscovery()
            }
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { continue }
            lastRxTick = now
            if n >= 74 && buf[0] == 0x00 && buf[1] == 0x02 { discovered = true; continue }
            if n < 28 || (buf[0] & 0xC0) != 0x80 { continue }
            let ptFull = buf[1]
            if ptFull >= 200 && ptFull <= 207 { continue } // RTCP: not needed by this client
            let cc = Int(buf[0] & 0x0F)
            let hasExt = (buf[0] & 0x10) != 0
            let hasPad = (buf[0] & 0x20) != 0
            var hdrLen = 12 + cc * 4
            var extWords = 0
            if hasExt && n > hdrLen + 4 {
                extWords = Int(buf[hdrLen + 2]) << 8 | Int(buf[hdrLen + 3])
                hdrLen += 4
            }
            if n <= hdrLen + 20 { continue }
            let nonce = [UInt8](buf[(n - 4)..<n]) + [UInt8](repeating: 0, count: 20)
            let aad = Data(buf[0..<hdrLen])
            let cipher = Data(buf[hdrLen..<(n - 4)])
            guard var plain = P2PCrypto.open(key: key, nonce24: nonce, cipherAndTag: cipher, aad: aad) else { continue }
            if hasPad, let last = plain.last, Int(last) > 0, Int(last) <= plain.count { plain.removeLast(Int(last)) }
            let off = hasExt ? extWords * 4 : 0
            if off >= plain.count { continue }
            let payload = off > 0 ? plain.subdata(in: (plain.startIndex + off)..<plain.endIndex) : plain
            let seq = UInt16(buf[2]) << 8 | UInt16(buf[3])
            let ts = UInt32(buf[4]) << 24 | UInt32(buf[5]) << 16 | UInt32(buf[6]) << 8 | UInt32(buf[7])
            let ssrc = UInt32(buf[8]) << 24 | UInt32(buf[9]) << 16 | UInt32(buf[10]) << 8 | UInt32(buf[11])
            onRtp?(RtpPacket(payloadType: ptFull & 0x7F, marker: (ptFull & 0x80) != 0, seq: seq, timestamp: ts, ssrc: ssrc, payload: payload))
        }
    }
}
