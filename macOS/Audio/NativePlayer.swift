import AVFoundation
import Foundation

// Completion handlers need no reference to the interleaved sample storage.
struct PlaybackProgress: Sendable {
    let endFrame: Int64
    let title: String?
}

final class NativePlayer: @unchecked Sendable {
    private let timeline: PlaybackTimeline
    private let queue = DispatchQueue(label: "ApolloLiveRadio.playback")
    private let modeLock = NSLock()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false
    )!
    private var timer: DispatchSourceTimer?
    private var pendingBuffers = 0
    private var generation: UInt64 = 0
    private var running = false
    private var mode: MonitoringMode = .restored
    private var playbackHandler: ((PlaybackProgress) -> Void)?
    private let metricsLock = NSLock()
    private var underrunCount = 0
    private var hasScheduledAudio = false

    var renderUnderruns: Int {
        metricsLock.lock()
        defer { metricsLock.unlock() }
        return underrunCount
    }

    init(timeline: PlaybackTimeline) {
        self.timeline = timeline
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    func start() throws {
        try queue.sync {
            guard !running else { return }
            generation &+= 1
            pendingBuffers = 0
            hasScheduledAudio = false
            engine.prepare()
            try engine.start()
            running = true
            player.play()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.scheduleNext() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async {
            guard self.running else { return }
            self.generation &+= 1
            self.running = false
            self.timer?.cancel()
            self.timer = nil
            self.player.stop()
            self.engine.stop()
            self.pendingBuffers = 0
            self.hasScheduledAudio = false
        }
    }

    func setMode(_ value: MonitoringMode) {
        modeLock.lock()
        mode = value
        modeLock.unlock()
    }

    func setPlaybackHandler(_ handler: @escaping @Sendable (PlaybackProgress) -> Void) {
        queue.async {
            self.playbackHandler = handler
        }
    }

    func setVolume(_ value: Float) {
        queue.async {
            self.player.volume = max(0, min(1, value))
        }
    }

    private func scheduleNext() {
        guard running, hasScheduledAudio || timeline.readyForLocalPlayback else { return }
        modeLock.lock()
        let currentMode = mode
        modeLock.unlock()
        while pendingBuffers < 3 {
            guard let read = timeline.read(maximumFrames: 4410, mode: currentMode) else {
                if pendingBuffers == 0 && hasScheduledAudio {
                    metricsLock.lock()
                    hasScheduledAudio = false
                    underrunCount += 1
                    metricsLock.unlock()
                }
                break
            }
            let frameCount = read.samples.count / 2
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: UInt32(frameCount)
            ) else { break }
            buffer.frameLength = UInt32(frameCount)
            guard let channelData = buffer.floatChannelData else { break }
            read.samples.withUnsafeBufferPointer { samples in
                for channel in 0..<2 {
                    for frame in 0..<frameCount {
                        channelData[channel][frame] = samples[frame * 2 + channel]
                    }
                }
            }
            let progress = PlaybackProgress(endFrame: read.startFrame + Int64(frameCount), title: read.title)
            let scheduledGeneration = generation
            pendingBuffers += 1
            hasScheduledAudio = true
            player.scheduleBuffer(buffer) {
                self.queue.async {
                    guard self.generation == scheduledGeneration else { return }
                    self.pendingBuffers = max(0, self.pendingBuffers - 1)
                    self.playbackHandler?(progress)
                }
            }
        }
    }
}
