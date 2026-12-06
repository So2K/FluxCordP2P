import AVFoundation
import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Voice: one UDP socket with our voice SSRC, Opus in/out, mixed playback.
final class VoiceSession {
    let sock: MediaSocket
    private let enc: OpusEncoderBox?
    private var decoders: [UInt32: OpusDecoderBox] = [:]
    private var lastSeq: [UInt32: UInt16] = [:]
    private let mixer: AudioMixer
    private var seq = UInt16.random(in: 0...UInt16.max)
    private var ts = UInt32.random(in: 0...UInt32.max)
    private var hold = 0
    private var speaking = false
    var muted = false
    var threshold: Float = 0.02
    var onSpeaking: ((Bool) -> Void)?
    var onLevel: ((Float) -> Void)?

    init?(host: String, port: Int, ssrc: UInt32, key: [UInt8], mixer: AudioMixer) {
        guard let s = MediaSocket(host: host, port: port, ssrc: ssrc, key: key) else { return nil }
        sock = s
        enc = OpusEncoderBox()
        self.mixer = mixer
        sock.onRtp = { [weak self] p in self?.receive(p) }
        sock.start()
    }

    func stop() {
        sock.stop()
        mixer.removeAll(prefix: "v")
    }

    private func receive(_ p: MediaSocket.RtpPacket) {
        guard p.payloadType == 120 else { return }
        let dec: OpusDecoderBox
        if let d = decoders[p.ssrc] { dec = d } else {
            guard let d = OpusDecoderBox() else { return }
            decoders[p.ssrc] = d
            dec = d
        }
        if let prev = lastSeq[p.ssrc] {
            let gap = Int(p.seq &- prev)
            if gap > 0x8000 { return } // late / duplicate
            if gap > 1 && gap < 4 { for _ in 0..<(gap - 1) { mixer.push("v\(p.ssrc)", dec.conceal()) } }
        }
        lastSeq[p.ssrc] = p.seq
        mixer.push("v\(p.ssrc)", dec.decode(p.payload))
    }

    /// Called from the capture thread with every 20 ms frame.
    func capture(_ pcm: [Float], peak: Float) {
        onLevel?(peak)
        if muted {
            setSpeaking(false)
            hold = 0
            return
        }
        if peak >= threshold { hold = 15 } else if hold > 0 { hold -= 1 }
        // Keep sending a short tail after speech so Opus fades out cleanly.
        guard hold > 0 else { setSpeaking(false); return }
        setSpeaking(true)
        guard let enc, let pkt = enc.encode(pcm) else { return }
        sock.sendRtp(payloadType: 120, seq: seq, timestamp: ts, marker: false, payload: pkt)
        seq &+= 1
        ts &+= UInt32(kFrame)
    }

    private func setSpeaking(_ v: Bool) {
        if v != speaking { speaking = v; onSpeaking?(v) }
    }
}

@MainActor
final class Hub: ObservableObject {
    enum Phase: Equatable { case login, connecting(String), online, failed(String) }

    @Published var phase: Phase = .login
    @Published var serverName = "FluxCord P2P"
    @Published var channels: [ChannelItem] = []
    @Published var messages: [String: [MessageItem]] = [:]
    @Published var hasMore: [String: Bool] = [:]
    @Published var peers: [PeerItem] = []
    @Published var selectedChannel: String?
    @Published var typing: [String: [String: Date]] = [:] // channel -> author -> last seen
    @Published var unread: Set<String> = []
    @Published var voiceChannel: String?
    @Published var muted = false
    @Published var deafened = false
    @Published var micLevel: Float = 0
    @Published var watching: String?
    @Published var userVolumes: [String: Double] = LoginSettings.userVolumes
    @Published var micThreshold: Double = LoginSettings.micThreshold

    let userId = LoginSettings.userId
    private(set) var nickname = ""
    private var secret = ""
    private var aeadKey: [UInt8] = []
    private(set) var mediaKey: [UInt8] = []
    private var hosts: [String] = []
    private(set) var host = "" // host:port that answered
    private var task: URLSessionWebSocketTask?
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    private var pingTimer: Timer?
    private var reconnectWork: DispatchWorkItem?
    private var generation = 0
    private var voiceSsrc: UInt32 = 0
    private var welcomeMediaHost = ""
    private var welcomeMediaPort = 0

    let audio = AudioIO()
    private var voice: VoiceSession?
    let stream = StreamWatcher()

    init() {
        stream.onNeedKeyframe = { [weak self] uid in
            Task { @MainActor in self?.send(["op": "request_keyframe", "streamer_user_id": uid]) }
        }
    }

    var me: PeerItem? { peers.first { $0.id == userId } }

    // MARK: connection

    func connect(invite: String, nick: String) {
        let parsed = LoginSettings.parse(invite)
        let n = (parsed.nick ?? nick).trimmingCharacters(in: .whitespaces)
        guard !parsed.secret.isEmpty else { phase = .failed("Вставь ссылку-приглашение fluxp2p://..."); return }
        guard !n.isEmpty else { phase = .failed("Введи ник"); return }
        LoginSettings.invite = invite
        LoginSettings.nickname = n
        nickname = n
        secret = parsed.secret
        aeadKey = P2PCrypto.derive("fluxp2p-aead-v1", secret)
        mediaKey = P2PCrypto.derive("fluxp2p-rtp-v1", secret)
        var list: [String] = []
        if let h = parsed.host { list.append(h.contains(":") ? h : h + ":37400") }
        for h in (UserDefaults.standard.stringArray(forKey: "learnedHosts") ?? []) where !list.contains(h) { list.append(h) }
        hosts = list
        guard !hosts.isEmpty else { phase = .failed("В ссылке нет адреса сервера"); return }
        generation += 1
        tryHost(0, gen: generation)
    }

    func logout() {
        leaveVoice()
        generation += 1
        disconnectSocket()
        phase = .login
    }

    private func disconnectSocket() {
        pingTimer?.invalidate(); pingTimer = nil
        reconnectWork?.cancel(); reconnectWork = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func tryHost(_ idx: Int, gen: Int) {
        guard gen == generation else { return }
        if idx >= hosts.count {
            phase = .failed("Сервер не отвечает (\(hosts.joined(separator: ", ")))")
            scheduleReconnect(gen: gen)
            return
        }
        let h = hosts[idx]
        phase = .connecting(h)
        disconnectSocket()
        guard let url = URL(string: "ws://\(h)/ws") else { tryHost(idx + 1, gen: gen); return }
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 64 * 1024 * 1024
        task = t
        t.resume()
        host = h
        let proof = P2PCrypto.hmacHex(key: aeadKey, "fluxp2p-auth-v1")
        let palette: [UInt32] = [0xFF7BD88F, 0xFF60A5FA, 0xFFF472B6, 0xFFFBBF24, 0xFFA78BFA, 0xFF34D399]
        var hash: UInt32 = 2166136261
        for c in userId.utf16 { hash = (hash ^ UInt32(c)) &* 16777619 }
        var auth: JSON = [
            "op": "auth", "proof": proof, "user_id": userId, "username": nickname, "display_name": nickname,
            "lan_ip": "", "status": "online", "color": palette[Int(hash % UInt32(palette.count))],
        ]
        if !LoginSettings.avatar.isEmpty { auth["avatar"] = LoginSettings.avatar }
        sendRaw(auth, on: t)
        let gotFirst = Flag()
        // If nothing arrives quickly, try the next host.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, gen == self.generation, !gotFirst.v, self.task === t else { return }
            self.tryHost(idx + 1, gen: gen)
        }
        receive(t, gen: gen) { first in
            if first { gotFirst.v = true }
        } onFail: { [weak self] in
            guard let self, gen == self.generation, self.task === t else { return }
            if !gotFirst.v { self.tryHost(idx + 1, gen: gen) } else { self.connectionLost(gen: gen) }
        }
    }

    private func receive(_ t: URLSessionWebSocketTask, gen: Int, onMessage: @escaping (Bool) -> Void, onFail: @escaping () -> Void) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure:
                    onFail()
                case .success(let msg):
                    var data: Data?
                    switch msg {
                    case .string(let s): data = s.data(using: .utf8)
                    case .data(let d): data = d
                    @unknown default: break
                    }
                    onMessage(true)
                    if let data, let j = (try? JSONSerialization.jsonObject(with: data)) as? JSON { self.handle(j) }
                    self.receive(t, gen: gen, onMessage: onMessage, onFail: onFail)
                }
            }
        }
    }

    private func connectionLost(gen: Int) {
        phase = .connecting("переподключение…")
        scheduleReconnect(gen: gen)
    }

    private func scheduleReconnect(gen: Int) {
        reconnectWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation else { return }
            self.generation += 1
            self.tryHost(0, gen: self.generation)
        }
        reconnectWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func sendRaw(_ j: JSON, on t: URLSessionWebSocketTask) {
        guard let d = try? JSONSerialization.data(withJSONObject: j), let s = String(data: d, encoding: .utf8) else { return }
        t.send(.string(s)) { _ in }
    }

    func send(_ j: JSON) {
        guard let t = task else { return }
        sendRaw(j, on: t)
    }

    // MARK: inbound

    private func handle(_ j: JSON) {
        switch j.s("op") {
        case "welcome": onWelcome(j)
        case "auth_err", "auth_error":
            generation += 1
            disconnectSocket()
            phase = .failed("Неверная ссылка-приглашение (ключ комнаты)")
        case "peers": applyPeers(j.arr("peers"))
        case "channels":
            channels = j.arr("channels").map(ChannelItem.init)
        case "msg_create":
            if let m = j.obj("message").map(MessageItem.init) {
                var list = messages[m.channelId] ?? []
                if !list.contains(where: { $0.id == m.id }) { list.append(m) }
                messages[m.channelId] = list
                typing[m.channelId]?[m.authorName] = nil
                if m.channelId != selectedChannel || !NSApp.isActive {
                    if m.channelId != selectedChannel { unread.insert(m.channelId) }
                    if m.authorId != userId { notify(m) }
                }
            }
        case "msg_update":
            if let m = j.obj("message").map(MessageItem.init), var list = messages[m.channelId],
               let i = list.firstIndex(where: { $0.id == m.id }) {
                list[i] = m
                messages[m.channelId] = list
            }
        case "msg_delete":
            let cid = j.s("channel_id"), mid = j.s("message_id")
            messages[cid]?.removeAll { $0.id == mid }
        case "history_page":
            let cid = j.s("channel_id")
            let page = j.arr("messages").map(MessageItem.init)
            let existing = Set((messages[cid] ?? []).map(\.id))
            messages[cid] = page.filter { !existing.contains($0.id) } + (messages[cid] ?? [])
            hasMore[cid] = j.b("has_more")
        case "typing":
            let cid = j.s("channel_id")
            if j.s("user_id") != userId { typing[cid, default: [:]][j.s("author_name")] = Date() }
        case "speaking":
            let uid = j.s("user_id")
            if let i = peers.firstIndex(where: { $0.id == uid }) { peers[i].speaking = j.b("speaking") }
        case "voice_ready":
            startVoiceMedia(host: j.s("media_host"), port: j.i("media_port"), ssrc: j.u32("ssrc"))
        case "watch_ready":
            var h = j.s("media_host")
            if h.isEmpty { h = welcomeMediaHost }
            if h.isEmpty { h = hostOnly(host) }
            stream.start(host: h, port: j.i("media_port") > 0 ? j.i("media_port") : welcomeMediaPort,
                         localSsrc: j.u32("local_ssrc"), videoSsrc: j.u32("video_ssrc"), audioSsrc: j.u32("audio_ssrc"),
                         streamer: j.s("streamer_user_id"), key: mediaKey, mixer: audio.mixer)
            ensureAudio()
        case "stream_stopped":
            if j.s("streamer_user_id") == watching { stopWatching() }
        default: break
        }
    }

    private func onWelcome(_ j: JSON) {
        phase = .online
        serverName = j.s("server_name").isEmpty ? "FluxCord P2P" : j.s("server_name")
        if let k = Data(base64Encoded: j.s("media_key_b64")), k.count == 32 { mediaKey = Array(k) }
        voiceSsrc = j.u32("voice_ssrc")
        welcomeMediaHost = j.s("media_host")
        welcomeMediaPort = j.i("media_port")
        channels = j.arr("channels").map(ChannelItem.init)
        var msgs: [String: [MessageItem]] = [:]
        if let m = j["messages"] as? [String: Any] {
            for (cid, v) in m { msgs[cid] = ((v as? [Any]) ?? []).compactMap { ($0 as? JSON).map(MessageItem.init) } }
        }
        messages = msgs
        for (cid, list) in msgs { hasMore[cid] = list.count >= 80 }
        applyPeers(j.arr("peers"))
        if selectedChannel == nil || !channels.contains(where: { $0.id == selectedChannel }) {
            selectedChannel = sortedChannels().first { $0.type == 0 }?.id
        }
        // Remember LAN and external addresses so the next start works on either side of the router.
        var learned = UserDefaults.standard.stringArray(forKey: "learnedHosts") ?? []
        let port = j.i("http_port") > 0 ? j.i("http_port") : 37400
        for ip in [j.s("jetson_lan_ip"), j.s("jetson_ext_ip")] where !ip.isEmpty {
            let hp = "\(ip):\(port)"
            if !learned.contains(hp) { learned.append(hp) }
        }
        UserDefaults.standard.set(Array(learned.suffix(6)), forKey: "learnedHosts")

        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.send(["op": "ping", "t": Int(Date().timeIntervalSince1970 * 1000)]) }
        }
        // Rejoin voice after a reconnect.
        if let vc = voiceChannel {
            voice?.stop(); voice = nil
            send(["op": "voice_state", "channel_id": vc, "self_mute": muted, "self_deaf": deafened])
        }
        if let w = watching { send(["op": "watch_start", "slot": 0, "streamer_user_id": w]) }
    }

    private func applyPeers(_ list: [JSON]) {
        peers = list.map(PeerItem.init).filter { !$0.id.isEmpty }
        for p in peers where p.voiceSsrc != 0 {
            audio.mixer.setGain("v\(p.voiceSsrc)", Float(userVolumes[p.id] ?? 1))
        }
        if let w = watching, !(peers.first { $0.id == w }?.selfStream ?? false) { stopWatching() }
    }

    private func notify(_ m: MessageItem) {
        let c = UNMutableNotificationContent()
        c.title = m.authorName
        c.body = m.content.isEmpty ? (m.attachments.first?.filename ?? "") : m.content
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: m.id, content: c, trigger: nil))
    }

    func hostOnly(_ hp: String) -> String {
        if let i = hp.lastIndex(of: ":") { return String(hp[..<i]) }
        return hp
    }

    // MARK: channels & messages

    func sortedChannels() -> [ChannelItem] {
        channels.sorted { ($0.position, $0.name) < ($1.position, $1.name) }
    }

    func select(_ cid: String) {
        selectedChannel = cid
        unread.remove(cid)
    }

    func sendMessage(_ text: String, replyTo: String?) {
        guard let cid = selectedChannel else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var j: JSON = ["op": "send_msg", "channel_id": cid, "content": t]
        if let r = replyTo { j["reply_to_id"] = r }
        send(j)
    }

    func edit(_ m: MessageItem, _ text: String) {
        send(["op": "edit_msg", "channel_id": m.channelId, "message_id": m.id, "content": text])
    }

    func delete(_ m: MessageItem) { send(["op": "delete_msg", "channel_id": m.channelId, "message_id": m.id]) }
    func pin(_ m: MessageItem) { send(["op": "pin_msg", "channel_id": m.channelId, "message_id": m.id]) }
    func react(_ m: MessageItem, _ emoji: String) {
        send(["op": "react_msg", "channel_id": m.channelId, "message_id": m.id, "emoji": emoji])
    }

    private var lastTypingSent = Date.distantPast
    func userTyping() {
        guard let cid = selectedChannel, Date().timeIntervalSince(lastTypingSent) > 4 else { return }
        lastTypingSent = Date()
        send(["op": "typing", "channel_id": cid])
    }

    func loadOlder(_ cid: String) {
        guard hasMore[cid] ?? false, let first = messages[cid]?.first else { return }
        hasMore[cid] = false // until the page arrives
        send(["op": "load_older", "channel_id": cid, "before_id": first.id, "limit": 50])
    }

    func typingNames(_ cid: String) -> [String] {
        let now = Date()
        return (typing[cid] ?? [:]).filter { now.timeIntervalSince($0.value) < 7 }.map(\.key).sorted()
    }

    /// http://host/files/... for /files paths and fluxp2p:// links.
    func fileURL(_ raw: String) -> URL? {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return URL(string: raw) }
        var path = raw
        if path.lowercased().hasPrefix("fluxp2p://") { path = "/" + path.dropFirst("fluxp2p://".count) }
        if !path.hasPrefix("/") { return nil }
        let enc = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: "http://\(host)\(enc)")
    }

    func upload(_ url: URL) {
        guard let cid = selectedChannel, let data = try? Data(contentsOf: url), data.count <= 30 * 1024 * 1024 else { return }
        let name = url.lastPathComponent
        let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "file.bin"
        guard let u = URL(string: "http://\(host)/upload?name=\(q)") else { return }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue(P2PCrypto.hmacHex(key: aeadKey, "fluxp2p-upload-v1"), forHTTPHeaderField: "X-Room-Auth")
        req.timeoutInterval = 120
        let rep = NSImage(data: data)?.representations.first
        let w = rep?.pixelsWide ?? 0, h = rep?.pixelsHigh ?? 0
        let ctype = UTTypeHelper.mime(for: url)
        session.uploadTask(with: req, from: data) { [weak self] body, _, _ in
            guard let body, let j = (try? JSONSerialization.jsonObject(with: body)) as? JSON, j.b("ok") else { return }
            let path = j.s("path")
            Task { @MainActor in
                self?.send(["op": "send_msg", "channel_id": cid, "content": "",
                            "attachments": [["url": path, "filename": name, "content_type": ctype, "size": data.count, "width": w, "height": h]]])
            }
        }.resume()
    }

    // MARK: voice

    func joinVoice(_ cid: String) {
        if voiceChannel == cid { return }
        voice?.stop(); voice = nil
        voiceChannel = cid
        send(["op": "voice_state", "channel_id": cid, "self_mute": muted, "self_deaf": deafened])
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    func leaveVoice() {
        guard voiceChannel != nil else { return }
        voiceChannel = nil
        audio.captureEnabled = false
        voice?.stop(); voice = nil
        send(["op": "voice_state", "channel_id": "", "self_mute": muted, "self_deaf": deafened])
        stopWatching()
        if watching == nil { audio.stop() }
    }

    func toggleMute() {
        muted.toggle()
        if !muted && deafened { deafened = false; audio.mixer.deafened = false }
        voice?.muted = muted
        pushVoiceState()
    }

    func toggleDeafen() {
        deafened.toggle()
        if deafened { muted = true }
        audio.mixer.deafened = deafened
        voice?.muted = muted
        pushVoiceState()
    }

    private func pushVoiceState() {
        if let vc = voiceChannel { send(["op": "voice_state", "channel_id": vc, "self_mute": muted, "self_deaf": deafened]) }
    }

    func setVolume(_ uid: String, _ v: Double) {
        userVolumes[uid] = v
        LoginSettings.userVolumes = userVolumes
        if let p = peers.first(where: { $0.id == uid }) { audio.mixer.setGain("v\(p.voiceSsrc)", Float(v)) }
    }

    func setMicThreshold(_ v: Double) {
        micThreshold = v
        LoginSettings.micThreshold = v
        voice?.threshold = Float(v)
    }

    private func ensureAudio() {
        if !audio.running { try? audio.start() }
    }

    private func startVoiceMedia(host h: String, port: Int, ssrc: UInt32) {
        guard voiceChannel != nil else { return }
        voice?.stop()
        var mh = h.isEmpty ? welcomeMediaHost : h
        if mh.isEmpty { mh = hostOnly(host) }
        let ss = ssrc != 0 ? ssrc : voiceSsrc
        guard let v = VoiceSession(host: mh, port: port > 0 ? port : welcomeMediaPort, ssrc: ss, key: mediaKey, mixer: audio.mixer) else { return }
        v.muted = muted
        v.threshold = Float(micThreshold)
        v.onSpeaking = { [weak self] s in Task { @MainActor in self?.send(["op": "speaking", "speaking": s]) } }
        var lastLevel = Date.distantPast
        v.onLevel = { [weak self] lvl in
            let now = Date()
            guard now.timeIntervalSince(lastLevel) > 0.1 else { return }
            lastLevel = now
            Task { @MainActor in self?.micLevel = lvl }
        }
        voice = v
        audio.onFrame = { [weak v] pcm, peak in v?.capture(pcm, peak: peak) }
        audio.captureEnabled = true
        if audio.running { audio.stop() }
        try? audio.start()
        audio.mixer.deafened = deafened
    }

    // MARK: streams

    func watch(_ uid: String) {
        if watching == uid { return }
        stopWatching()
        watching = uid
        send(["op": "watch_start", "slot": 0, "streamer_user_id": uid])
    }

    func stopWatching() {
        guard watching != nil else { return }
        watching = nil
        stream.stop()
        audio.mixer.removeAll(prefix: "s")
        send(["op": "watch_stop", "slot": 0])
        if voiceChannel == nil { audio.stop() }
    }
}

final class Flag: @unchecked Sendable { var v = false }

enum UTTypeHelper {
    static func mime(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "txt": return "text/plain"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }
}
