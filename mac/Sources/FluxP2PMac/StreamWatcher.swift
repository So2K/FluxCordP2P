import AVFoundation
import AppKit
import CoreMedia
import Foundation

/// Receives a Go Live stream through the hub: RTP H.264 (PT 101) or HEVC (PT 103) video,
/// Opus (PT 120) audio; decodes with VideoToolbox through AVSampleBufferDisplayLayer.
final class StreamWatcher {
    let layer: AVSampleBufferDisplayLayer = {
        let l = AVSampleBufferDisplayLayer()
        l.videoGravity = .resizeAspect
        l.backgroundColor = NSColor.black.cgColor
        return l
    }()
    var onNeedKeyframe: ((String) -> Void)?
    /// Called (rx thread) when picture size or fps estimate changes.
    var onStats: ((Int, Int, Double) -> Void)?

    private var sock: MediaSocket?
    private var videoSsrc: UInt32 = 0
    private var audioSsrc: UInt32 = 0
    private var streamer = ""
    private var mixer: AudioMixer?
    private var audioDec: OpusDecoderBox?
    private var lock = NSLock()

    // depacketizer state (rx thread only)
    private var curTs: UInt32 = 0
    private var haveTs = false
    private var nals: [Data] = []
    private var fu: Data?
    private var lastSeq: UInt16 = 0
    private var haveSeq = false
    private var broken = true
    private var needKey = true
    private var lastKeyReq: TimeInterval = 0
    private var hevc = false
    private var vps: Data?, sps: Data?, pps: Data?
    private var format: CMVideoFormatDescription?
    private var frames = 0
    private var fpsWindowStart: TimeInterval = 0

    func start(host: String, port: Int, localSsrc: UInt32, videoSsrc: UInt32, audioSsrc: UInt32, streamer: String, key: [UInt8], mixer: AudioMixer) {
        stop()
        lock.lock(); defer { lock.unlock() }
        self.videoSsrc = videoSsrc
        self.audioSsrc = audioSsrc
        self.streamer = streamer
        self.mixer = mixer
        audioDec = OpusDecoderBox()
        resetDepacketizer()
        vps = nil; sps = nil; pps = nil; format = nil
        DispatchQueue.main.async { self.layer.flushAndRemoveImage() }
        guard let s = MediaSocket(host: host, port: port, ssrc: localSsrc, key: key) else { return }
        s.onRtp = { [weak self] p in self?.receive(p) }
        sock = s
        s.start()
        requestKey(force: true)
    }

    func stop() {
        lock.lock()
        let s = sock
        sock = nil
        lock.unlock()
        s?.stop()
        DispatchQueue.main.async { self.layer.flushAndRemoveImage() }
    }

    private func resetDepacketizer() {
        haveTs = false; nals.removeAll(); fu = nil; haveSeq = false; broken = true; needKey = true
    }

    private func requestKey(force: Bool = false) {
        let now = Date().timeIntervalSince1970
        if !force && now - lastKeyReq < 0.7 { return }
        lastKeyReq = now
        onNeedKeyframe?(streamer)
    }

    private func receive(_ p: MediaSocket.RtpPacket) {
        if p.payloadType == 120 {
            if let d = audioDec, p.ssrc == audioSsrc || audioSsrc == 0 { mixer?.push("s\(p.ssrc)", d.decode(p.payload)) }
            return
        }
        guard p.payloadType == 101 || p.payloadType == 103 else { return }
        if videoSsrc != 0 && p.ssrc != videoSsrc { return }
        let isHevc = p.payloadType == 103
        if isHevc != hevc {
            hevc = isHevc
            vps = nil; sps = nil; pps = nil; format = nil
            resetDepacketizer()
        }

        if haveSeq {
            let gap = p.seq &- lastSeq
            if gap == 0 || gap > 0x8000 { return } // duplicate or late
            if gap != 1 { broken = true; fu = nil; requestKey() }
        }
        haveSeq = true
        lastSeq = p.seq

        if haveTs && p.timestamp != curTs { flushFrame() }
        if !haveTs || p.timestamp != curTs { curTs = p.timestamp; haveTs = true; nals.removeAll(); fu = nil }
        if hevc { depacketizeHevc(p.payload) } else { depacketizeH264(p.payload) }
        if p.marker { flushFrame(); haveTs = false }
    }

    private func depacketizeH264(_ d: Data) {
        guard d.count >= 1 else { return }
        let b = [UInt8](d)
        let t = b[0] & 0x1F
        switch t {
        case 1...23: nals.append(d)
        case 24: // STAP-A
            var o = 1
            while o + 2 <= b.count {
                let n = Int(b[o]) << 8 | Int(b[o + 1]); o += 2
                if n == 0 || o + n > b.count { break }
                nals.append(Data(b[o..<(o + n)])); o += n
            }
        case 28: // FU-A
            guard b.count > 2 else { return }
            let start = b[1] & 0x80 != 0, end = b[1] & 0x40 != 0
            if start { fu = Data([(b[0] & 0xE0) | (b[1] & 0x1F)]) }
            guard fu != nil else { return }
            fu!.append(contentsOf: b[2...])
            if end { nals.append(fu!); fu = nil }
        default: break
        }
    }

    private func depacketizeHevc(_ d: Data) {
        guard d.count >= 2 else { return }
        let b = [UInt8](d)
        let t = (b[0] >> 1) & 0x3F
        switch t {
        case 48: // aggregation packet
            var o = 2
            while o + 2 <= b.count {
                let n = Int(b[o]) << 8 | Int(b[o + 1]); o += 2
                if n == 0 || o + n > b.count { break }
                nals.append(Data(b[o..<(o + n)])); o += n
            }
        case 49: // fragmentation unit
            guard b.count > 3 else { return }
            let start = b[2] & 0x80 != 0, end = b[2] & 0x40 != 0
            let ft = b[2] & 0x3F
            if start { fu = Data([(b[0] & 0x81) | (ft << 1), b[1]]) }
            guard fu != nil else { return }
            fu!.append(contentsOf: b[3...])
            if end { nals.append(fu!); fu = nil }
        default:
            if t < 48 { nals.append(d) }
        }
    }

    private func flushFrame() {
        defer { nals.removeAll(); fu = nil }
        guard !nals.isEmpty else { return }
        var isKey = false
        var paramsChanged = false
        var slices: [Data] = []
        for n in nals {
            guard let h = n.first else { continue }
            if hevc {
                let t = (h >> 1) & 0x3F
                switch t {
                case 32: if vps != n { vps = n; paramsChanged = true }
                case 33: if sps != n { sps = n; paramsChanged = true }
                case 34: if pps != n { pps = n; paramsChanged = true }
                case 35, 39, 40: break // AUD, SEI
                default:
                    if t >= 16 && t <= 21 { isKey = true }
                    if t < 32 { slices.append(n) }
                }
            } else {
                let t = h & 0x1F
                switch t {
                case 7: if sps != n { sps = n; paramsChanged = true }
                case 8: if pps != n { pps = n; paramsChanged = true }
                case 9, 6: break // AUD, SEI
                case 5: isKey = true; slices.append(n)
                case 1: slices.append(n)
                default: break
                }
            }
        }
        if paramsChanged || format == nil { makeFormat() }
        if broken && !isKey { requestKey(); return }
        if needKey && !isKey { requestKey(); return }
        guard let fmt = format, !slices.isEmpty else { return }
        if isKey { needKey = false; broken = false }

        var avcc = Data()
        for s in slices {
            var len = UInt32(s.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(s)
        }
        guard let sb = makeSample(avcc, fmt) else { return }
        frames += 1
        let now = Date().timeIntervalSince1970
        if now - fpsWindowStart >= 1 {
            let fps = Double(frames) / max(0.001, now - fpsWindowStart)
            fpsWindowStart = now; frames = 0
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            onStats?(Int(dims.width), Int(dims.height), fps)
        }
        DispatchQueue.main.async { [layer] in
            if layer.status == .failed { layer.flush() }
            layer.enqueue(sb)
        }
        if layer.status == .failed { needKey = true; requestKey() }
    }

    private func makeFormat() {
        var fmt: CMVideoFormatDescription?
        if hevc {
            guard let v = vps, let s = sps, let p = pps else { return }
            let st = v.withUnsafeBytes { vb in s.withUnsafeBytes { sb in p.withUnsafeBytes { pb -> OSStatus in
                let ptrs = [vb.bindMemory(to: UInt8.self).baseAddress!, sb.bindMemory(to: UInt8.self).baseAddress!, pb.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [v.count, s.count, p.count]
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 3,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            } } }
            if st != noErr { return }
        } else {
            guard let s = sps, let p = pps else { return }
            let st = s.withUnsafeBytes { sb in p.withUnsafeBytes { pb -> OSStatus in
                let ptrs = [sb.bindMemory(to: UInt8.self).baseAddress!, pb.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            } }
            if st != noErr { return }
        }
        format = fmt
    }

    private func makeSample(_ data: Data, _ fmt: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let len = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: len,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: len, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let bb = block else { return nil }
        let ok = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: len) }
        guard ok == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = len
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: fmt, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let s = sample else { return nil }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true) as? [NSMutableDictionary], let a = atts.first {
            a[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return s
    }
}
