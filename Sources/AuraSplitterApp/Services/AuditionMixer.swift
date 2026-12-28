import AVFoundation
import Foundation

struct AuditionTrack: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
    var gain: Float = 1.0
    var muted = false
    var solo = false
    var inverted = false

    func level(anySolo: Bool) -> Float {
        muted || (anySolo && !solo) ? 0 : gain
    }

    func signedLevel(anySolo: Bool) -> Float {
        let mag = level(anySolo: anySolo)
        return inverted ? -mag : mag
    }
}

enum AuditionAudio {
    static let seconds: Double = 30
    static let maxLiveWindowSeconds: Double = 180

    static func duration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    static func buffer(
        _ url: URL,
        start: Double,
        duration: Double,
        maxSeconds: Double = seconds
    ) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let offset = AVAudioFramePosition(max(start, 0) * rate)
        let clampedDuration = min(maxSeconds, max(0, duration))
        let length = min(file.length - offset, AVAudioFramePosition(clampedDuration * rate))
        guard length > 0,
            let result = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(length))
        else { throw CocoaError(.fileReadCorruptFile) }
        file.framePosition = offset
        try file.read(into: result)
        guard result.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    /// Read a stereo float32 buffer resampled to `targetRate` when needed so all mixer tracks share one clock.
    static func stereoBuffer(
        _ url: URL,
        start: Double,
        duration: Double,
        targetRate: Double,
        maxSeconds: Double = maxLiveWindowSeconds
    ) throws -> AVAudioPCMBuffer {
        let raw = try buffer(url, start: start, duration: duration, maxSeconds: maxSeconds)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetRate,
            channels: 2,
            interleaved: false
        ) else { throw CocoaError(.fileReadCorruptFile) }

        if raw.format.sampleRate == targetRate,
           raw.format.channelCount == 2,
           raw.format.commonFormat == .pcmFormatFloat32,
           !raw.format.isInterleaved {
            return raw
        }

        let ratio = targetRate / raw.format.sampleRate
        let outFrames = max(1, AVAudioFrameCount((Double(raw.frameLength) * ratio).rounded(.up)))
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames),
              let converter = AVAudioConverter(from: raw.format, to: targetFormat)
        else { throw CocoaError(.fileReadCorruptFile) }

        if raw.format.channelCount == 1 {
            converter.channelMap = [0, 0]
        }

        var supplied = false
        var convertError: NSError?
        converter.convert(to: converted, error: &convertError) { _, outStatus in
            if supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return raw
        }
        if let convertError { throw convertError }
        guard converted.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return converted
    }

    static func excerpt(_ source: URL, start: Double, duration: Double = seconds, to output: URL) throws {
        let samples = try buffer(source, start: start, duration: duration, maxSeconds: max(seconds, duration))
        let file = try AVAudioFile(forWriting: output, settings: samples.format.settings)
        try file.write(from: samples)
    }

    /// Stream-render the exact unity-gain mix (honoring solo, mute, gain, phase inversion, and master gain)
    /// over `[start, end]` into a float32 WAV file with bounded memory.
    static func exportMix(
        tracks: [AuditionTrack],
        masterGain: Float,
        start: Double,
        end: Double,
        to output: URL
    ) throws {
        let anySolo = tracks.contains(where: \.solo)
        let active: [(url: URL, signedGain: Float)] = tracks.compactMap { track in
            let g = track.signedLevel(anySolo: anySolo) * masterGain
            return abs(g) > 1e-6 ? (track.url, g) : nil
        }
        guard !active.isEmpty else {
            throw NSError(
                domain: "AuditionAudio",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "All tracks are muted or at 0% gain."]
            )
        }

        let files = try active.map { try AVAudioFile(forReading: $0.url) }
        let targetRate = files[0].processingFormat.sampleRate
        let shortest = files.map { Double($0.length) / $0.processingFormat.sampleRate }.min() ?? 0
        let clampedStart = max(0, min(start, shortest))
        let clampedEnd = max(clampedStart, min(end > clampedStart ? end : shortest, shortest))
        let totalFrames = AVAudioFramePosition(((clampedEnd - clampedStart) * targetRate).rounded())
        guard totalFrames > 0,
              let stereoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: targetRate,
                channels: 2,
                interleaved: false
              )
        else { throw CocoaError(.fileReadCorruptFile) }

        let writer = try AVAudioFile(forWriting: output, settings: stereoFormat.settings)
        let blockSeconds = 8.0
        var cursorSeconds = clampedStart
        while cursorSeconds < clampedEnd - 1e-5 {
            let chunkSeconds = min(blockSeconds, clampedEnd - cursorSeconds)
            var outFrames = AVAudioFrameCount((chunkSeconds * targetRate).rounded())
            var renderedBuffers: [(AVAudioPCMBuffer, Float)] = []
            for item in active {
                let buf = try stereoBuffer(
                    item.url,
                    start: cursorSeconds,
                    duration: chunkSeconds,
                    targetRate: targetRate,
                    maxSeconds: blockSeconds + 1
                )
                outFrames = min(outFrames, buf.frameLength)
                renderedBuffers.append((buf, item.signedGain))
            }
            guard outFrames > 0,
                  let mixed = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: outFrames),
                  let outL = mixed.floatChannelData?[0],
                  let outR = mixed.floatChannelData?[1]
            else { break }

            mixed.frameLength = outFrames
            let count = Int(outFrames)
            outL.initialize(repeating: 0, count: count)
            outR.initialize(repeating: 0, count: count)
            for (buf, signedGain) in renderedBuffers {
                guard let srcL = buf.floatChannelData?[0],
                      let srcR = buf.floatChannelData?[1] else { continue }
                for i in 0..<count {
                    outL[i] += srcL[i] * signedGain
                    outR[i] += srcR[i] * signedGain
                }
            }
            try writer.write(from: mixed)
            cursorSeconds += Double(outFrames) / targetRate
        }
    }
}

/// Thread-safe real-time render state shared with AVAudioSourceNode's audio render thread.
private final class MixerRenderState: @unchecked Sendable {
    private let lock = NSLock()
    private var leftChannels: [[Float]] = []
    private var rightChannels: [[Float]] = []
    private var signedGains: [Float] = []
    private var masterGain: Float = 1.0
    private var frameCount: Int = 0
    private var cursor: Int = 0
    private var peak: Float = 0.0

    func configure(buffers: [AVAudioPCMBuffer], signedGains: [Float], masterGain: Float) {
        let minFrames = buffers.map { Int($0.frameLength) }.min() ?? 0
        var lefts: [[Float]] = []
        var rights: [[Float]] = []
        lefts.reserveCapacity(buffers.count)
        rights.reserveCapacity(buffers.count)
        for buf in buffers {
            guard let ptrL = buf.floatChannelData?[0],
                  let ptrR = buf.floatChannelData?[1] else { continue }
            lefts.append(Array(UnsafeBufferPointer(start: ptrL, count: minFrames)))
            rights.append(Array(UnsafeBufferPointer(start: ptrR, count: minFrames)))
        }
        lock.lock()
        self.leftChannels = lefts
        self.rightChannels = rights
        self.signedGains = signedGains
        self.masterGain = masterGain
        self.frameCount = minFrames
        self.cursor = 0
        self.peak = 0
        lock.unlock()
    }

    func updateLevels(signedGains: [Float], masterGain: Float) {
        lock.lock()
        self.signedGains = signedGains
        self.masterGain = masterGain
        lock.unlock()
    }

    func seek(frame: Int) {
        lock.lock()
        if frameCount > 0 {
            cursor = max(0, min(frame, frameCount - 1))
        }
        lock.unlock()
    }

    func telemetry() -> (frame: Int, total: Int, peak: Float) {
        lock.lock()
        let result = (cursor, frameCount, peak)
        peak *= 0.72
        lock.unlock()
        return result
    }

    func render(frameCount requested: Int, outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>) {
        lock.lock()
        let total = self.frameCount
        let nTracks = min(leftChannels.count, signedGains.count)
        guard total > 0, nTracks > 0 else {
            lock.unlock()
            outL.initialize(repeating: 0, count: requested)
            outR.initialize(repeating: 0, count: requested)
            return
        }
        let mGain = self.masterGain
        var pos = self.cursor
        var localPeak: Float = 0

        for i in 0..<requested {
            var sumL: Float = 0
            var sumR: Float = 0
            for t in 0..<nTracks {
                let g = signedGains[t]
                if g != 0 {
                    sumL += leftChannels[t][pos] * g
                    sumR += rightChannels[t][pos] * g
                }
            }
            sumL *= mGain
            sumR *= mGain
            outL[i] = sumL
            outR[i] = sumR
            let absSample = max(abs(sumL), abs(sumR))
            if absSample > localPeak { localPeak = absSample }
            pos += 1
            if pos >= total { pos = 0 }
        }
        self.cursor = pos
        if localPeak > self.peak { self.peak = localPeak }
        lock.unlock()
    }
}

@MainActor
final class AuditionMixer: ObservableObject {
    @Published var playing = false
    @Published var masterGain: Float = 1.0 {
        didSet { applyLevels() }
    }
    @Published var playheadSeconds: Double = 0
    @Published var windowDurationSeconds: Double = 0
    @Published var peakLevel: Float = 0
    @Published var tracks: [AuditionTrack] = [] {
        didSet { applyLevels() }
    }

    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private let renderState = MixerRenderState()
    private var sampleRate: Double = 44100
    private var meterTimer: Timer?

    /// Exclusive solo (click a track title to A/B instantly).
    func solo(_ id: UUID) {
        for index in tracks.indices {
            tracks[index].solo = tracks[index].id == id
            if tracks[index].solo { tracks[index].muted = false }
        }
    }

    /// Exclusive solo by 0-based track index (supports 1–9 keyboard shortcuts).
    func soloByIndex(_ index: Int) {
        guard tracks.indices.contains(index) else { return }
        solo(tracks[index].id)
    }

    /// Clear all solos/mutes so all stems sum cleanly together at unity gain.
    func clearSoloAndMute() {
        for index in tracks.indices {
            tracks[index].solo = false
            tracks[index].muted = false
        }
    }

    /// Reset all track gains, phase inversions, solos, mutes, and master gain to unity.
    func resetMix() {
        masterGain = 1.0
        for index in tracks.indices {
            tracks[index].gain = 1.0
            tracks[index].inverted = false
            tracks[index].solo = false
            tracks[index].muted = false
        }
    }

    private func applyLevels() {
        let anySolo = tracks.contains(where: \.solo)
        // True unity-gain stem summing (no 1/N attenuation drop when combining stems!).
        let gains = tracks.map { $0.signedLevel(anySolo: anySolo) }
        renderState.updateLevels(signedGains: gains, masterGain: masterGain)
    }

    func seek(relativeSeconds: Double) {
        let frame = Int((max(0, relativeSeconds) * sampleRate).rounded())
        renderState.seek(frame: frame)
        playheadSeconds = max(0, min(relativeSeconds, windowDurationSeconds))
    }

    func play(start: Double, duration: Double = AuditionAudio.maxLiveWindowSeconds) throws {
        stop()
        AudioPreviewPlayer.stopAll()
        guard let firstURL = tracks.first?.url else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let durations = try tracks.map { try AuditionAudio.duration($0.url) }
        guard let shortest = durations.min(), shortest > start else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let firstFile = try AVAudioFile(forReading: firstURL)
        let targetRate = firstFile.processingFormat.sampleRate
        self.sampleRate = targetRate

        let span = min(duration, shortest - start)
        let buffers = try tracks.map {
            try AuditionAudio.stereoBuffer(
                $0.url,
                start: start,
                duration: span,
                targetRate: targetRate,
                maxSeconds: AuditionAudio.maxLiveWindowSeconds
            )
        }
        let minFrames = buffers.map { Int($0.frameLength) }.min() ?? 0
        guard minFrames > 0,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: targetRate,
                channels: 2,
                interleaved: false
              )
        else { throw CocoaError(.fileReadCorruptFile) }

        let anySolo = tracks.contains(where: \.solo)
        let signedGains = tracks.map { $0.signedLevel(anySolo: anySolo) }
        renderState.configure(buffers: buffers, signedGains: signedGains, masterGain: masterGain)
        windowDurationSeconds = Double(minFrames) / targetRate
        playheadSeconds = 0

        let state = renderState
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            state.render(frameCount: Int(frameCount), outL: outL, outR: outR)
            return noErr
        }

        let engine = AVAudioEngine()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
        self.engine = engine
        self.sourceNode = node
        playing = true

        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playing else { return }
                let t = self.renderState.telemetry()
                self.playheadSeconds = Double(t.frame) / self.sampleRate
                self.peakLevel = t.peak
            }
        }
    }

    func stop() {
        meterTimer?.invalidate()
        meterTimer = nil
        engine?.stop()
        if let node = sourceNode {
            engine?.detach(node)
        }
        engine = nil
        sourceNode = nil
        playing = false
        peakLevel = 0
    }
}
