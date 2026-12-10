import AppKit
@preconcurrency import AVFoundation
import AVKit
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class EditorModel {
    let source: URL
    private let settings: AppSettings
    let player: AVPlayer
    private(set) var range: ClipRange?
    private(set) var isExporting = false
    private(set) var exportProgress = 0.0
    private(set) var copied = false
    private(set) var currentTime: Double = 0
    private(set) var isPlaying = false
    private(set) var sourceSize = CGSize.zero
    private(set) var originalFrameRate = 60
    private(set) var outputWidth = 0
    private(set) var outputHeight = 0
    private(set) var frameRate = 60
    private(set) var hoverTime: Double?
    private(set) var thumbnail: NSImage?
    private(set) var isResizingRange = false
    var format: ExportFormat = .mp4 {
        didSet {
            player.isMuted = muted || format == .gif
            copied = false
            if originalFrameRate > 0 {
                frameRate = min(maximumFrameRate, savedFrameRate)
            }
        }
    }
    var muted = false {
        didSet {
            player.isMuted = muted || format == .gif
            copied = false
        }
    }
    var errorMessage: String?

    @ObservationIgnored weak var playerView: AVPlayerView?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var activeExportID: UUID?
    private(set) var fullDuration: Double = 0
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    private var isClosed = false
    private var isWindowFocused = true
    private var resumePlaybackOnFocus = false
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var isSeeking = false

    init(source: URL, settings: AppSettings = .shared) {
        self.source = source
        self.settings = settings
        player = AVPlayer(url: source)
    }

    var canExport: Bool { !isClosed && range != nil && !isExporting }
    private var filename: String { source.deletingPathExtension().lastPathComponent + "." + format.fileExtension }
    var maximumFrameRate: Int { min(originalFrameRate, 60) }
    private var savedFrameRate: Int {
        let saved = UserDefaults.standard.integer(forKey: "export-fps-\(format.rawValue)")
        return saved > 0 ? saved : (format == .gif ? 15 : 60)
    }

    func setWidth(_ width: Int) {
        guard sourceSize.width > 0 else { return }
        let ratio = sourceSize.width / sourceSize.height
        outputWidth = min(Int(sourceSize.width), max(max(1, Int(ceil(ratio))), width))
        outputHeight = Int(ratio > 1 ? ceil(Double(outputWidth) / ratio) : floor(Double(outputWidth) / ratio))
        copied = false
    }

    func setHeight(_ height: Int) {
        guard sourceSize.height > 0 else { return }
        let ratio = sourceSize.width / sourceSize.height
        outputHeight = min(Int(sourceSize.height), max(max(1, Int(ceil(1 / ratio))), height))
        outputWidth = Int(ratio > 1 ? floor(Double(outputHeight) * ratio) : ceil(Double(outputHeight) * ratio))
        copied = false
    }

    func setFrameRate(_ value: Int) {
        frameRate = min(maximumFrameRate, max(min(5, maximumFrameRate), value))
        copied = false
    }

    func load(autoPlay: Bool = true) async {
        guard !isClosed, range == nil else { return }
        do {
            guard let asset = player.currentItem?.asset else { throw ExportError.missingVideo }
            fullDuration = try await asset.load(.duration).seconds
            guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw ExportError.missingVideo }
            let naturalSize = try await video.load(.naturalSize)
            let transform = try await video.load(.preferredTransform)
            let oriented = CGRect(origin: .zero, size: naturalSize).applying(transform)
            sourceSize = CGSize(width: abs(oriented.width), height: abs(oriented.height))
            outputWidth = Int(sourceSize.width.rounded())
            outputHeight = Int(sourceSize.height.rounded())
            originalFrameRate = max(1, Int((try await video.load(.nominalFrameRate)).rounded()))
            frameRate = min(maximumFrameRate, savedFrameRate)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            guard !isClosed else { return }
            let mix = AVMutableAudioMix()
            mix.inputParameters = audio.map { track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(1, at: .zero)
                return parameters
            }
            player.currentItem?.audioMix = mix
            range = try ClipRange(start: 0, end: fullDuration)
            updatePlaybackBounds()
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
                let seconds = time.seconds
                Task { @MainActor in
                    guard let self, !self.isClosed, !self.isSeeking, !self.isResizingRange else { return }
                    self.currentTime = seconds
                }
            }
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isPlaying, let range = self.range else { return }
                    self.seek(to: range.start)
                }
            }
            if autoPlay {
                if isWindowFocused { togglePlayback() }
                else { resumePlaybackOnFocus = true }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func togglePlayback() {
        guard !isClosed, !isExporting, let range else { return }
        if isPlaying {
            pausePlayback()
        } else {
            isPlaying = true
            if currentTime < range.start || currentTime >= range.end - 1.0 / 600 { seek(to: range.start) }
            if !isSeeking { player.play() }
        }
    }

    func pausePlayback() {
        isPlaying = false
        player.pause()
    }

    func windowFocusChanged(isFocused: Bool) {
        guard isWindowFocused != isFocused else { return }
        isWindowFocused = isFocused
        if isFocused {
            if resumePlaybackOnFocus && !isPlaying { togglePlayback() }
            resumePlaybackOnFocus = false
        } else {
            resumePlaybackOnFocus = isPlaying
            pausePlayback()
        }
    }

    func seek(to time: Double) {
        guard let range else { return }
        let target = min(max(time, range.start), max(range.start, range.end - 1.0 / 600))
        player.pause()
        seekGeneration += 1
        let generation = seekGeneration
        isSeeking = true
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, !self.isClosed, self.seekGeneration == generation else { return }
                self.isSeeking = false
                guard finished else { self.pausePlayback(); return }
                if self.isPlaying, self.isWindowFocused { self.player.play() }
            }
        }
    }

    func beginDragging() {
        hideThumbnail()
        isResizingRange = true
        pausePlayback()
    }

    func endDragging() {
        isResizingRange = false
        hideThumbnail()
        if !isPlaying { togglePlayback() }
    }

    func showThumbnail(at fraction: Double) {
        guard range != nil else { return }
        let time = min(1, max(0, fraction)) * fullDuration
        if let hoverTime, abs(time - hoverTime) < 0.05 { return }
        hoverTime = time
        thumbnailTask?.cancel()
        thumbnailTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(40))
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 264, height: 152)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let result = try await generator.image(at: CMTime(seconds: min(time, fullDuration - 1.0 / 600), preferredTimescale: 600))
                try Task.checkCancellation()
                thumbnail = NSImage(cgImage: result.image, size: .zero)
            } catch {}
        }
    }

    func hideThumbnail() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        hoverTime = nil
        thumbnail = nil
    }

    func updateTrim(start: Double? = nil, end: Double? = nil) {
        guard !isExporting, let previous = range else { return }
        let gap = min(1.0 / 60, fullDuration)
        let lower = start.map { min(max(0, $0), previous.end - gap) } ?? previous.start
        let upper = end.map { min(max(lower + gap, $0), fullDuration) } ?? previous.end
        guard let updated = try? ClipRange(start: lower, end: upper) else { return }
        range = updated
        copied = false
        updatePlaybackBounds()
        seek(to: start != nil ? updated.start : updated.end)
        if isResizingRange {
            hoverTime = start != nil ? updated.start : updated.end
        }
    }

    private func updatePlaybackBounds() {
        guard let range else { return }
        player.currentItem?.reversePlaybackEndTime = range.timeRange.start
        player.currentItem?.forwardPlaybackEndTime = range.timeRange.end
    }

    func save() async {
        guard canExport, let window = playerView?.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        panel.nameFieldStringValue = filename
        panel.directoryURL = settings.exportDirectory
        guard await panel.beginSheetModal(for: window) == .OK, let destination = panel.url else { return }
        beginExport(to: destination, copy: false)
    }

    func copy() {
        guard canExport else { return }
        let directory = URL.temporaryDirectory.appending(path: "Kapp/Clipboard/\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            beginExport(to: directory.appending(path: filename), copy: true)
        } catch { errorMessage = error.localizedDescription }
    }

    private func beginExport(to destination: URL, copy: Bool) {
        guard canExport, let range else { return }
        guard destination.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL else {
            errorMessage = ExportError.replacesOriginal.localizedDescription
            return
        }
        isExporting = true
        exportProgress = 0
        let exportID = UUID()
        activeExportID = exportID
        let reportProgress: @MainActor @Sendable (Double) -> Void = { [weak self] value in
            guard let self, !self.isClosed, self.activeExportID == exportID else { return }
            self.exportProgress = max(self.exportProgress, min(0.99, max(0, value)))
        }
        copied = false
        pausePlayback()
        let muted = muted
        let format = format
        let settings = VideoExportSettings(width: outputWidth, height: outputHeight, frameRate: frameRate)
        UserDefaults.standard.set(frameRate, forKey: "export-fps-\(format.rawValue)")
        exportTask = Task {
            // Export beside the destination, then replace it only after successful completion.
            let staging = destination.deletingLastPathComponent().appending(path: ".kapp-\(UUID().uuidString).\(format.fileExtension)")
            defer {
                try? FileManager.default.removeItem(at: staging)
                isExporting = false
                exportTask = nil
                activeExportID = nil
            }
            do {
                switch format {
                case .mp4:
                    try await RecordingExporter.exportMP4(source: source, range: range, muted: muted, settings: settings, to: staging, onProgress: reportProgress)
                case .gif:
                    try await GIFExporter.export(source: source, range: range, settings: settings, to: staging, onProgress: reportProgress)
                }
                try Task.checkCancellation()
                if FileManager.default.fileExists(atPath: destination.path()) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: destination)
                }
                if copy {
                    try RecordingClipboard.copy(file: destination, format: format)
                    copied = true
                }
                exportProgress = 1
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    func cancelExport() { exportTask?.cancel() }

    @discardableResult
    func close() -> Task<Void, Never> {
        if let closeTask { return closeTask }
        isClosed = true
        let pendingExport = exportTask
        let pendingThumbnail = thumbnailTask
        hideThumbnail()
        cancelExport()
        pausePlayback()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player.replaceCurrentItem(with: nil)
        let task = Task {
            await pendingExport?.value
            await pendingThumbnail?.value
        }
        closeTask = task
        return task
    }
}
