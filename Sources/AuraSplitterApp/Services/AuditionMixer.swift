import AVFoundation
import Foundation

struct AuditionTrack: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
    var gain: Float = 1
    var muted = false
    var solo = false

    func level(anySolo: Bool) -> Float {
        muted || (anySolo && !solo) ? 0 : gain
    }
}

enum AuditionAudio {
    static let seconds: Double = 30

    static func duration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    static func buffer(_ url: URL, start: Double, duration: Double) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let offset = AVAudioFramePosition(max(start, 0) * rate)
        let length = min(file.length - offset, AVAudioFramePosition(min(seconds, duration) * rate))
        guard length > 0,
            let result = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(length))
        else { throw CocoaError(.fileReadCorruptFile) }
        file.framePosition = offset
        try file.read(into: result)
        guard result.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    static func excerpt(_ source: URL, start: Double, to output: URL) throws {
        let samples = try buffer(source, start: start, duration: seconds)
        let file = try AVAudioFile(forWriting: output, settings: samples.format.settings)
        try file.write(from: samples)
    }
}

@MainActor
final class AuditionMixer: ObservableObject {
    @Published var playing = false
    @Published var tracks: [AuditionTrack] = [] {
        didSet { applyLevels() }
    }
    private var engine: AVAudioEngine?
    private var nodes: [AVAudioPlayerNode] = []

    func solo(_ id: UUID) {
        for index in tracks.indices {
            tracks[index].solo = tracks[index].id == id
            if tracks[index].solo { tracks[index].muted = false }
        }
    }

    private func applyLevels() {
        let anySolo = tracks.contains(where: \.solo)
        let levels = tracks.map { $0.level(anySolo: anySolo) }
        let headroom = max(1, levels.reduce(0, +))
        for (node, level) in zip(nodes, levels) {
            node.volume = level / headroom
        }
    }

    func play(start: Double) throws {
        stop()
        AudioPreviewPlayer.stopAll()
        let engine = AVAudioEngine()
        self.engine = engine
        do {
            let durations = try tracks.map { try AuditionAudio.duration($0.url) }
            guard let shortest = durations.min(), shortest > start else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for track in tracks {
                let audio = try AuditionAudio.buffer(track.url, start: start, duration: shortest - start)
                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: audio.format)
                node.scheduleBuffer(audio, at: nil, options: .loops)
                nodes.append(node)
            }
            applyLevels()
            try engine.start()
            let time = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1))
            for node in nodes { node.play(at: time) }
            playing = true
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        for node in nodes { node.stop() }
        engine?.stop()
        engine = nil
        nodes.removeAll()
        playing = false
    }
}
