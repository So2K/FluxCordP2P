import Foundation
import SwiftUI

// Loose JSON helpers: the hub is Go with encoding/json, numbers arrive as NSNumber.
typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func s(_ k: String) -> String {
        if let v = self[k] as? String { return v }
        if let v = self[k] as? NSNumber { return v.stringValue }
        return ""
    }
    func i(_ k: String) -> Int { (self[k] as? NSNumber)?.intValue ?? Int(s(k)) ?? 0 }
    func u32(_ k: String) -> UInt32 { UInt32(truncatingIfNeeded: (self[k] as? NSNumber)?.int64Value ?? 0) }
    func b(_ k: String) -> Bool { (self[k] as? Bool) ?? ((self[k] as? NSNumber)?.boolValue ?? false) }
    func arr(_ k: String) -> [JSON] { (self[k] as? [Any])?.compactMap { $0 as? JSON } ?? [] }
    func obj(_ k: String) -> JSON? { self[k] as? JSON }
}

func argbColor(_ v: UInt32, fallback: Color = .white) -> Color {
    if v == 0 { return fallback }
    return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
}

struct ChannelItem: Identifiable, Hashable {
    let id: String
    var name: String
    var topic: String
    var type: Int // 0 text, 2 voice, 4 category
    var position: Int
    var parentId: String

    init(_ j: JSON) {
        id = j.s("id"); name = j.s("name"); topic = j.s("topic")
        type = j.i("type"); position = j.i("position"); parentId = j.s("parent_id")
    }
    var isVoice: Bool { type == 2 }
    var isCategory: Bool { type == 4 }
}

struct AttachmentItem: Hashable {
    let url: String
    let filename: String
    let width: Int
    let height: Int
    let size: Int
    let contentType: String
    init(_ j: JSON) {
        url = j.s("url"); filename = j.s("filename"); width = j.i("width"); height = j.i("height")
        size = j.i("size"); contentType = j.s("content_type")
    }
    var isImage: Bool {
        if contentType.hasPrefix("image/") { return true }
        let l = filename.lowercased()
        return [".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".heic"].contains { l.hasSuffix($0) }
    }
    var isVideo: Bool {
        if contentType.hasPrefix("video/") { return true }
        let l = filename.lowercased()
        return [".mp4", ".mov", ".m4v", ".webm"].contains { l.hasSuffix($0) }
    }
}

struct EmbedItem: Hashable {
    let title: String
    let description: String
    let url: String
    let imageUrl: String
    let color: UInt32
    init(_ j: JSON) {
        title = j.s("title"); description = j.s("description"); url = j.s("url")
        imageUrl = j.s("image_url"); color = j.u32("color")
    }
}

struct ReactionItem: Hashable {
    let emoji: String
    let users: [String]
}

struct MessageItem: Identifiable, Hashable {
    let id: String
    let channelId: String
    let authorId: String
    var authorName: String
    let authorColor: UInt32
    var avatar: String
    var content: String
    let timestamp: String
    let dateLabel: String
    let createdUnix: Int
    var edited: Bool
    var pinned: Bool
    let msgType: Int
    let replyToId: String
    let replyAuthor: String
    let replyText: String
    var attachments: [AttachmentItem]
    var embeds: [EmbedItem]
    var reactions: [ReactionItem]

    init(_ j: JSON) {
        id = j.s("id"); channelId = j.s("channel_id"); authorId = j.s("author_id")
        authorName = j.s("author_name"); authorColor = j.u32("author_color"); avatar = j.s("avatar")
        content = j.s("content"); timestamp = j.s("timestamp"); dateLabel = j.s("date_label")
        createdUnix = j.i("created_unix"); edited = j.b("edited"); pinned = j.b("pinned"); msgType = j.i("msg_type")
        replyToId = j.s("reply_to_id"); replyAuthor = j.s("reply_author"); replyText = j.s("reply_text")
        attachments = j.arr("attachments").map(AttachmentItem.init)
        embeds = j.arr("embeds").map(EmbedItem.init)
        reactions = j.arr("reactions").map { ReactionItem(emoji: $0.s("emoji"), users: ($0["users"] as? [String]) ?? []) }
    }
}

struct PeerItem: Identifiable, Hashable {
    let id: String // user_id
    var username: String
    var displayName: String
    var avatar: String
    var status: String
    var activity: String
    var color: UInt32
    var voiceChannelId: String
    var selfMute: Bool
    var selfDeaf: Bool
    var selfStream: Bool
    var streamWidth: Int
    var streamHeight: Int
    var streamFps: Int
    var speaking: Bool
    var voiceSsrc: UInt32
    var pubAudioSsrc: UInt32
    var pubVideoSsrc: UInt32

    init(_ j: JSON) {
        id = j.s("user_id"); username = j.s("username"); displayName = j.s("display_name")
        avatar = j.s("avatar"); status = j.s("status"); activity = j.s("activity_text"); color = j.u32("color")
        voiceChannelId = j.s("voice_channel_id"); selfMute = j.b("self_mute"); selfDeaf = j.b("self_deaf")
        selfStream = j.b("self_stream"); streamWidth = j.i("stream_width"); streamHeight = j.i("stream_height")
        streamFps = j.i("stream_fps"); speaking = j.b("speaking"); voiceSsrc = j.u32("voice_ssrc")
        pubAudioSsrc = j.u32("pub_audio_ssrc"); pubVideoSsrc = j.u32("pub_video_ssrc")
    }
    var name: String { displayName.isEmpty ? (username.isEmpty ? id : username) : displayName }
}

/// Saved login: invite link + nickname, stored in UserDefaults (never in the app bundle).
struct LoginSettings {
    static var userId: String {
        let d = UserDefaults.standard
        if let v = d.string(forKey: "userId"), !v.isEmpty { return v }
        let v = "u_" + (0..<12).map { _ in String(format: "%x", Int.random(in: 0..<16)) }.joined()
        d.set(v, forKey: "userId")
        return v
    }
    static var invite: String {
        get { UserDefaults.standard.string(forKey: "invite") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "invite") }
    }
    static var nickname: String {
        get { UserDefaults.standard.string(forKey: "nickname") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "nickname") }
    }
    static var avatar: String {
        get { UserDefaults.standard.string(forKey: "avatar") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "avatar") }
    }
    static var userVolumes: [String: Double] {
        get { (UserDefaults.standard.dictionary(forKey: "userVolumes") as? [String: Double]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "userVolumes") }
    }
    static var micThreshold: Double {
        get { UserDefaults.standard.object(forKey: "micThreshold") as? Double ?? 0.02 }
        set { UserDefaults.standard.set(newValue, forKey: "micThreshold") }
    }

    /// Accepts `fluxp2p://SECRET@host:port`, `nick|fluxp2p://...` or a bare secret.
    static func parse(_ raw: String) -> (secret: String, host: String?, nick: String?) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        var nick: String?
        if let bar = s.firstIndex(of: "|") {
            let n = s[..<bar].trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { nick = n }
            s = String(s[s.index(after: bar)...]).trimmingCharacters(in: .whitespaces)
        }
        var host: String?
        if s.lowercased().hasPrefix("fluxp2p://") {
            let body = String(s.dropFirst("fluxp2p://".count))
            if let at = body.firstIndex(of: "@") {
                s = String(body[..<at])
                let h = body[body.index(after: at)...].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !h.isEmpty { host = h }
            } else {
                s = body
            }
        }
        return (s, host, nick)
    }
}
