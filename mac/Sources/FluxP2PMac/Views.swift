import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @EnvironmentObject var hub: Hub
    @State private var autoTried = false

    var body: some View {
        Group {
            switch hub.phase {
            case .online: MainView()
            default: LoginView()
            }
        }
        .background(Theme.bgChat)
        .onAppear {
            if !autoTried, !LoginSettings.invite.isEmpty, !LoginSettings.nickname.isEmpty {
                autoTried = true
                hub.connect(invite: LoginSettings.invite, nick: LoginSettings.nickname)
            }
        }
    }
}

// MARK: login

struct LoginView: View {
    @EnvironmentObject var hub: Hub
    @State private var invite = LoginSettings.invite
    @State private var nick = LoginSettings.nickname

    var body: some View {
        ZStack {
            Theme.bgDeep.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Text("FluxCord P2P").font(.system(size: 24, weight: .bold)).foregroundColor(.white)
                Text("Вставь ссылку-приглашение из комнаты и придумай ник.").foregroundColor(Theme.muted)
                Text("ССЫЛКА-ПРИГЛАШЕНИЕ").font(.system(size: 11, weight: .bold)).foregroundColor(Theme.muted)
                TextField("fluxp2p://…", text: $invite)
                    .textFieldStyle(.plain).padding(10).background(Theme.bgSide).cornerRadius(4)
                Text("НИК").font(.system(size: 11, weight: .bold)).foregroundColor(Theme.muted)
                TextField("Как тебя видят остальные", text: $nick)
                    .textFieldStyle(.plain).padding(10).background(Theme.bgSide).cornerRadius(4)
                    .onSubmit(go)
                Button(action: go) {
                    Text(buttonTitle).frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(Theme.blurple).foregroundColor(.white).cornerRadius(4)
                }
                .buttonStyle(.plain)
                .disabled(isConnecting)
                if case .failed(let e) = hub.phase {
                    Text(e).foregroundColor(Theme.red).font(.system(size: 13))
                }
                if case .connecting(let h) = hub.phase {
                    Text("Подключение: \(h)").foregroundColor(Theme.muted).font(.system(size: 12))
                }
            }
            .padding(32)
            .frame(width: 460)
            .background(Theme.bgChat)
            .cornerRadius(8)
        }
    }

    private var isConnecting: Bool { if case .connecting = hub.phase { return true }; return false }
    private var buttonTitle: String { isConnecting ? "Подключение…" : "Войти" }
    private func go() { hub.connect(invite: invite, nick: nick) }
}

// MARK: main layout

struct MainView: View {
    @EnvironmentObject var hub: Hub
    @State private var showStream = true
    @State private var focus = false

    var body: some View {
        HStack(spacing: 0) {
            if !(focus && hub.watching != nil) {
                SidebarView(showStream: $showStream).frame(width: 240)
            }
            VStack(spacing: 0) {
                if let w = hub.watching, showStream {
                    StreamPane(streamer: w, focus: $focus, showStream: $showStream)
                } else {
                    ChatView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bgChat)
            if !(focus && hub.watching != nil) {
                MembersView().frame(width: 220)
            }
        }
        .onChange(of: hub.watching) { w in if w != nil { showStream = true } else { focus = false } }
        .onReceive(NotificationCenter.default.publisher(for: .init("fc.showStream"))) { _ in showStream = true }
    }
}

// MARK: avatar

struct AvatarView: View {
    @EnvironmentObject var hub: Hub
    let name: String
    let avatar: String
    let color: UInt32
    var size: CGFloat = 32
    var speaking = false

    var body: some View {
        ZStack {
            Circle().fill(argbColor(color, fallback: Theme.blurple))
            Text(String(name.prefix(1)).uppercased()).font(.system(size: size * 0.45, weight: .semibold)).foregroundColor(.white)
            if !avatar.isEmpty {
                RoomImage(raw: avatar, fill: true) { Color.clear }.clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(Theme.green, lineWidth: speaking ? 2.5 : 0).padding(-2))
    }
}

// MARK: sidebar

struct SidebarView: View {
    @EnvironmentObject var hub: Hub
    @Binding var showStream: Bool
    @State private var settings = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(hub.serverName).font(.system(size: 15, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 14).frame(height: 48)
            .overlay(Divider().background(Color.black.opacity(0.4)), alignment: .bottom)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(tree, id: \.0.id) { cat, children in
                        if cat.isCategory {
                            Text(cat.name.uppercased()).font(.system(size: 11, weight: .bold)).foregroundColor(Theme.muted)
                                .padding(.top, 14).padding(.bottom, 4).padding(.leading, 8)
                        } else {
                            channelRow(cat)
                        }
                        ForEach(children) { ch in channelRow(ch) }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }

            if let vc = hub.voiceChannel {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Голосовая связь подключена").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.green)
                            Text(hub.channels.first { $0.id == vc }?.name ?? "").font(.system(size: 12)).foregroundColor(Theme.muted)
                        }
                        Spacer()
                        Button { hub.leaveVoice() } label: {
                            Image(systemName: "phone.down.fill").foregroundColor(.white).frame(width: 30, height: 30)
                                .background(Theme.red).clipShape(Circle())
                        }.buttonStyle(.plain).help("Отключиться")
                    }
                }
                .padding(10)
                .background(Theme.bgDeep.opacity(0.6))
            }

            HStack(spacing: 8) {
                AvatarView(name: hub.nickname, avatar: hub.me?.avatar ?? LoginSettings.avatar, color: hub.me?.color ?? 0, size: 32,
                           speaking: hub.me?.speaking ?? false)
                VStack(alignment: .leading, spacing: 0) {
                    Text(hub.nickname).font(.system(size: 13, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                    Text("в сети").font(.system(size: 11)).foregroundColor(Theme.muted)
                }
                Spacer()
                iconButton(hub.muted ? "mic.slash.fill" : "mic.fill", hub.muted ? Theme.red : Theme.text, "Микрофон") { hub.toggleMute() }
                iconButton(hub.deafened ? "speaker.slash.fill" : "headphones", hub.deafened ? Theme.red : Theme.text, "Звук") { hub.toggleDeafen() }
                iconButton("gearshape.fill", Theme.text, "Настройки") { settings.toggle() }
                    .popover(isPresented: $settings, arrowEdge: .top) { SettingsPopover() }
            }
            .padding(.horizontal, 8).frame(height: 52)
            .background(Theme.bgDeep.opacity(0.8))
        }
        .background(Theme.bgSide)
    }

    private var tree: [(ChannelItem, [ChannelItem])] {
        let all = hub.sortedChannels()
        var out: [(ChannelItem, [ChannelItem])] = []
        let cats = all.filter(\.isCategory)
        let ids = Set(cats.map(\.id))
        let loose = all.filter { !$0.isCategory && !ids.contains($0.parentId) }
        for c in loose { out.append((c, [])) }
        for c in cats { out.append((c, all.filter { $0.parentId == c.id && !$0.isCategory })) }
        return out
    }

    private func iconButton(_ name: String, _ color: Color, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 15)).foregroundColor(color).frame(width: 30, height: 30)
        }
        .buttonStyle(.plain).help(help)
    }

    @ViewBuilder private func channelRow(_ ch: ChannelItem) -> some View {
        if ch.isVoice {
            VoiceChannelRow(ch: ch, showStream: $showStream)
        } else {
            let sel = hub.selectedChannel == ch.id && !(hub.watching != nil && showStream)
            let unread = hub.unread.contains(ch.id)
            HStack(spacing: 6) {
                Image(systemName: "number").font(.system(size: 14)).foregroundColor(Theme.muted)
                Text(ch.name).font(.system(size: 15, weight: unread ? .semibold : .regular))
                    .foregroundColor(sel || unread ? .white : Theme.muted).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8).frame(height: 32)
            .background(sel ? Theme.selected : Color.clear).cornerRadius(4)
            .contentShape(Rectangle())
            .onTapGesture { hub.select(ch.id); showStream = false }
        }
    }
}

struct VoiceChannelRow: View {
    @EnvironmentObject var hub: Hub
    let ch: ChannelItem
    @Binding var showStream: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 13)).foregroundColor(Theme.muted)
                Text(ch.name).font(.system(size: 15)).foregroundColor(hub.voiceChannel == ch.id ? .white : Theme.muted).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8).frame(height: 32)
            .contentShape(Rectangle())
            .onTapGesture { hub.joinVoice(ch.id) }

            ForEach(hub.peers.filter { $0.voiceChannelId == ch.id }) { p in
                HStack(spacing: 8) {
                    AvatarView(name: p.name, avatar: p.avatar, color: p.color, size: 24, speaking: p.speaking && !p.selfMute)
                    Text(p.name).font(.system(size: 14)).foregroundColor(p.speaking ? .white : Theme.muted).lineLimit(1)
                    Spacer()
                    if p.selfStream {
                        Text("В ЭФИРЕ").font(.system(size: 10, weight: .bold)).foregroundColor(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2).background(Theme.red).cornerRadius(3)
                            .onTapGesture { if p.id != hub.userId { hub.watch(p.id); showStream = true } }
                            .help("Смотреть стрим")
                    }
                    if p.selfMute { Image(systemName: "mic.slash.fill").font(.system(size: 11)).foregroundColor(Theme.muted) }
                    if p.selfDeaf { Image(systemName: "speaker.slash.fill").font(.system(size: 11)).foregroundColor(Theme.muted) }
                }
                .padding(.leading, 30).padding(.trailing, 6).frame(height: 30)
                .contextMenu { if p.id != hub.userId { VolumeMenu(peer: p) } }
            }
        }
    }
}

struct VolumeMenu: View {
    @EnvironmentObject var hub: Hub
    let peer: PeerItem
    var body: some View {
        Text("Громкость \(peer.name): \(Int((hub.userVolumes[peer.id] ?? 1) * 100))%")
        ForEach([0.0, 0.25, 0.5, 0.75, 1.0, 1.5, 2.0], id: \.self) { v in
            Button("\(Int(v * 100))%") { hub.setVolume(peer.id, v) }
        }
        if peer.selfStream {
            Divider()
            Button("Смотреть стрим") { hub.watch(peer.id) }
        }
    }
}

struct SettingsPopover: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Чувствительность микрофона").font(.system(size: 13, weight: .semibold))
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.1))
                    RoundedRectangle(cornerRadius: 3).fill(hub.micLevel >= Float(hub.micThreshold) ? Theme.green : Color.yellow)
                        .frame(width: g.size.width * CGFloat(min(1, hub.micLevel * 3)))
                    Rectangle().fill(Color.white).frame(width: 2).offset(x: g.size.width * CGFloat(min(1, hub.micThreshold * 3)))
                }
            }
            .frame(height: 8)
            Slider(value: Binding(get: { hub.micThreshold }, set: { hub.setMicThreshold($0) }), in: 0.002...0.3)
            Text(hub.voiceChannel == nil ? "Зайди в голосовой канал, чтобы видеть уровень." : "Полоса правее белой метки = тебя слышно.")
                .font(.system(size: 11)).foregroundColor(Theme.muted)
            Divider()
            Button("Выйти из комнаты") { hub.logout() }
        }
        .padding(14).frame(width: 280)
    }
}

// MARK: members

struct MembersView: View {
    @EnvironmentObject var hub: Hub
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("В СЕТИ — \(hub.peers.count)").font(.system(size: 11, weight: .bold)).foregroundColor(Theme.muted)
                    .padding(.top, 20).padding(.bottom, 6).padding(.leading, 8)
                ForEach(hub.peers.sorted { $0.name.lowercased() < $1.name.lowercased() }) { p in
                    HStack(spacing: 10) {
                        ZStack(alignment: .bottomTrailing) {
                            AvatarView(name: p.name, avatar: p.avatar, color: p.color, size: 32, speaking: p.speaking && !p.selfMute)
                            Circle().fill(statusColor(p.status)).frame(width: 10, height: 10)
                                .overlay(Circle().stroke(Theme.bgSide, lineWidth: 2))
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(p.name).font(.system(size: 14, weight: .medium)).foregroundColor(argbColor(p.color, fallback: Theme.text)).lineLimit(1)
                            if p.selfStream {
                                Text("В эфире").font(.system(size: 11)).foregroundColor(Theme.red)
                            } else if !p.activity.isEmpty {
                                Text(p.activity).font(.system(size: 11)).foregroundColor(Theme.muted).lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 8).frame(height: 44)
                    .contentShape(Rectangle())
                    .contextMenu { if p.id != hub.userId { VolumeMenu(peer: p) } }
                }
            }
            .padding(.horizontal, 8)
        }
        .background(Theme.bgSide)
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "idle": return .yellow
        case "dnd": return Theme.red
        case "invisible", "offline": return .gray
        default: return Theme.green
        }
    }
}

// MARK: stream

final class LayerHostView: NSView {
    let video: CALayer
    init(_ l: CALayer) {
        video = l
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(l)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.frame = bounds
        CATransaction.commit()
    }
}

struct StreamLayerView: NSViewRepresentable {
    let layer: CALayer
    func makeNSView(context: Context) -> LayerHostView { LayerHostView(layer) }
    func updateNSView(_ v: LayerHostView, context: Context) { v.needsLayout = true }
}

struct StreamPane: View {
    @EnvironmentObject var hub: Hub
    let streamer: String
    @Binding var focus: Bool
    @Binding var showStream: Bool
    @State private var stats = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundColor(Theme.red)
                Text(hub.peers.first { $0.id == streamer }?.name ?? "Стрим").font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                Text(stats).font(.system(size: 12, design: .monospaced)).foregroundColor(Theme.muted)
                Spacer()
                Button(focus ? "Обычный вид" : "Только стрим") { focus.toggle() }
                Button("Во весь экран") { NSApp.keyWindow?.toggleFullScreen(nil) }
                Button("К чату") { showStream = false }
                Button("Закрыть") { hub.stopWatching() }
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 14).frame(height: 48)
            StreamLayerView(layer: hub.stream.layer)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
        }
        .onAppear {
            hub.stream.onStats = { w, h, fps in
                let s = "\(w)×\(h) · \(Int(fps.rounded())) fps"
                DispatchQueue.main.async { stats = s }
            }
        }
    }
}

// MARK: chat

struct ChatView: View {
    @EnvironmentObject var hub: Hub
    @State private var draft = ""
    @State private var replyTo: MessageItem?
    @State private var editing: MessageItem?
    @FocusState private var inputFocused: Bool

    var body: some View {
        let cid = hub.selectedChannel ?? ""
        let ch = hub.channels.first { $0.id == cid }
        let list = hub.messages[cid] ?? []
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "number").foregroundColor(Theme.muted)
                Text(ch?.name ?? "").font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                if let t = ch?.topic, !t.isEmpty {
                    Divider().frame(height: 20)
                    Text(t).font(.system(size: 13)).foregroundColor(Theme.muted).lineLimit(1)
                }
                Spacer()
                if hub.watching != nil {
                    Button("Вернуться к стриму") { NotificationCenter.default.post(name: .init("fc.showStream"), object: nil) }
                        .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 16).frame(height: 48)
            .overlay(Divider().background(Color.black.opacity(0.4)), alignment: .bottom)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if hub.hasMore[cid] ?? false {
                            Button("Загрузить старые сообщения") { hub.loadOlder(cid) }
                                .buttonStyle(.link).padding(12)
                        }
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, m in
                            let grouped = i > 0 && list[i - 1].authorId == m.authorId && m.replyToId.isEmpty
                                && abs(m.createdUnix - list[i - 1].createdUnix) < 420 && list[i - 1].dateLabel == m.dateLabel
                            if i == 0 || list[i - 1].dateLabel != m.dateLabel, !m.dateLabel.isEmpty {
                                HStack {
                                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                                    Text(m.dateLabel).font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.muted)
                                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                                }
                                .padding(.horizontal, 16).padding(.vertical, 8)
                            }
                            MessageRow(m: m, grouped: grouped, onReply: { replyTo = m; editing = nil; inputFocused = true },
                                       onEdit: { editing = m; replyTo = nil; draft = m.content; inputFocused = true })
                                .id(m.id)
                        }
                        Color.clear.frame(height: 8).id("bottom")
                    }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: list.last?.id) { _ in withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                .onChange(of: cid) { _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }

            VStack(alignment: .leading, spacing: 0) {
                if let r = replyTo {
                    banner("Ответ для \(r.authorName)") { replyTo = nil }
                }
                if editing != nil {
                    banner("Редактирование сообщения") { editing = nil; draft = "" }
                }
                HStack(alignment: .center, spacing: 10) {
                    Button(action: pickFile) {
                        Image(systemName: "plus.circle.fill").font(.system(size: 20)).foregroundColor(Theme.muted)
                    }.buttonStyle(.plain).help("Прикрепить файл")
                    TextField("Написать в #\(ch?.name ?? "")", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...8)
                        .focused($inputFocused)
                        .onSubmit(submit)
                        .onChange(of: draft) { v in if !v.isEmpty { hub.userTyping() } }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(Theme.bgInput).cornerRadius(8)
                let names = hub.typingNames(cid)
                Text(names.isEmpty ? " " : names.joined(separator: ", ") + (names.count == 1 ? " печатает…" : " печатают…"))
                    .font(.system(size: 12)).foregroundColor(Theme.muted).padding(.leading, 4).padding(.vertical, 3)
            }
            .padding(.horizontal, 16).padding(.top, 4)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in hub.upload(url) } }
                }
            }
            return true
        }
        .onAppear { inputFocused = true }
    }

    private func banner(_ text: String, close: @escaping () -> Void) -> some View {
        HStack {
            Text(text).font(.system(size: 12)).foregroundColor(Theme.muted)
            Spacer()
            Button(action: close) { Image(systemName: "xmark.circle.fill").foregroundColor(Theme.muted) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(Theme.bgSide).cornerRadius(6)
        .padding(.bottom, 4)
    }

    private func submit() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let e = editing {
            if !t.isEmpty && t != e.content { hub.edit(e, t) }
            editing = nil
        } else if !t.isEmpty {
            hub.sendMessage(t, replyTo: replyTo?.id)
            replyTo = nil
        }
        draft = ""
    }

    private func pickFile() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        if p.runModal() == .OK { for u in p.urls { hub.upload(u) } }
    }
}

struct MessageRow: View {
    @EnvironmentObject var hub: Hub
    let m: MessageItem
    let grouped: Bool
    let onReply: () -> Void
    let onEdit: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            if grouped {
                Text(hover ? m.timestamp : "").font(.system(size: 10)).foregroundColor(Theme.muted).frame(width: 40, alignment: .trailing)
                    .padding(.top, 3)
            } else {
                AvatarView(name: m.authorName, avatar: m.avatar, color: m.authorColor, size: 40)
            }
            VStack(alignment: .leading, spacing: 3) {
                if !m.replyToId.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 9)).foregroundColor(Theme.muted)
                        Text(m.replyAuthor).font(.system(size: 12, weight: .semibold)).foregroundColor(Theme.muted)
                        Text(m.replyText).font(.system(size: 12)).foregroundColor(Theme.muted).lineLimit(1)
                    }
                }
                if !grouped {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(m.authorName).font(.system(size: 15, weight: .medium)).foregroundColor(argbColor(m.authorColor, fallback: .white))
                        Text(m.timestamp).font(.system(size: 11)).foregroundColor(Theme.muted)
                        if m.pinned { Image(systemName: "pin.fill").font(.system(size: 10)).foregroundColor(Theme.muted) }
                    }
                }
                if !m.content.isEmpty {
                    (Text(rich(m.content)) + Text(m.edited ? " (ред.)" : "").font(.system(size: 10)).foregroundColor(Theme.muted))
                        .font(.system(size: 15)).foregroundColor(Theme.text).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(m.attachments, id: \.self) { a in AttachmentView(a: a) }
                ForEach(m.embeds, id: \.self) { e in EmbedView(e: e) }
                if !m.reactions.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(m.reactions, id: \.self) { r in
                            let mine = r.users.contains(hub.userId)
                            Text("\(r.emoji) \(r.users.count)").font(.system(size: 13))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(mine ? Theme.blurple.opacity(0.3) : Theme.bgSide)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(mine ? Theme.blurple : Color.clear))
                                .cornerRadius(6)
                                .onTapGesture { hub.react(m, r.emoji) }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.top, grouped ? 1 : 12).padding(.bottom, 1)
        .background(hover ? Color.black.opacity(0.08) : Color.clear)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Ответить", action: onReply)
            Menu("Реакция") {
                ForEach(["👍", "❤️", "😂", "😮", "😢", "🔥", "💀", "👀"], id: \.self) { e in Button(e) { hub.react(m, e) } }
            }
            Button("Копировать текст") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(m.content, forType: .string)
            }
            if m.authorId == hub.userId { Button("Редактировать", action: onEdit) }
            Button(m.pinned ? "Открепить" : "Закрепить") { hub.pin(m) }
            if m.authorId == hub.userId {
                Divider()
                Button("Удалить", role: .destructive) { hub.delete(m) }
            }
        }
    }

    private func rich(_ s: String) -> AttributedString {
        var t = s
        // <@id> mentions and <:name:id> custom emoji, as the Windows client shows them.
        if let re = try? NSRegularExpression(pattern: "<@!?([A-Za-z0-9_]+)>") {
            for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
                guard let r = Range(m.range, in: t), let ir = Range(m.range(at: 1), in: t) else { continue }
                let uid = String(t[ir])
                t.replaceSubrange(r, with: "@" + (hub.peers.first { $0.id == uid }?.name ?? uid))
            }
        }
        if let re = try? NSRegularExpression(pattern: "<a?:([A-Za-z0-9_]+):[0-9]+>") {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: ":$1:")
        }
        if let a = try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) { return a }
        return AttributedString(t)
    }
}

struct AttachmentView: View {
    @EnvironmentObject var hub: Hub
    let a: AttachmentItem

    var body: some View {
        if a.isImage, hub.fileURL(a.url) != nil {
            let sz = fit(a.width, a.height)
            RoomImage(raw: a.url) { Theme.bgSide }
                .frame(width: sz.0, height: sz.1).cornerRadius(6)
                .onTapGesture { hub.openFile(a.url, name: a.filename) }
        } else if hub.fileURL(a.url) != nil {
            HStack(spacing: 10) {
                Image(systemName: a.isVideo ? "film" : "doc.fill").font(.system(size: 24)).foregroundColor(Theme.blurple)
                VStack(alignment: .leading, spacing: 1) {
                    Text(a.filename).font(.system(size: 14)).foregroundColor(Color(red: 0, green: 0.66, blue: 0.99)).lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file)).font(.system(size: 11)).foregroundColor(Theme.muted)
                }
            }
            .padding(10).frame(maxWidth: 400, alignment: .leading).background(Theme.bgSide).cornerRadius(6)
            .onTapGesture { hub.openFile(a.url, name: a.filename) }
        }
    }

    private func fit(_ w: Int, _ h: Int) -> (CGFloat, CGFloat) {
        guard w > 0, h > 0 else { return (360, 240) }
        let s = min(1, min(400 / CGFloat(w), 300 / CGFloat(h)))
        return (CGFloat(w) * s, CGFloat(h) * s)
    }
}

struct EmbedView: View {
    @EnvironmentObject var hub: Hub
    let e: EmbedItem
    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(argbColor(e.color | 0xFF00_0000, fallback: Theme.blurple)).frame(width: 4)
            VStack(alignment: .leading, spacing: 4) {
                if !e.title.isEmpty {
                    Text(e.title).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                        .onTapGesture { if let u = URL(string: e.url) { NSWorkspace.shared.open(u) } }
                }
                if !e.description.isEmpty { Text(e.description).font(.system(size: 13)).foregroundColor(Theme.text) }
                if !e.imageUrl.isEmpty, hub.fileURL(e.imageUrl) != nil {
                    RoomImage(raw: e.imageUrl) { Color.clear }.frame(maxWidth: 380, maxHeight: 260)
                }
            }
            .padding(10)
        }
        .frame(maxWidth: 440, alignment: .leading).background(Theme.bgSide).cornerRadius(4)
    }
}

/// Image from the room (or the web). Loads through the hub, so it also works over the internet rendezvous.
struct RoomImage<Placeholder: View>: View {
    @EnvironmentObject var hub: Hub
    let raw: String
    var fill = false
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                if fill { Image(nsImage: image).resizable().scaledToFill() } else { Image(nsImage: image).resizable().scaledToFit() }
            } else {
                placeholder()
            }
        }
        .task(id: raw + (hub.viaRendezvous ? "#r" : "")) {
            if let d = await hub.loadData(raw), let img = NSImage(data: d) { image = img }
        }
    }
}
