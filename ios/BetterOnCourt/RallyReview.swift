import SwiftUI
import Photos
import CoreImage
import Charts
import FirebaseFirestore
import AVKit
import AVFoundation
import FirebaseAuth
import FirebaseStorage

enum Club {
    static let buttonInk = Color(red: 21/255, green: 40/255, blue: 34/255)
    static let page = Color(red: 16/255, green: 26/255, blue: 22/255)
    static let screenBackground = Color(red: 0.05, green: 0.06, blue: 0.085)
    static let card = Color(red: 24/255, green: 38/255, blue: 31/255)
    static let line = Color(red: 52/255, green: 72/255, blue: 61/255)
    static let lime = Color(red: 211/255, green: 252/255, blue: 120/255)
    static let gold = Color(red: 243/255, green: 189/255, blue: 106/255)
    static let uploadFill = LinearGradient(
        colors: [Color(red: 1, green: 239/255, blue: 198/255), gold],
        startPoint: .top, endPoint: .bottom
    )
    static let muted = Color(red: 172/255, green: 187/255, blue: 177/255)
}
enum ClipWatermark {
    static func composition(for asset: AVAsset, logo: CGImage) async throws -> AVVideoComposition {
        let mark = CIImage(cgImage: logo)
        return try await AVVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
            let frame = request.sourceImage
            let bounds = frame.extent
            let width = min(bounds.width * 0.24, bounds.height * 0.32)
            let scale = width / mark.extent.width
            let inset = min(bounds.width, bounds.height) * 0.035
            let transform = CGAffineTransform(translationX: bounds.maxX - inset - width,
                                              y: bounds.minY + inset).scaledBy(x: scale, y: scale)
            let overlay = mark.transformed(by: transform)
            request.finish(with: overlay.composited(over: frame).cropped(to: bounds), context: nil)
        })
    }

    static func export(_ asset: AVAsset, range: CMTimeRange? = nil, to url: URL) async throws {
        guard let logo = UIImage(named: "RallyticsWordmark")?.cgImage,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw URLError(.cannotCreateFile)
        }
        session.videoComposition = try await composition(for: asset, logo: logo)
        if let range { session.timeRange = range }
        session.outputURL = url
        session.outputFileType = .mov
        await session.export()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw session.error ?? URLError(.cannotCreateFile)
        }
    }
}

private struct MatchPlayerSideKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var matchPlayerSide: String? {
        get { self[MatchPlayerSideKey.self] }
        set { self[MatchPlayerSideKey.self] = newValue }
    }
}

func sideColor(_ side: String?, playerSide: String?) -> Color {
    guard side == "A" || side == "B" else { return Club.muted }
    guard playerSide == "A" || playerSide == "B" else { return side == "B" ? Club.lime : .white }
    return side == playerSide ? Club.lime : .white
}

func matchRole(_ side: String, playerSide: String?) -> String {
    guard playerSide == "A" || playerSide == "B" else { return String(localized: "Side \(side)") }
    return playerSide == side ? String(localized: "You") : String(localized: "Opponent")
}

func points(_ values: [Int]) -> String { values.map(String.init).joined(separator: " – ") }
func clock(_ seconds: Double) -> String {
    let s = Int(max(0, seconds.isFinite ? seconds : 0))
    return String(format: "%d:%02d", s / 60, s % 60)
}
struct SavedMatch: Codable {
    let name, storagePath: String
    let durationSeconds: Double
    let review: Review
}
struct Review: Codable {
    var suggestedSide: String? = nil
    let players: [String:String]
    let rallies: [RecordedRally]
    let score, initial: [Int]
}
struct RecordedRally: Codable {
    let start, end: Double
    let score: [Int]
    let server: String?
    let winner, evidence: String
    let timing, serve: String?
    var durationLabel: String { (timing == "replay window" ? "~" : "") + String(format: "%.1fs", max(0, end - start)) }
    var hasAwardedPoint: Bool { winner == "A" || winner == "B" }
    var uncertain: Bool { timing == "replay window" || serve == "unclear" }
}

private final class PlayerSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
}
private struct Film: UIViewRepresentable {
    let player: AVPlayer
    let fillsScreen: Bool
    func makeUIView(context: Context) -> PlayerSurface {
        let view = PlayerSurface()
        view.clipsToBounds = true
        (view.layer as? AVPlayerLayer)?.player = player
        return view
    }
    func updateUIView(_ view: PlayerSurface, context: Context) {
        (view.layer as? AVPlayerLayer)?.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
    }
}

func playbackWindow(from start: Double, to end: Double, duration: Double) -> Range<Double> {
    let padding = 2.0
    let paddedEnd = duration > 0 ? min(end + padding, duration) : end + padding
    let lower = max(0, start - padding)
    return lower..<max(lower, paddedEnd)
}

@MainActor @Observable final class Playback {
    let player = AVPlayer()
    var volume: Float = 1 { didSet { player.volume = volume } }
    var time = 0.0
    private(set) var aspectRatio: CGFloat = 16.0 / 9
    private var sizeObservation: NSKeyValueObservation?
    var duration = 0.0
    var selected: Int?
    var error: String?
    var playing = false
    var buffering = false
    var downloadProgress: Double?
    private var download: Task<Void,Never>?
    private var pausedDownload: (() -> Void)?
    private var downloadInterrupted = false
    private var loadID = UUID()
    private var pendingSeek: (Double,Bool)?
    private var controlStatus: NSKeyValueObservation?
    private var replayBoundary: (time: Double, pause: Bool)?
    private var observer: Any?
    private var status: NSKeyValueObservation?
    private var revision = 0
    private var rallyWindows: [Range<Double>] = []
    var skipsDeadTime: Bool { !rallyWindows.isEmpty }
    var rallyDuration: Double { rallyWindows.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    func rallyTime(at time: Double) -> Double {
        rallyWindows.reduce(0) { elapsed, window in
            elapsed + max(0, min(time, window.upperBound) - window.lowerBound)
        }
    }

    func videoTime(at rallyTime: Double) -> Double {
        var remaining = rallyTime
        for window in rallyWindows {
            let length = window.upperBound - window.lowerBound
            if remaining < length { return window.lowerBound + remaining }
            remaining -= length
        }
        return rallyWindows.last?.upperBound ?? rallyTime
    }

    func toggleDeadTime(_ rallies: [RecordedRally]) {
        if skipsDeadTime { rallyWindows = []; return }
        let windows = rallies.compactMap { rally -> Range<Double>? in
            let start = max(0, rally.start)
            guard rally.end.isFinite, rally.start.isFinite, rally.end > start else { return nil }
            let window = playbackWindow(from: start, to: rally.end, duration: duration)
            return window.isEmpty ? nil : window
        }.sorted { $0.lowerBound < $1.lowerBound }
        for window in windows {
            if let last = rallyWindows.last, window.lowerBound <= last.upperBound {
                rallyWindows[rallyWindows.count - 1] = last.lowerBound..<max(last.upperBound, window.upperBound)
            } else {
                rallyWindows.append(window)
            }
        }
    }

    private func skipGap(at seconds: Double) {
        guard skipsDeadTime, player.rate > 0 else { return }
        if let next = rallyWindows.first(where: { $0.upperBound > seconds }) {
            guard next.lowerBound - seconds > 0.002 else { return }
            if let boundary = replayBoundary, next.lowerBound >= boundary.time {
                replayBoundary = nil
                if boundary.pause { player.pause(); return }
                selected = nil
            }
            seek(next.lowerBound, play: false)
        } else {
            player.pause()
            replayBoundary = nil
            selected = nil
        }
    }

    private var seeking = false
    func load(_ video: CloudVideo) {
        close()
        duration = video.match?.durationSeconds ?? 0
        if let invite = video.sharedInvite {
            let id = loadID
            download = Task {
                do {
                    let url = try await MatchSharing.playback(invite)
                    try Task.checkCancellation()
                    attach(AVURLAsset(url: url), video: video)
                } catch {
                    if loadID == id && !Task.isCancelled { self.error = error.localizedDescription }
                }
                if loadID == id { download = nil }
            }
            return
        }
        let path = video.id
        guard let uid = Auth.auth().currentUser?.uid, path.hasPrefix("users/\(uid)/videos/") else {
            error = String(localized: "Sign in again to load this video."); return
        }
        let cache: URL
        let playbackPath: String
        let playbackBytes: Int64
        do {
            if let original = try video.localSource(uid: uid) {
                try video.saveListing(for: original)
                attach(AVURLAsset(url: original), video: video); return
            }
            if video.framesOnly {
                guard let path = video.originalBackupPath(uid: uid), let bytes = video.sourceBytes,
                      let ext = video.sourceExtension else {
                    error = String(localized: "The original video is available on the iPhone that added this match.")
                    return
                }
                let key = URL(fileURLWithPath: video.id).deletingLastPathComponent().lastPathComponent
                cache = try CloudVideo.directory(for: uid).appendingPathComponent(key + "-source." + ext)
                playbackPath = path
                playbackBytes = bytes
            } else {
                cache = try video.originalURL(uid: uid)
                if video.hasOriginal(at: cache) {
                    try video.saveListing(for: cache)
                    attach(AVURLAsset(url: cache), video: video); return
                }
                playbackPath = video.id
                playbackBytes = video.size
            }
        } catch { self.error = error.localizedDescription; return }
        downloadProgress = 0
        pausedDownload = { [weak self] in self?.downloadOriginal(video, path: playbackPath, bytes: playbackBytes, to: cache) }
        downloadOriginal(video, path: playbackPath, bytes: playbackBytes, to: cache)
    }

    func sceneChanged(to phase: ScenePhase) {
        guard let resume = pausedDownload else { return }
        if phase == .background {
            downloadInterrupted = true
            loadID = UUID()
            download?.cancel()
            download = nil
        } else if phase == .active && downloadInterrupted {
            downloadInterrupted = false
            error = nil
            resume()
        }
    }

    private func downloadOriginal(_ video: CloudVideo, path: String, bytes: Int64, to cache: URL) {
        let id = loadID
        if downloadProgress == nil { downloadProgress = 0 }
        download = Task {
            do {
                try await Self.fetchFile(path: path, size: bytes, destination: cache) { self.downloadProgress = $0 }
                try Task.checkCancellation()
                try video.saveListing(for: cache)
                pausedDownload = nil
                downloadProgress = nil
                attach(AVURLAsset(url: cache), video: video)
            } catch {
                if loadID == id && !Task.isCancelled { self.error = error.localizedDescription }
            }
            if loadID == id { downloadProgress = nil; download = nil }
        }
    }
    static func fetchFile(path: String, size: Int64, destination: URL, progress: (Double) -> Void) async throws {
        guard let user = Auth.auth().currentUser, (path.hasPrefix("users/\(user.uid)/videos/") || path.hasPrefix("users/\(user.uid)/sharedOriginals/")), size > 0,
              let encoded = path.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://firebasestorage.googleapis.com/v0/b/\(Storage.storage().reference().bucket)/o/\(encoded)?alt=media")
        else { throw URLError(.badURL) }
        try Task.checkCancellation()
        let manager = FileManager.default
        let partial = destination.appendingPathExtension("part")
        if !manager.fileExists(atPath: partial.path) { try Data().write(to: partial) }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        var offset = Int64(try output.seekToEnd())
        if offset > size { try output.truncate(atOffset: 0); offset = 0 }
        progress(Double(offset) / Double(size))
        while offset < size {
            try Task.checkCancellation()
            let last = min(size, offset + 8 * 1024 * 1024) - 1
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            req.setValue("Firebase " + (try await user.getIDToken()), forHTTPHeaderField: "Authorization")
            req.setValue("bytes=\(offset)-\(last)", forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: req)
            try Task.checkCancellation()
            if (response as? HTTPURLResponse)?.statusCode == 404, path.hasPrefix("users/\(user.uid)/sharedOriginals/") {
                throw NSError(domain: "Playback", code: 404, userInfo: [NSLocalizedDescriptionKey:
                    String(localized: "The original video is available on the iPhone that added this match.")])
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(last)/\(size)",
                  data.count == Int(last-offset+1) else { throw URLError(.badServerResponse) }
            try output.write(contentsOf: data)
            offset += Int64(data.count)
            progress(Double(offset)/Double(size))
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: partial, to: destination)
    }
    private func attach(_ asset: AVURLAsset, video: CloudVideo) {
        MovementJobs.shared.start(video: video, source: asset.url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 3
        player.replaceCurrentItem(with: item)
        sizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                let size = item.presentationSize
                guard let self, self.player.currentItem === item, size.width > 0, size.height > 0 else { return }
                self.aspectRatio = size.width / size.height
            }
        }
        controlStatus = player.observe(\.timeControlStatus, options: [.initial,.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.buffering = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                self.playing = self.player.timeControlStatus != .paused
            }
        }
        status = item.observe(\.status, options: [.initial,.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if item.status == .failed { self.error = item.error?.localizedDescription ?? "Video unavailable." }
            }
        }
        if let (seconds, play) = pendingSeek {
            pendingSeek = nil
            seek(seconds, play: play)
        } else { player.play() }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.seeking, time.seconds.isFinite else { return }
                self.time = time.seconds
                if let length = self.player.currentItem?.duration.seconds, length.isFinite { self.duration = length }
                if let boundary = self.replayBoundary, time.seconds >= boundary.time {
                    self.replayBoundary = nil
                    if boundary.pause { self.player.pause() }
                    else { self.selected = nil }
                }
                self.skipGap(at: time.seconds)
            }
        }
    }
    func close() {
        sizeObservation = nil; aspectRatio = 16.0 / 9
        pausedDownload = nil; downloadInterrupted = false
        loadID = UUID(); download?.cancel(); download = nil; downloadProgress = nil; pendingSeek = nil
        revision += 1; seeking = false; replayBoundary = nil; selected = nil; error = nil
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
        controlStatus = nil; buffering = false; status = nil; player.pause(); player.replaceCurrentItem(with: nil)
        rallyWindows = []; time = 0; playing = false
    }
    func replay(_ i: Int, _ rally: RecordedRally, through end: Double? = nil, pauseAtEnd: Bool = true) {
        selected = (end ?? rally.end) > rally.end ? nil : i
        let window = playbackWindow(from: rally.start, to: end ?? rally.end, duration: duration)
        replayBoundary = (window.upperBound, pauseAtEnd)
        seek(window.lowerBound, play: true)
    }
    func replayWindow(_ range: Range<Double>, rallyIndex: Int?) {
        selected = rallyIndex
        replayBoundary = (range.upperBound, true)
        seek(range.lowerBound, play: true)
    }
    func manual(_ seconds: Double) {
        selected = nil; replayBoundary = nil
        seek(seconds, play: playing)
    }
    private func seek(_ seconds: Double, play: Bool) {
        revision += 1
        if player.currentItem == nil || downloadProgress != nil { pendingSeek = (seconds, play); time = seconds; return }
        let current = revision
        seeking = true; time = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.revision == current else { return }
                self.seeking = false
                if finished && play { self.player.playImmediately(atRate: 1); self.playing = true }
            }
        }
    }
    func toggle() {
        if downloadProgress != nil { pendingSeek = (time, true); return }
        if playing { player.pause(); playing = false }
        else if skipsDeadTime, !rallyWindows.contains(where: { $0.upperBound > time }), let first = rallyWindows.first {
            seek(first.lowerBound, play: true)
        } else { player.playImmediately(atRate: 1); playing = true }
    }
}

@MainActor @Observable final class MatchPlayback {
    let playback = Playback()
    private(set) var video: CloudVideo?
    private(set) var playerSide: String?
    var isPresented = false
    var startWithHighlight = false

    func open(_ video: CloudVideo, playerSide: String?, highlights: Bool = false) {
        if self.video?.id != video.id || self.video?.sharedInvite != video.sharedInvite {
            playback.load(video)
        }
        startWithHighlight = highlights
        self.video = video
        self.playerSide = playerSide
        isPresented = true
    }

    func stop() {
        playback.close()
        video = nil
        isPresented = false
    }
}

struct PinnedMatchPlayer: View {
    let session: MatchPlayback
    let video: CloudVideo

    var body: some View {
        HStack(spacing: 8) {
            Button { session.isPresented = true } label: {
                HStack(spacing: 8) {
                    Film(player: session.playback.player, fillsScreen: session.playback.aspectRatio >= 1)
                        .frame(width: 56, height: 32)
                        .background(.black).clipShape(RoundedRectangle(cornerRadius: 5))
                        .accessibilityHidden(true)
                    Text(video.matchTitle).lineLimit(1).font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityHint("Open match")
            Button { session.playback.toggle() } label: {
                Image(systemName: session.playback.playing ? "pause.fill" : "play.fill")
                    .frame(width: 36, height: 44)
            }
            .accessibilityLabel(session.playback.playing ? "Pause" : "Play")
            .disabled(session.playback.player.currentItem == nil)
            Button { session.stop() } label: {
                Image(systemName: "xmark").frame(width: 36, height: 44)
            }
            .accessibilityLabel("Close player")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
    }
}

struct RallyReplay: View {
    let video: CloudVideo
    var startWithHighlight = false
    let playerSide: String?
    @Bindable var playback: Playback
    @State private var sharing = false
    @State private var shareProgress: Double?
    @State private var shareURL: URL?
    @State private var shareMessage: String?
    @Environment(CloudVideos.self) private var cloud
    @State private var controlsUntil: ContinuousClock.Instant? = .now.advanced(by: .seconds(3))
    @State private var showingVolume = false
    @State private var infoExpanded = true
    @State private var highlightToSave: RallyClip?
    @State private var savingHighlight = false
    @State private var savingRally: String?
    @State private var selectingRange = false
    @State private var anchor: Int?
    @State private var clipRally: Int?
    @State private var endpoint: Int?
    private var selectedRange: ClosedRange<Int>? {
        guard let anchor else { return nil }
        let last = endpoint ?? anchor
        return min(anchor, last)...max(anchor, last)
    }
    @State private var saveMessage: String?
    @State private var filter = "All"
    @State private var editingSide: String?
    @State private var draftName = ""
    @State private var names: [String:String] = [:]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 5)
    private let panel = Color(red: 0.09, green: 0.11, blue: 0.15)
    private var firstSide: String { playerSide == "B" ? "B" : "A" }
    private var secondSide: String { firstSide == "A" ? "B" : "A" }
    private var firstIndex: Int { firstSide == "A" ? 0 : 1 }
    private func name(_ side: String) -> String {
        if playerSide == nil, let saved = names[side] { return saved }
        return matchRole(side, playerSide: playerSide)
    }
    private func scoreText(_ score: [Int]) -> String {
        points(firstIndex == 1 ? Array(score.reversed()) : score)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shareSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Share match").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text("Anyone with the link can watch in Rallytics. Creating a new link replaces the previous one.")
                .font(.subheadline).foregroundStyle(.secondary)
            if let shareProgress, sharing && shareProgress < 1 {
                originalProgress(Int(shareProgress * 100))
            } else {
                switch cloud.originalUploadState(for: video) {
                case .preparing: ProgressView("Preparing original video upload…")
                case .uploading(let percent): originalProgress(percent)
                case .retrying: Label("Waiting to retry upload", systemImage: "arrow.clockwise")
                case .uploaded: Label("Original video uploaded", systemImage: "checkmark.circle")
                case nil: EmptyView()
                }
            }
            if let shareURL {
                Text(shareURL.absoluteString).font(.footnote).textSelection(.enabled)
                ShareLink(item: shareURL) { Label("Send invitation", systemImage: "square.and.arrow.up") }
            } else {
                Button("Upload original and create link") {
                    updateShare {
                        let uid = try await cloud.userID()
                        return try await MatchSharing.publish(video, uid: uid) { fraction in
                            Task { @MainActor in
                                if sharing { shareProgress = fraction }
                            }
                        }
                    }
                }
                .disabled(sharing)
            }
            Button("Stop sharing", role: .destructive) {
                updateShare {
                    _ = try await cloud.userID()
                    try await MatchSharing.revoke(video)
                    return nil
                }
            }
            .disabled(sharing)
            if sharing && (shareProgress == nil || shareProgress == 1) {
                ProgressView("Updating match sharing…")
            }
            if let shareMessage { Text(shareMessage).font(.footnote) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func originalProgress(_ percent: Int) -> some View {
        let value = (Double(percent) / 100).formatted(.percent)
        return ProgressView(value: Double(percent), total: 100) {
            HStack {
                Text("Uploading original video…")
                Spacer()
                Text(value).monospacedDigit()
            }
        }
        .progressViewStyle(.linear)
        .accessibilityValue(value)
    }

    private func updateShare(_ operation: @escaping @MainActor () async throws -> URL?) {
        sharing = true
        shareMessage = nil
        shareProgress = nil
        Task {
            defer { sharing = false }
            do {
                shareURL = try await operation()
                if shareURL == nil { shareMessage = String(localized: "Sharing stopped.") }
            } catch { shareMessage = error.localizedDescription }
        }
    }

    private func revealControls() {
        controlsUntil = .now.advanced(by: .seconds(3))
    }

    private func toggleVideoPlayback() {
        revealControls()
        playback.toggle()
    }

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width > geometry.size.height {
                let width = min(370, geometry.size.width * 0.4)
                film(height: geometry.size.height, landscape: true, safeInsets: geometry.safeAreaInsets, controlsInset: infoExpanded ? width + 12 : 0)
                    .overlay(alignment: .bottomTrailing) {
                        infoPanel(width: width).padding(.bottom, landscapeTimelineHeight)
                    }
                    .overlay(alignment: .bottom) {
                        if let match = video.match, match.durationSeconds > 0 {
                            timelineControls(match)
                                .padding(.horizontal, 16)
                        }
                    }
            } else if playback.aspectRatio < 1 {
                ScrollView {
                    VStack(spacing: 0) {
                        film(height: min(geometry.size.width / playback.aspectRatio, geometry.size.height))
                        timeline
                        Divider()
                        detailContent
                    }
                }
            } else {
                VStack(spacing: 0) {
                    film(height: min(geometry.size.width / playback.aspectRatio, geometry.size.height * 0.52))
                    timeline
                    Divider()
                    details
                }
            }
        }
        .background(Club.screenBackground.ignoresSafeArea())
        .presentationBackground(Club.screenBackground)
        .task(id: controlsUntil) {
            guard let deadline = controlsUntil else { return }
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            if controlsUntil == deadline && !showingVolume {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { controlsUntil = nil }
            }
        }
        .onChange(of: showingVolume) { _, isOpen in
            if !isOpen { revealControls() }
        }
        .alert("Display name", isPresented: Binding(get: { editingSide != nil }, set: { if !$0 { editingSide = nil } })) {
            TextField("Name", text: $draftName)
            Button("Save") {
                if let side = editingSide {
                    let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    names[side] = trimmed.isEmpty ? nil : String(trimmed.prefix(32))
                    UserDefaults.standard.set(names, forKey: "matchNames." + video.id)
                }
                editingSide = nil
            }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear {
            FirebaseAppDelegate.setMatchOrientationPolicy(open: true)
            names = UserDefaults.standard.dictionary(forKey: "matchNames." + video.id) as? [String:String] ?? [:]
            if startWithHighlight, let rallies = video.match?.review.rallies, let first = matchClips(rallies).first {
                playClip(first, rallies)
            }
        }.onDisappear {
            FirebaseAppDelegate.setMatchOrientationPolicy(open: false)
        }
    }

    private func film(height: CGFloat, landscape: Bool = false, safeInsets: EdgeInsets = EdgeInsets(), controlsInset: CGFloat = 0) -> some View {
        ZStack(alignment: .topLeading) {
            Film(player: playback.player, fillsScreen: landscape && playback.aspectRatio >= 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black, ignoresSafeAreaEdges: [])
                .padding(EdgeInsets(top: -safeInsets.top, leading: -safeInsets.leading,
                                    bottom: -safeInsets.bottom, trailing: -safeInsets.trailing))
            if let progress = playback.downloadProgress {
                VStack(spacing: 8) {
                    Text("Downloading video · \(Int(progress * 100))%")
                    ProgressView(value: progress).frame(maxWidth: 160)
                }.font(.caption).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if playback.buffering {
                ProgressView("Buffering…").padding(8).background(.black.opacity(0.75), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
            if let review = video.match?.review {
                let score = review.rallies.last(where: { $0.end <= playback.time })?.score ?? review.initial
                if score.count == 2 {
                    (Text(String(score[firstIndex])).foregroundColor(sideColor(firstSide, playerSide: playerSide)) + Text(" – ") +
                     Text(String(score[1-firstIndex])).foregroundColor(sideColor(secondSide, playerSide: playerSide)))
                        .bold().monospacedDigit().padding(6)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4)).padding(8)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: toggleVideoPlayback)
        .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { drag in
            let delta = drag.translation
            guard delta.height > abs(delta.width) else { return }
            if delta.height >= 100 || (delta.height >= 36 && drag.predictedEndTranslation.height >= 160) {
                dismiss()
            }
        })
        .accessibilityAction(named: "Show video controls") { revealControls() }
        .frame(height: height)
        .overlay(alignment: .topTrailing) {
            if controlsUntil != nil {
                HStack(spacing: 6) {
                    Button {
                        revealControls()
                        FirebaseAppDelegate.updateOrientation(landscape ? .portrait : .landscape)
                    } label: {
                        Image(systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .bold().foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(.black.opacity(0.65), in: Circle())
                    }.accessibilityLabel(landscape ? "Exit full screen" : "Enter full screen")
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").bold().foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(.black.opacity(0.65), in: Circle())
                    }.accessibilityLabel("Close player")
                }.padding(4)
                    .padding(.trailing, controlsInset)
            }
        }
        .overlay(alignment: .center) {
            if controlsUntil != nil {
                Button(action: toggleVideoPlayback) {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white).background(.black.opacity(0.65), in: Circle())
                }.accessibilityLabel(playback.playing ? "Pause" : "Play")
            }
        }
        .overlay(alignment: landscape ? .bottomLeading : .bottomTrailing) {
            if controlsUntil != nil {
                Button { showingVolume.toggle() } label: {
                    Image(systemName: playback.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.white).background(.black.opacity(0.65), in: Circle())
                }
                .accessibilityLabel("Video volume")
                .popover(isPresented: $showingVolume) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Volume").font(.headline)
                            Spacer()
                            Text(playback.volume.formatted(.percent.precision(.fractionLength(0))))
                                .monospacedDigit()
                        }
                        Slider(value: $playback.volume, in: 0...1)
                            .accessibilityLabel("Playback volume")
                    }
                    .padding().frame(width: 224)
                    .presentationCompactAdaptation(.popover)
                }.padding(4)
                    .padding(.bottom, landscape ? landscapeTimelineHeight : 0)
            }
        }
    }

    @ViewBuilder private var timeline: some View {
        if let match = video.match, match.durationSeconds > 0 {
            VStack(alignment: .leading, spacing: 0) { timelineControls(match) }
                .padding(.horizontal, 12).padding(.bottom, 5)
        }
    }

    private var landscapeTimelineHeight: CGFloat {
        guard let match = video.match, match.durationSeconds > 0 else { return 0 }
        return match.review.rallies.isEmpty ? 44 : 88
    }

    @ViewBuilder private func selectedRallySummary(_ match: SavedMatch) -> some View {
        if let i = playback.selected, match.review.rallies.indices.contains(i) {
            let rally = match.review.rallies[i]
            let row = MovementJobs.shared.distances(for: video.id).first { $0.start == rally.start && $0.end == rally.end }
            HStack(spacing: 12) {
                Text(scoreText(rally.score)).bold()
                ForEach([firstSide, secondSide], id: \.self) { side in
                    let distance = row?.metres(for: side).map { "\($0.formatted(.number.precision(.fractionLength(1)))) m" } ?? "—"
                    Text("\(name(side)) \(distance)").foregroundStyle(sideColor(side, playerSide: playerSide))
                }
            }.font(.caption.monospacedDigit()).padding(.top, 4)
        }
    }

    private var details: some View { ScrollView { detailContent } }

    private var detailContent: some View {
            VStack(alignment: .leading, spacing: 14) {
                Text(video.matchTitle).font(.caption.weight(.semibold)).foregroundStyle(Club.muted)
                if let review = video.match?.review, review.score.count == 2 {
                    scoreHeader(review)
                }
                if video.match == nil, let status = video.localizedAnalysisStatus {
                    Text(status).font(.subheadline).foregroundStyle(Club.muted)
                }
                if let error = playback.error { Text(error).foregroundStyle(.red); Button("Retry video") { playback.load(video) } }
                if let match = video.match, match.durationSeconds > 0 { analysis(match) }
                Divider().padding(.top, 6)
                Text("Movement").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                if let match = video.match { selectedRallySummary(match) }
                OfflineMovementView(replayRally: { i in
                    if let rallies = video.match?.review.rallies, rallies.indices.contains(i) {
                        playback.replay(i, rallies[i], pauseAtEnd: false)
                    }
                }, video: video, asset: playback.player.currentItem?.asset)
                    .environment(\.matchPlayerSide, playerSide)
                if video.match != nil, video.sharedInvite == nil {
                    Divider().padding(.top, 6)
                    shareSection
                }
            }.padding().frame(maxWidth: 800).frame(maxWidth: .infinity)
    }

    private func setInfoExpanded(_ value: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { infoExpanded = value }
    }

    private func infoPanel(width: CGFloat) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "chart.bar")
                Text("Match info").font(.subheadline.bold())
                if infoExpanded { Spacer() }
                Image(systemName: infoExpanded ? "chevron.down" : "chevron.up")
            }
            .padding(.horizontal, 14).frame(minHeight: 44).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
                .exclusively(before: TapGesture())
                .onEnded { gesture in
                    switch gesture {
                    case .first(let drag):
                        let delta = drag.translation
                        if abs(delta.height) > abs(delta.width), abs(delta.height) >= 16 {
                            setInfoExpanded(delta.height < 0)
                        }
                    case .second: setInfoExpanded(!infoExpanded)
                    }
                })
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(infoExpanded ? "Collapse match info" : "Expand match info")
            .accessibilityAction { setInfoExpanded(!infoExpanded) }
            if infoExpanded {
                Divider()
                details
            }
        }
        .frame(width: infoExpanded ? width : nil)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Club.line.opacity(0.8)).allowsHitTesting(false) }
        .padding(8)
    }

    private func scoreHeader(_ review: Review) -> some View {
        HStack {
            sideBadge(firstSide, winner: wonSet(review.score, side: firstIndex))
            Spacer()
            (Text(String(review.score[firstIndex])).foregroundColor(sideColor(firstSide, playerSide: playerSide)) + Text("–").foregroundColor(.secondary) +
             Text(String(review.score[1-firstIndex])).foregroundColor(sideColor(secondSide, playerSide: playerSide)))
                .font(.system(size: 36, weight: .heavy, design: .rounded)).monospacedDigit()
            Spacer()
            sideBadge(secondSide, winner: wonSet(review.score, side: 1-firstIndex))
        }
    }
    private func wonSet(_ score: [Int], side: Int) -> Bool {
        guard score.count == 2 else { return false }
        let high = score[side], low = score[1-side]
        return high > low && (high == 30 || (high >= 21 && high-low >= 2))
    }
    private func sideBadge(_ side: String, winner: Bool) -> some View {
        Button {
            draftName = names[side] ?? ""; editingSide = side
        } label: {
            HStack(spacing: 6) {
                Group {
                    if playerSide == nil { Text(side).font(.caption.bold()) }
                    else { Image(systemName: side == playerSide ? "person.fill" : "person").font(.caption) }
                }.frame(width: 29,height: 29)
                    .overlay(Circle().stroke(sideColor(side, playerSide: playerSide), lineWidth: 2))
                VStack(alignment: .leading) {
                    Text(name(side)).lineLimit(2).font(.subheadline.bold())
                    if playerSide != nil, let saved = names[side] { Text(saved).font(.caption).foregroundStyle(Club.muted) }
                    if winner { Text("WON").font(.caption2.bold()).foregroundStyle(sideColor(side, playerSide: playerSide)) }
                }
            }
        }.buttonStyle(.plain)
    }
    private func timelineControls(_ match: SavedMatch) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                rallyTimeline(match)
                Text(clock(timelineDuration(match)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .fixedSize()
                    .accessibilityLabel(Text("Total playback time") + Text(" ") + Text(clock(timelineDuration(match))))
            }
            if !match.review.rallies.isEmpty {
                HStack(spacing: 10) {
                    pointStrip(match.review.rallies)
                    Toggle(isOn: Binding(get: { playback.skipsDeadTime }, set: { enabled in
                        guard enabled != playback.skipsDeadTime else { return }
                        revealControls()
                        playback.toggleDeadTime(match.review.rallies)
                    })) {
                        Text("Skip dead time")
                    }
                    .toggleStyle(DeadTimeCheckboxStyle())
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private func pointStrip(_ rallies: [RecordedRally]) -> some View {
        let current = playback.selected ?? rallies.lastIndex { $0.start <= playback.time }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 5) {
                    ForEach(rallies.indices, id: \.self) { i in
                        let rally = rallies[i]
                        let active = i == current
                        Button {
                            revealControls()
                            playback.replay(i, rally, pauseAtEnd: false)
                        } label: {
                            Text(rally.hasAwardedPoint ? scoreText(rally.score) : "—")
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(active ? .black : .white)
                                .padding(.horizontal, 9)
                                .frame(minWidth: 44, minHeight: 28)
                                .background(active ? Club.lime : Club.line, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Rally \(i+1), \(scoreText(rally.score)), \(rally.durationLabel)")
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .id(i)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: current, initial: true) { _, index in
                if let index { proxy.scrollTo(index, anchor: .center) }
            }
        }
        .frame(height: 44)
    }

    private func timelineDuration(_ match: SavedMatch) -> Double {
        playback.skipsDeadTime ? playback.rallyDuration : match.durationSeconds
    }

    private struct DeadTimeCheckboxStyle: ToggleStyle {
        func makeBody(configuration: Configuration) -> some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                        .foregroundStyle(configuration.isOn ? Club.lime : .white)
                        .accessibilityHidden(true)
                    configuration.label
                        .foregroundStyle(.white)
                }
                .font(.caption.weight(.semibold))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
        }
    }

    @ViewBuilder private func rallyTimeline(_ match: SavedMatch) -> some View {
        let rallies = match.review.rallies
        let condensed = playback.skipsDeadTime
        let duration = timelineDuration(match)
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(condensed ? Club.lime.opacity(0.45) : Club.line)
                ForEach(rallies.indices, id: \.self) { i in
                    let r = rallies[i]
                    let start = condensed ? playback.rallyTime(at: r.start) : r.start
                    let end = condensed ? playback.rallyTime(at: r.end) : r.end
                    Rectangle().fill(Club.lime)
                        .blendMode(r.hasAwardedPoint ? .normal : .destinationOut)
                        .frame(width: max(0,end-start)/duration*width)
                        .offset(x: start/duration*width)
                }
            }.compositingGroup().frame(height: 12).clipShape(Capsule())
            .overlay(alignment: .leading) {
                let markerWidth: CGFloat = 5
                let x = width * min(max((condensed ? playback.rallyTime(at: playback.time) : playback.time) / duration, 0), 1)
                Capsule().fill(.orange)
                    .overlay { Capsule().strokeBorder(Club.screenBackground, lineWidth: 1) }
                    .frame(width: markerWidth, height: 20)
                    .offset(x: max(0, min(x - markerWidth / 2, width - markerWidth)))
                    .allowsHitTesting(false)
            }
            .frame(height: 44)
            .contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { tap in
                guard width > 0 else { return }
                let t = min(1,max(0,tap.location.x/width))*duration
                playback.manual(condensed ? playback.videoTime(at: t) : (rallies.first { $0.hasAwardedPoint && $0.start <= t && t < $0.end }?.start ?? t))
            })
        }.frame(height: 44).accessibilityLabel("Rally timeline").accessibilityValue(clock(playback.time))
    }
    @ViewBuilder private func analysis(_ match: SavedMatch) -> some View {
        let rallies = match.review.rallies
        let active = playback.selected ?? rallies.lastIndex { $0.start <= playback.time }
        let clips = matchClips(rallies)
        if !clips.isEmpty {
            Text("Highlights").font(.headline)
            ScrollView(.horizontal) {
                HStack(alignment: .top,spacing:8) {
                    ForEach(clips) { clip in
                        VStack(alignment: .leading, spacing: 0) {
                            VStack(alignment:.leading,spacing:5) {
                                ClipThumbnail(asset: playback.player.currentItem?.asset, seconds: rallies[clip.first].start)
                                Text(clip.title).font(.caption.bold()).foregroundStyle(clip.first == clip.last ? Color.primary : sideColor(rallies[clip.last].winner, playerSide: playerSide))
                            }
                            .contentShape(Rectangle())
                            .gesture(LongPressGesture().exclusively(before: TapGesture()).onEnded { action in
                                switch action {
                                case .first: highlightToSave = clip
                                case .second: playClip(clip, rallies)
                                }
                            })
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("highlight-\(clip.id)")
                            .accessibilityAction { playClip(clip, rallies) }
                            .accessibilityAction(named: "Save highlight") { highlightToSave = clip }
                            let duration = max(0, rallies[clip.last].end - rallies[clip.first].start)
                            Text(String(format: "%.1fs", duration))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                            Button {
                                highlightToSave = clip
                            } label: {
                                Text("Save").font(.caption2.bold()).foregroundStyle(.black)
                                    .padding(.horizontal, 9).padding(.vertical, 3)
                                    .background(Club.lime, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Save highlight")
                            .accessibilityIdentifier("save-highlight-\(clip.id)")
                            .disabled(savingRally != nil || playback.player.currentItem == nil)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }.padding(6).frame(width: 142, alignment: .leading)
                            .background(panel, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }.scrollIndicators(.hidden)
            .confirmationDialog("Save highlight", isPresented: Binding(
                get: { highlightToSave != nil },
                set: { if !$0 { highlightToSave = nil } }
            ), presenting: highlightToSave) { clip in
                Button("Save in Rallytics") {
                    saveHighlight(clip, rallies, inApp: true)
                }.disabled(savingRally != nil || playback.player.currentItem == nil)
                Button("Save highlight to Photos") {
                    saveHighlight(clip, rallies)
                }.disabled(savingRally != nil || playback.player.currentItem == nil)
                Button("Cancel", role: .cancel) {}
            }
            if savingHighlight { saveFeedback }
        }
        if !rallies.isEmpty {
            Text("Score progression").font(.headline)
            Chart {
                ForEach([0,1],id: \.self) { side in
                    let key = side == 0 ? "A" : "B"
                    if match.review.initial.count == 2 {
                        LineMark(x: .value("Rallies",0), y: .value("Score", match.review.initial[side]), series: .value("Player",name(key))).foregroundStyle(sideColor(key, playerSide: playerSide))
                    }
                    ForEach(rallies.indices, id: \.self) { i in
                        if rallies[i].score.count == 2 {
                            LineMark(x: .value("Rallies",i+1), y: .value("Score",rallies[i].score[side]),series: .value("Player",name(key))).foregroundStyle(sideColor(key, playerSide: playerSide))
                        }
                    }
                }
                if let active { RuleMark(x: .value("Selected",active+1)).foregroundStyle(Club.lime) }
            }.chartXAxis(.hidden).frame(height:125)
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let frame = proxy.plotFrame {
                        Rectangle().fill(.clear).contentShape(Rectangle()).onTapGesture { point in
                            let x = point.x - geometry[frame].minX
                            if let value: Double = proxy.value(atX: x) {
                                let i = min(rallies.count-1,max(0,Int(value.rounded())-1))
                                playback.replay(i,rallies[i])
                            }
                        }
                    }
                }
            }
        }
        if !selectingRange {
            ScrollView(.horizontal) {
                HStack(spacing:6) {
                    ForEach(["All",firstSide,secondSide,"18+","Longest","Review"], id: \.self) { option in
                        Button(["A","B"].contains(option) ? name(option) : NSLocalizedString(option, comment: "")) { filter = option }
                            .font(.caption.bold()).padding(.horizontal,11).padding(.vertical,7)
                            .background(filter == option ? Club.lime : panel,in: Capsule())
                            .foregroundStyle(filter == option ? Color.black : .white)
                    }
                }
            }.scrollIndicators(.hidden)
        }
        let longest = Set(rallies.indices.sorted { rallies[$0].end-rallies[$0].start > rallies[$1].end-rallies[$1].start }.prefix(5))
        let visible = rallies.indices.filter { i in
            switch filter {
            case "A","B": return rallies[i].winner == filter
            case "18+": return (rallies[i].score.max() ?? 0) >= 18
            case "Longest": return longest.contains(i)
            case "Review": return rallies[i].uncertain || rallies[i].winner == "unknown"
            default: return true
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("How to read the scores").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
            HStack(spacing: 16) {
                Label(name(firstSide), systemImage: "circle.fill").foregroundStyle(sideColor(firstSide, playerSide: playerSide))
                Label(name(secondSide), systemImage: "circle.fill").foregroundStyle(sideColor(secondSide, playerSide: playerSide))
            }
            Text("Tile color shows who won the point. The corner dot shows who served.")
                .foregroundStyle(Club.muted)
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(panel, in: RoundedRectangle(cornerRadius: 10))
        HStack {
            Text("\(rallies.count) rallies").font(.headline)
            Spacer()
            Button(selectingRange ? "Cancel" : "Select range") {
                selectingRange.toggle()
                anchor = nil
                endpoint = nil
                saveMessage = nil
            }.disabled(savingRally != nil)
        }
        if selectingRange, endpoint == nil {
            Text(anchor == nil ? "Tap the first rally." : "Tap the last rally.").font(.subheadline)
        }
        let clipRange = selectingRange ? (endpoint == nil ? nil : selectedRange) : clipRally.map { $0...$0 }
        if let range = clipRange, rallies.indices.contains(range.lowerBound), rallies.indices.contains(range.upperBound) {
            let first = rallies[range.lowerBound], last = rallies[range.upperBound]
            let window = playbackWindow(from: first.start, to: last.end, duration: playback.duration)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if range.count == 1 {
                        let outcome = ["A","B"].contains(first.winner) ? String(localized: "\(name(first.winner)) won the point") : String(localized: "Needs review")
                        let title = String(localized: "Rally \(range.lowerBound + 1)")
                        Text("\(title) · \(outcome)")
                    }
                    else { Text("Rallies \(range.lowerBound + 1)–\(range.upperBound + 1)") }
                    Text("\(clock(window.lowerBound))–\(clock(window.upperBound))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Save clip to Photos") { saveClip(range, from: first.start, to: last.end) }
                    .disabled(savingRally != nil || playback.player.currentItem == nil)
            }.font(.subheadline)
        }
        if !savingHighlight { saveFeedback }
        if visible.isEmpty && !selectingRange { Text("No matching rallies").font(.caption).foregroundStyle(.secondary) }
        LazyVGrid(columns: columns, spacing: 5) {
            ForEach(selectingRange ? Array(rallies.indices) : visible,id: \.self) { i in
                let r = rallies[i]
                let highlighted = selectingRange ? selectedRange?.contains(i) == true : active == i
                let playOrSelect = {
                    if selectingRange {
                        if anchor != nil {
                            endpoint = i
                        } else { anchor = i }
                    } else {
                        clipRally = i
                        playback.replay(i, r, pauseAtEnd: false)
                    }
                }
                Button(action: playOrSelect) {
                    VStack(spacing: 2) {
                        Text(scoreText(r.score)).font(.caption.bold().monospacedDigit())
                        Text(r.durationLabel).font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.85))
                    }.lineLimit(1)
                        .frame(maxWidth: .infinity,minHeight: 48)
                        .foregroundStyle(sideColor(r.winner, playerSide: playerSide))
                        .background(sideColor(r.winner, playerSide: playerSide).opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(highlighted ? Club.lime : .clear,lineWidth: 2))
                        .overlay(alignment:.topLeading) {
                            if let server = r.server, ["A","B"].contains(server) {
                                Circle().fill(sideColor(server, playerSide: playerSide)).frame(width:5,height:5).padding(5)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if i == rallies.count-1 && (wonSet(r.score,side:0) || wonSet(r.score,side:1)) {
                                Text("SET").font(.system(size:7,weight:.heavy)).padding(.horizontal,3).background(Club.lime,in:Capsule()).foregroundStyle(.black)
                            }
                        }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel("Rally \(i+1), \(scoreText(r.score)), \(r.durationLabel)")
                .accessibilityAddTraits(highlighted ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var saveFeedback: some View {
        if let savingRally {
            ProgressView("Saving \(savingRally)…")
        } else if let saveMessage {
            Text(saveMessage).font(.caption).foregroundStyle(Club.muted)
        }
    }
    private func saveClip(_ range: ClosedRange<Int>, from firstStart: Double, to lastEnd: Double, highlight: Bool = false) {
        guard savingRally == nil, let asset = playback.player.currentItem?.asset else { return }
        let label = range.count == 1 ? String(localized: "Rally \(range.lowerBound+1)") : String(localized: "Rallies \(range.lowerBound+1)–\(range.upperBound+1)")
        savingHighlight = highlight
        savingRally = label
        saveMessage = nil
        Task { @MainActor in
            defer { savingRally = nil }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString).mov")
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard permission == .authorized || permission == .limited else {
                    saveMessage = String(localized: "Allow Rallytics to add clips to Photos in Settings.")
                    return
                }
                let length = try await asset.load(.duration).seconds
                let window = playbackWindow(from: firstStart, to: lastEnd, duration: length)
                guard length.isFinite, length > 0, !window.isEmpty else {
                    throw URLError(.cannotDecodeContentData)
                }
                let timeRange = CMTimeRange(start: CMTime(seconds: window.lowerBound, preferredTimescale: 600),
                                            end: CMTime(seconds: window.upperBound, preferredTimescale: 600))
                try await ClipWatermark.export(asset, range: timeRange, to: url)
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
                }
                saveMessage = String(localized: "\(label) saved to Photos.")
            } catch {
                saveMessage = String(localized: "Could not save \(label.lowercased()).") + " " + error.localizedDescription
            }
        }
    }
    private func saveHighlight(_ clip: RallyClip, _ rallies: [RecordedRally], inApp: Bool = false) {
        let start = max(0, rallies[clip.first].start), end = rallies[clip.last].end
        if inApp {
            savingHighlight = true
            do {
                guard let uid = Auth.auth().currentUser?.uid else { throw URLError(.userAuthenticationRequired) }
                let window = playbackWindow(from: start, to: end, duration: playback.duration)
                try LocalHighlight.save(uid: uid, match: video.id, title: clip.title, matchDate: video.recordedAt, start: window.lowerBound, end: window.upperBound)
                saveMessage = String(localized: "Highlight saved in Rallytics.")
            } catch { saveMessage = error.localizedDescription }
        } else {
            saveClip(clip.first...clip.last, from: start, to: end, highlight: true)
        }
    }

    private func playClip(_ clip: RallyClip,_ rallies: [RecordedRally]) {
        playback.replay(clip.first,rallies[clip.first], through: rallies[clip.last].end)
    }
    private func matchClips(_ rallies: [RecordedRally]) -> [RallyClip] {
        matchHighlights(rallies, name: name)
    }

}

func matchHighlights(_ rallies: [RecordedRally], name: (String) -> String) -> [RallyClip] {
        var clips: [RallyClip] = []
        for side in ["A","B"] {
            var start = 0
            var best: ClosedRange<Int>?
            for i in rallies.indices {
                guard rallies[i].winner == side else { start = i+1; continue }
                if i-start+1 > (best?.count ?? 0) { best = start...i }
            }
            if let best, best.count >= 2 {
                clips.append(RallyClip(kind:.streak,first:best.lowerBound,last:best.upperBound,title:String(localized: "\(name(side)) · \(best.count) straight")))
            }
        }
        if let last = rallies.last, ["A","B"].contains(last.winner), highlightSetWon(last.score, side:last.winner == "A" ? 0 : 1) {
            let start = (rallies.lastIndex { $0.winner != last.winner } ?? -1) + 1
            let side = last.winner == "A" ? 0 : 1
            if start > 0, rallies[start-1].score.count == 2, rallies[start-1].score[side] < rallies[start-1].score[1-side] {
                clips.removeAll { $0.first == start && $0.last == rallies.count-1 }
                clips.insert(RallyClip(kind:.comeback,first:start,last:rallies.count-1,title:String(localized: "Comeback · \(rallies.count-start) points")), at:0)
            }
        }
        if let i = rallies.indices.filter({ !rallies[$0].uncertain }).max(by:{ rallies[$0].end-rallies[$0].start < rallies[$1].end-rallies[$1].start }) {
            clips.append(RallyClip(kind:.longRally,first:i,last:i,title:String(localized: "Longest rally")))
        }
        return clips
    }

private func highlightSetWon(_ score: [Int], side: Int) -> Bool {
    guard score.count == 2 else { return false }
    let high = score[side], low = score[1-side]
    return high > low && (high == 30 || (high >= 21 && high-low >= 2))
}

enum RallyHighlightKind: CaseIterable {
    case longRally, streak, comeback

    var heading: LocalizedStringKey {
        switch self {
        case .longRally: "Long rallies"
        case .streak: "Scoring streaks"
        case .comeback: "Comebacks"
        }
    }
}

struct RallyClip: Identifiable {
    let kind: RallyHighlightKind
    let first, last: Int
    let title: String
    var id: Int { first * 10_000 + last }
}
struct ClipThumbnail: View {
    let asset: AVAsset?
    let seconds: Double
    @State private var image: CGImage?
    var body: some View {
        ZStack {
            Color.black
            if let image { Image(decorative:image,scale:1).resizable().scaledToFill() }
            Image(systemName:"play.circle.fill").foregroundStyle(.white)
        }.frame(width:130,height: image.map { 130 * CGFloat($0.height) / CGFloat($0.width) } ?? 72).clipped()
        .task(id: "\(asset.map { ObjectIdentifier($0).debugDescription } ?? "")-\(seconds)") {
            image = nil
            guard let asset else { return }
            let generator = AVAssetImageGenerator(asset:asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width:300,height:180)
            let frame = try? await generator.image(at: CMTime(seconds:seconds,preferredTimescale:600))
            if !Task.isCancelled { image = frame?.image }
        }
    }
}

func movementDocument(path: String, collection: String) throws -> DocumentReference {
    let parts = path.split(separator: "/")
    guard parts.count == 5, parts[0] == "users", String(parts[1]) == Auth.auth().currentUser?.uid,
          parts[2] == "videos", parts[4].hasPrefix("original.") else { throw URLError(.userAuthenticationRequired) }
    return Firestore.firestore().collection("users").document(String(parts[1]))
        .collection(collection).document(String(parts[3]))
}



func requestMovement(path: String) async throws {
    let doc = try movementDocument(path: path, collection: "movementRequests")
    try await doc.setData(["ext": (path as NSString).pathExtension, "requestedAt": FieldValue.serverTimestamp()])
}

private struct PlayerMovement: Decodable {
    let phase: String
    let nearMeters, farMeters, nearObserved, farObserved: Double?
    let heatmapPath, videoPath: String?
}

struct MovementDetails: View {
    let video: CloudVideo
    @State private var result: PlayerMovement?
    @State private var listener: ListenerRegistration?
    @State private var loaded = false
    @State private var requested = false
    @State private var message: String?
    @State private var heatmap: UIImage?
    @State private var player: AVPlayer?
    @State private var loadingFilm = false
    @State private var fraction = 0.0
    @State private var heatmapRetry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let result, result.phase == "done" {
                MovementCourtRow(near: result.nearMeters, far: result.farMeters) {
                    if let heatmap {
                        Image(uiImage: heatmap).resizable().scaledToFit()
                            .accessibilityLabel("Player position heatmap")
                    } else if result.heatmapPath != nil && message == nil {
                        ProgressView("Loading heatmap")
                    } else {
                        Text("Heatmap unavailable").font(.caption).foregroundStyle(Club.muted)
                    }
                }
                if let player {
                    OrientedVideoPreview(player: player)
                } else if loadingFilm {
                    ProgressView(value: fraction) { Text("Downloading movement video") }
                } else if result.videoPath != nil {
                    Button { loadingFilm = true } label: {
                        Label("Watch movement video", systemImage: "play.circle")
                    }.buttonStyle(.bordered)
                }
            } else if let result, ["prepare","yolo","finish"].contains(result.phase) {
                ProgressView(["prepare":"Preparing video", "yolo":"Tracking players", "finish":"Creating heatmap"][result.phase] ?? "Analyzing")
            } else if !loaded || requested {
                ProgressView(requested ? "Movement queued" : "Loading movement")
            } else {
                if result?.phase == "error" { Text("Movement analysis could not finish.").foregroundStyle(.secondary) }
                Button(result?.phase == "error" ? "Retry movement analysis" : "Analyze movement") {
                    requested = true; message = nil
                    Task {
                        do { try await requestMovement(path: video.id) }
                        catch { requested = false; message = error.localizedDescription }
                    }
                }.buttonStyle(.borderedProminent)
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
                if result?.heatmapPath != nil && heatmap == nil {
                    Button("Retry heatmap") { heatmapRetry += 1 }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            do {
                listener = try movementDocument(path: video.id, collection: "movement").addSnapshotListener { snap, error in
                    if let error { message = error.localizedDescription; loaded = true; return }
                    loaded = true
                    if let snap, snap.exists {
                        do { result = try snap.data(as: PlayerMovement.self); requested = false }
                        catch { message = error.localizedDescription }
                    }
                }
            } catch { loaded = true; message = error.localizedDescription }
        }
        .task {
            do {
                let req = try await movementDocument(path: video.id, collection: "movementRequests").getDocument()
                if result == nil, req.exists { requested = true }
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
        .onDisappear { listener?.remove(); listener = nil; player?.pause() }
        .task(id: "\(result?.heatmapPath ?? "")-\(heatmapRetry)") {
            guard let path = result?.heatmapPath else { return }
            do {
                let data = try await Storage.storage().reference(withPath: path).data(maxSize: 12*1024*1024)
                guard let image = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                heatmap = image; message = nil
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
        .task(id: loadingFilm) {
            guard loadingFilm, let path = result?.videoPath else { return }
            defer { loadingFilm = false }
            do {
                let ref = Storage.storage().reference(withPath: path)
                let size = try await ref.getMetadata().size
                let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(path).standardizedFileURL
                try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? cache.resourceValues(forKeys: [.fileSizeKey]).fileSize) != Int(size) {
                    try await Playback.fetchFile(path: path, size: size, destination: cache) { fraction = $0 }
                }
                try Task.checkCancellation()
                let film = AVPlayer(url: cache); player = film; film.play()
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

}

struct OrientedVideoPreview: View {
    let player: AVPlayer
    @State private var ratio: CGFloat = 16.0 / 9
    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(ratio, contentMode: .fit)
            .task(id: ObjectIdentifier(player)) {
                guard let asset = player.currentItem?.asset,
                      let track = try? await asset.loadTracks(withMediaType: .video).first,
                      let size = try? await track.load(.naturalSize),
                      let transform = try? await track.load(.preferredTransform) else { return }
                let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
                if !Task.isCancelled, bounds.height > 0, bounds.width > 0 { ratio = bounds.width / bounds.height }
            }
    }
}
