import AVFoundation
import COpus
import Foundation
import os

let kRate = 48000
let kFrame = 960 // 20 ms @ 48 kHz, same as native/src/VoiceEngine.cpp

final class OpusEncoderBox {
    private let enc: OpaquePointer
    init?(bitrate: Int32 = 128_000) {
        var err: Int32 = 0
        guard let e = opus_encoder_create(Int32(kRate), 2, OPUS_APPLICATION_VOIP, &err), err == OPUS_OK else { return nil }
        enc = e
        _ = fc_opus_enc_setup(enc, bitrate)
    }
    deinit { opus_encoder_destroy(enc) }

    /// `pcm` = kFrame interleaved stereo floats.
    func encode(_ pcm: [Float]) -> Data? {
        var out = [UInt8](repeating: 0, count: 1400)
        let n = pcm.withUnsafeBufferPointer { p in opus_encode_float(enc, p.baseAddress!, Int32(kFrame), &out, 1400) }
        return n > 0 ? Data(out[0..<Int(n)]) : nil
    }
}

final class OpusDecoderBox {
    private let dec: OpaquePointer
    private var pcm = [Float](repeating: 0, count: 5760 * 2)
    init?() {
        var err: Int32 = 0
        guard let d = opus_decoder_create(Int32(kRate), 2, &err), err == OPUS_OK else { return nil }
        dec = d
    }
    deinit { opus_decoder_destroy(dec) }

    func decode(_ data: Data) -> [Float] {
        let n: Int32 = data.withUnsafeBytes { raw in
            pcm.withUnsafeMutableBufferPointer { out in
                opus_decode_float(dec, raw.bindMemory(to: UInt8.self).baseAddress, Int32(data.count), out.baseAddress!, 5760, 0)
            }
        }
        return n > 0 ? Array(pcm[0..<Int(n) * 2]) : []
    }

    /// Packet loss concealment for one missing frame.
    func conceal() -> [Float] {
        let n = pcm.withUnsafeMutableBufferPointer { out in opus_decode_float(dec, nil, 0, out.baseAddress!, Int32(kFrame), 0) }
        return n > 0 ? Array(pcm[0..<Int(n) * 2]) : []
    }
}

/// Mixes decoded stereo streams (one per remote SSRC) into the output device.
final class AudioMixer {
    private final class Source {
        var buf: [Float] = []
        var started = false
        var gain: Float = 1
        var level: Float = 0
    }

    private var sources: [String: Source] = [:]
    private var lock = os_unfair_lock()
    var masterGain: Float = 1
    var deafened = false

    func push(_ key: String, _ samples: [Float]) {
        guard !samples.isEmpty else { return }
        os_unfair_lock_lock(&lock)
        let s = sources[key] ?? { let n = Source(); sources[key] = n; return n }()
        s.buf.append(contentsOf: samples)
        // Bound latency: keep at most ~240 ms queued.
        let maxSamples = kRate * 2 * 24 / 100
        if s.buf.count > maxSamples { s.buf.removeFirst(s.buf.count - maxSamples / 2) }
        var peak: Float = 0
        for v in samples { peak = max(peak, abs(v)) }
        s.level = peak
        os_unfair_lock_unlock(&lock)
    }

    func setGain(_ key: String, _ g: Float) {
        os_unfair_lock_lock(&lock)
        (sources[key] ?? { let n = Source(); sources[key] = n; return n }()).gain = g
        os_unfair_lock_unlock(&lock)
    }

    func remove(_ key: String) {
        os_unfair_lock_lock(&lock)
        sources.removeValue(forKey: key)
        os_unfair_lock_unlock(&lock)
    }

    func removeAll(prefix: String) {
        os_unfair_lock_lock(&lock)
        for k in sources.keys where k.hasPrefix(prefix) { sources.removeValue(forKey: k) }
        os_unfair_lock_unlock(&lock)
    }

    /// Renders `frames` stereo frames into two non-interleaved channels.
    func render(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        for i in 0..<frames { left[i] = 0; right[i] = 0 }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let mg = deafened ? 0 : masterGain
        for (_, s) in sources {
            // 40 ms pre-buffer before a source starts, so jitter does not crackle.
            if !s.started { if s.buf.count >= kFrame * 2 * 2 { s.started = true } else { continue } }
            let avail = min(frames, s.buf.count / 2)
            if avail == 0 { s.started = false; continue }
            let g = s.gain * mg
            s.buf.withUnsafeBufferPointer { b in
                for i in 0..<avail {
                    left[i] += b[i * 2] * g
                    right[i] += b[i * 2 + 1] * g
                }
            }
            s.buf.removeFirst(avail * 2)
        }
        for i in 0..<frames {
            left[i] = max(-1, min(1, left[i]))
            right[i] = max(-1, min(1, right[i]))
        }
    }
}

/// Microphone capture + playback on one AVAudioEngine (voice processing = echo cancellation, like Discord).
final class AudioIO {
    let mixer = AudioMixer()
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var acc: [Float] = []
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(kRate), channels: 2, interleaved: true)!
    private var sourceNode: AVAudioSourceNode?
    private(set) var running = false
    var captureEnabled = false
    /// Called on the audio thread with each 20 ms stereo frame and its peak level.
    var onFrame: (([Float], Float) -> Void)?

    func start() throws {
        guard !running else { return }
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)

        let src = AVAudioSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: Double(kRate), channels: 2)!) { [weak self] _, _, frameCount, abl in
            guard let self else { return noErr }
            let list = UnsafeMutableAudioBufferListPointer(abl)
            guard list.count >= 2,
                  let l = list[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            self.mixer.render(frames: Int(frameCount), left: l, right: r)
            return noErr
        }
        sourceNode = src
        engine.attach(src)
        engine.connect(src, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: Double(kRate), channels: 2)!)

        let inFormat = input.outputFormat(forBus: 0)
        if inFormat.sampleRate > 0 && inFormat.channelCount > 0 {
            converter = AVAudioConverter(from: inFormat, to: outFormat)
            input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buf, _ in
                self?.handleInput(buf)
            }
        }
        engine.prepare()
        try engine.start()
        running = true
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let s = sourceNode { engine.detach(s) }
        sourceNode = nil
        running = false
        acc.removeAll()
    }

    private func handleInput(_ buf: AVAudioPCMBuffer) {
        guard captureEnabled, let conv = converter else { return }
        let ratio = outFormat.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, out.frameLength > 0, let p = out.floatChannelData?[0] else { return }
        let count = Int(out.frameLength) * 2
        acc.append(contentsOf: UnsafeBufferPointer(start: p, count: count))
        while acc.count >= kFrame * 2 {
            let frame = Array(acc[0..<(kFrame * 2)])
            acc.removeFirst(kFrame * 2)
            var peak: Float = 0
            for v in frame { peak = max(peak, abs(v)) }
            onFrame?(frame, peak)
        }
    }
}
