import AVKit
import Combine
import ImageIO
import MemeDockBridge
import Observation
import SwiftUI

/// Owns playback observation, smooth 30 Hz playhead tracking, seamless looping
/// within `[lower, upper]`, speed control, and unified preview for videos (AVPlayer),
/// animated images (CGImageSource), and static images (NSImage).
/// Automatically pauses when the app leaves the foreground or the window is hidden.
@MainActor @Observable
final class CreatorPlayer {
    enum Mode: Equatable {
        case none
        case video
        case animatedImage
        case staticImage
    }

    let player = AVPlayer()
    private(set) var mode: Mode = .none
    private(set) var position = 0.0
    private(set) var playing = false
    private(set) var available = true
    private(set) var currentImage: NSImage?

    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var lifecycleObservers: Set<AnyCancellable> = []
    @ObservationIgnored private var desiredTime: Double?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lower = 0.0
    @ObservationIgnored private var upper = 0.0
    @ObservationIgnored private var totalDuration = 0.0
    @ObservationIgnored private var playbackRate = 1.0

    // Animated image frame state (bounded: decodes only one CGImage at a time)
    @ObservationIgnored private var imageSource: CGImageSource?
    @ObservationIgnored private var frameEndTimes: [Double] = []
    @ObservationIgnored private var currentFrameIndex = -1
    @ObservationIgnored private var imageLoopTask: Task<Void, Never>?

    init() {
        let center = NotificationCenter.default
        center.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in self?.pause() }
            .store(in: &lifecycleObservers)
        center.publisher(for: NSApplication.didHideNotification)
            .sink { [weak self] _ in self?.pause() }
            .store(in: &lifecycleObservers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.pause() }
            .store(in: &lifecycleObservers)
    }

    func setWindowVisible(_ visible: Bool) {
        if !visible { pause() }
    }

    func setRate(_ rate: Double) {
        playbackRate = max(0.5, min(4.0, rate))
        if mode == .video && playing {
            player.rate = Float(playbackRate)
        }
    }

    func load(path: String, kind: CreatorSourceKind, mime: String, duration: Double, end: Double) {
        clear()
        totalDuration = max(0, duration)
        switch kind {
        case .staticImage:
            mode = .staticImage
            currentImage = NSImage(contentsOfFile: path)
            available = currentImage != nil
            return
        case .animatedImage:
            mode = .animatedImage
            let url = URL(fileURLWithPath: path)
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let count = CGImageSourceGetCount(src)
                if count > 0 {
                    imageSource = src
                    var ends: [Double] = []
                    ends.reserveCapacity(count)
                    var cursor = 0.0
                    for i in 0..<count {
                        cursor += Self.frameDelay(source: src, index: i)
                        ends.append(cursor)
                    }
                    frameEndTimes = ends
                    if totalDuration <= 0, let last = ends.last {
                        totalDuration = last
                    }
                    available = true
                    setRange(start: 0, end: min(end, totalDuration))
                    renderAnimatedFrame(at: 0)
                    return
                }
            }
            available = false
            return
        case .video:
            mode = .video
            let asset = AVURLAsset(url: URL(fileURLWithPath: path), options: [AVURLAssetOverrideMIMETypeKey: mime])
            let item = AVPlayerItem(asset: asset)
            player.replaceCurrentItem(with: item)
            let token = generation
            Task { [weak self] in
                let playable = (try? await asset.load(.isPlayable)) ?? false
                guard let self, token == self.generation else { return }
                self.available = playable
            }
            setRange(start: 0, end: end)
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playing else { return }
                    self.loopToStart()
                }
            }
            observer = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 30),
                queue: .main
            ) { [weak self] time in
                Task { @MainActor in
                    guard let self else { return }
                    let seconds = time.seconds
                    if seconds.isFinite && !self.seeking {
                        self.position = seconds
                    }
                    if self.playing && !self.seeking && seconds >= self.upper - 0.025 {
                        self.loopToStart()
                    }
                }
            }
        }
    }

    func setRange(start: Double, end: Double) {
        lower = start
        upper = end
        if position < start || position > end {
            seek(start)
        }
    }

    func seek(_ seconds: Double) {
        let clamped = max(0, totalDuration > 0 ? min(totalDuration, seconds) : seconds)
        switch mode {
        case .staticImage, .none:
            position = 0
            return
        case .animatedImage:
            position = clamped
            if available {
                renderAnimatedFrame(at: clamped)
            }
            return
        case .video:
            guard available else {
                position = clamped
                return
            }
            desiredTime = clamped
            position = clamped
            chaseSeek()
        }
    }

    func step(by delta: Double) {
        guard mode == .video || mode == .animatedImage else { return }
        pause()
        seek(position + delta)
    }

    private func loopToStart() {
        guard available, playing else { return }
        if mode == .animatedImage {
            position = lower
            renderAnimatedFrame(at: lower)
            return
        }
        desiredTime = lower
        position = lower
        chaseSeek(resumeAfter: true)
    }

    private func chaseSeek(resumeAfter: Bool = false) {
        guard !seeking, let seconds = desiredTime, player.currentItem != nil else { return }
        desiredTime = nil
        seeking = true
        let token = generation
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 1000),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, token == self.generation else { return }
                self.seeking = false
                if resumeAfter && self.playing && self.player.rate == 0 {
                    self.player.rate = Float(self.playbackRate)
                }
                self.chaseSeek(resumeAfter: resumeAfter)
            }
        }
    }

    func toggle() {
        guard available, mode == .video || mode == .animatedImage else { return }
        if playing {
            pause()
        } else {
            if position >= upper - 0.025 || position < lower {
                seek(lower)
            }
            playing = true
            if mode == .video {
                player.rate = Float(playbackRate)
            } else if mode == .animatedImage {
                startAnimatedImageLoop()
            }
        }
    }

    func pause() {
        imageLoopTask?.cancel()
        imageLoopTask = nil
        player.pause()
        playing = false
    }

    func clear() {
        generation += 1
        pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player.replaceCurrentItem(with: nil)
        imageSource = nil
        frameEndTimes = []
        currentFrameIndex = -1
        currentImage = nil
        mode = .none
        desiredTime = nil
        seeking = false
        position = 0
        totalDuration = 0
        playbackRate = 1.0
        available = true
    }

    private func startAnimatedImageLoop() {
        imageLoopTask?.cancel()
        let token = generation
        imageLoopTask = Task { [weak self] in
            var lastTick = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, token == self.generation, self.playing else { break }
                let now = ContinuousClock.now
                let elapsed = lastTick.duration(to: now)
                lastTick = now
                let dt = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                var next = self.position + dt * self.playbackRate
                if next >= self.upper || next < self.lower {
                    next = self.lower
                }
                self.position = next
                self.renderAnimatedFrame(at: next)
            }
        }
    }

    private func renderAnimatedFrame(at seconds: Double) {
        guard let imageSource, !frameEndTimes.isEmpty else { return }
        let idx = frameEndTimes.firstIndex(where: { $0 > seconds }) ?? (frameEndTimes.count - 1)
        guard idx != currentFrameIndex || currentImage == nil else { return }
        currentFrameIndex = idx
        if let cgImage = CGImageSourceCreateImageAtIndex(imageSource, idx, nil) {
            currentImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
    }

    private static func frameDelay(source: CGImageSource, index: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        for (dictKey, unclampedKey, clampedKey) in [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
        ] {
            if let dict = props[dictKey] as? [CFString: Any] {
                if let val = dict[unclampedKey] as? Double, val > 0.001 { return val }
                if let val = dict[clampedKey] as? Double, val > 0.001 { return val }
            }
        }
        return 0.1
    }
}

struct CreatorVideoPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        view.player = player
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}
