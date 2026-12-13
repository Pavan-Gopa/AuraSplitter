import AppKit
import AVFoundation
import Foundation

enum FileHelpers {
    static func reveal(path: String) {
        NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
    }

    static func open(path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    static func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    static func readTrailingText(path: String, maxBytes: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer {
            try? handle.close()
        }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        let byteCount = UInt64(max(0, maxBytes))
        let offset = fileSize > byteCount ? fileSize - byteCount : 0
        try? handle.seek(toOffset: offset)
        let data = handle.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }

    static func exportText(_ text: String, suggestedFilename: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func formattedBytes(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    /// RAM sizes: 1024-based so 32 GiB physical reads as "32 GB" (Apple marketing),
    /// not ~34.36 GB from decimal (1000-based) file-style formatting.
    static func formattedMemoryBytes(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .memory
        return formatter.string(fromByteCount: Int64(bytes))
    }

    static func formattedDuration(_ seconds: Double) -> String {
        let totalSeconds = max(0, Int(seconds.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainingSeconds = totalSeconds % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m \(remainingSeconds)s"
        }
        if minutes > 0 {
            return "\(minutes)m \(remainingSeconds)s"
        }
        return "\(remainingSeconds)s"
    }

    static func formattedDurationWithRawSeconds(_ seconds: Double) -> String {
        "\(formattedDuration(seconds)) (\(String(format: "%.1f", seconds))s)"
    }

    static func formattedTimestamp(_ seconds: Double) -> String {
        let totalSeconds = max(0, Int(seconds.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainingSeconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%d:%02d", minutes, remainingSeconds)
    }
}

final class StemPreviewPlayer: ObservableObject {
    @Published var playingPath: String?

    private var player: AVAudioPlayer?

    func toggle(path: String) {
        if playingPath == path {
            stop()
            return
        }

        stop()
        let url = URL(fileURLWithPath: path)
        guard let nextPlayer = try? AVAudioPlayer(contentsOf: url) else { return }
        player = nextPlayer
        playingPath = path
        nextPlayer.play()

        DispatchQueue.main.asyncAfter(deadline: .now() + nextPlayer.duration) { [weak self] in
            if self?.playingPath == path {
                self?.playingPath = nil
            }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingPath = nil
    }
}

final class AudioPreviewPlayer: NSObject, ObservableObject {
    @Published var playingPath: String?
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false
    @Published var volume: Double = 1

    private static let registryLock = NSLock()
    private static let livePlayers = NSHashTable<AudioPreviewPlayer>.weakObjects()

    private lazy var engine = AVAudioEngine()
    private lazy var playerNode = AVAudioPlayerNode()
    private lazy var gainNode = AVAudioUnitEQ(numberOfBands: 0)
    private var isGraphAttached = false
    private var hasConnectedGraph = false
    private var connectedFormat: AVAudioFormat?
    private var configObserver: NSObjectProtocol?
    private var audioFile: AVAudioFile?
    private var timer: Timer?
    private var playbackStartDate: Date?
    private var playbackStartTime: Double = 0
    private var completionToken = UUID()

    override init() {
        super.init()
        Self.registryLock.lock()
        Self.livePlayers.add(self)
        Self.registryLock.unlock()
    }

    deinit {
        timer?.invalidate()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if isGraphAttached {
            playerNode.stop()
            engine.stop()
        }
    }

    /// Stops or pauses all active AudioPreviewPlayer instances except `keeper` so two players never overlap.
    static func stopAll(except keeper: AudioPreviewPlayer? = nil) {
        registryLock.lock()
        let players = livePlayers.allObjects
        registryLock.unlock()

        for player in players where player !== keeper {
            if Thread.isMainThread {
                player.silenceForExclusivity()
            } else {
                DispatchQueue.main.async {
                    player.silenceForExclusivity()
                }
            }
        }
    }

    func toggle(path: String) {
        if playingPath != path {
            load(path: path)
        }

        guard audioFile != nil else { return }
        if isPlaying {
            pause()
        } else {
            playFromCurrentTime()
        }
    }

    func seek(path: String, time: Double) {
        let wasPlaying = isPlaying
        if playingPath != path {
            load(path: path)
        }
        guard audioFile != nil else { return }
        let clamped = min(max(0, time), duration)
        currentTime = clamped
        playbackStartTime = clamped
        // Reset wall-clock so live UI time matches the new position even mid-playback.
        playbackStartDate = wasPlaying ? Date() : nil
        if wasPlaying {
            playFromCurrentTime()
        }
    }

    /// Load a file for scrubbing without starting playback.
    func prepare(path: String) {
        if playingPath == path, audioFile != nil { return }
        let previousVolume = volume
        load(path: path)
        // load() resets volume path only via gain node; restore level.
        setVolume(previousVolume)
    }

    func setVolume(_ nextVolume: Double) {
        volume = AudioPreviewVolume.clamp(nextVolume)
        applyVolume()
    }

    func stop() {
        completionToken = UUID()
        resetAudioEngineState()
        audioFile = nil
        playingPath = nil
        currentTime = 0
        duration = 0
        isPlaying = false
        playbackStartDate = nil
        playbackStartTime = 0
        stopTimer()
    }

    private func silenceForExclusivity() {
        if isPlaying {
            pause()
        } else if isGraphAttached {
            completionToken = UUID()
            resetAudioEngineState()
            stopTimer()
        }
    }

    private func pause() {
        currentTime = currentPlaybackTime()
        playbackStartTime = currentTime
        playbackStartDate = nil
        completionToken = UUID()
        resetAudioEngineState()
        isPlaying = false
        stopTimer()
    }

    private func resetAudioEngineState() {
        guard isGraphAttached else { return }
        playerNode.stop()
        playerNode.reset()
        gainNode.reset()
        if engine.isRunning {
            engine.stop()
        }
    }

    private func configureGraphIfNeeded(for format: AVAudioFormat) {
        // AVAudioUnitEQ supports mono/stereo directly; fall back to nil for multi-channel files.
        let targetFormat: AVAudioFormat? = (format.channelCount == 1 || format.channelCount == 2) ? format : nil

        if !isGraphAttached {
            engine.attach(playerNode)
            engine.attach(gainNode)
            isGraphAttached = true
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.hasConnectedGraph = false
                self.connectedFormat = nil
                if self.isPlaying {
                    self.pause()
                }
            }
        }

        let needsReconnect = !hasConnectedGraph || connectedFormat != targetFormat
        guard needsReconnect else { return }

        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(gainNode)
        engine.connect(playerNode, to: gainNode, format: targetFormat)
        engine.connect(gainNode, to: engine.mainMixerNode, format: targetFormat)
        connectedFormat = targetFormat
        hasConnectedGraph = true
        applyVolume()
    }

    private func load(path: String) {
        stop()
        let url = URL(fileURLWithPath: path)
        guard let nextFile = try? AVAudioFile(forReading: url) else { return }
        audioFile = nextFile
        playingPath = path
        duration = Double(nextFile.length) / nextFile.processingFormat.sampleRate
        currentTime = 0
        playbackStartTime = 0
    }

    private func playFromCurrentTime() {
        guard let audioFile else { return }
        Self.stopAll(except: self)
        completionToken = UUID()
        let token = completionToken
        let sampleRate = audioFile.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition(min(max(0, playbackStartTime), duration) * sampleRate)
        let remainingFrames = max(0, audioFile.length - startFrame)
        guard remainingFrames > 0 else {
            currentTime = duration
            isPlaying = false
            return
        }

        configureGraphIfNeeded(for: audioFile.processingFormat)
        playerNode.stop()
        playerNode.reset()
        gainNode.reset()
        playerNode.scheduleSegment(
            audioFile,
            startingFrame: startFrame,
            frameCount: AVAudioFrameCount(remainingFrames),
            at: nil
        ) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.completionToken == token, self.isPlaying else { return }
                self.currentTime = self.duration
                self.playbackStartTime = self.duration
                self.playbackStartDate = nil
                self.isPlaying = false
                self.stopTimer()
            }
        }

        do {
            if !engine.isRunning {
                try engine.start()
            }
            playbackStartDate = Date()
            playerNode.play()
            isPlaying = true
            startTimer()
        } catch {
            isPlaying = false
            stopTimer()
        }
    }

    private func currentPlaybackTime() -> Double {
        guard isPlaying, let playbackStartDate else { return currentTime }
        return min(duration, playbackStartTime + Date().timeIntervalSince(playbackStartDate))
    }

    private func applyVolume() {
        guard isGraphAttached else { return }
        if volume <= 0.001 {
            gainNode.globalGain = -96
        } else {
            gainNode.globalGain = Float(20 * log10(volume))
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.currentTime = self.currentPlaybackTime()
            if self.currentTime >= self.duration {
                self.isPlaying = false
                self.stopTimer()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
