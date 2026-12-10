import AVFoundation
import CoreImage
import CoreML
import CryptoKit
import FirebaseFirestore
import FirebaseStorage
import SwiftUI

private struct CourtFoot: Codable {
    let pixel: CGPoint
    let metres: CGPoint
}

private func separation(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x-b.x, a.y-b.y) }

private enum MovementError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return NSLocalizedString(message, comment: "") }
    }
}

private struct Candidate {
    let foot: CourtFoot
    let score: Double
    let area: Double
}

private final class PoseReader {
    let model: MLModel
    let context = CIContext(options: [.cacheIntermediates: false])
    let cropped: CVPixelBuffer
    let resized: CVPixelBuffer
    let full = CGRect(x: 0, y: 0, width: 1280, height: 720)

    var map: CourtProjection

    init(map: CourtProjection) throws {
        self.map = map
        guard let url = Bundle.main.url(forResource: "yolo11x-pose", withExtension: "mlmodelc") else {
            throw MovementError.invalid("The player tracking model could not be loaded.")
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: config)
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, 768, 448, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess, let buffer else {
            throw MovementError.invalid("Unable to allocate an image buffer.")
        }
        cropped = buffer
        var second: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 768, 448, kCVPixelFormatType_32BGRA, attrs, &second) == kCVReturnSuccess, let second else {
            throw MovementError.invalid("Unable to allocate a tracking buffer.")
        }
        resized = second
    }

    func detect(_ image: CVPixelBuffer, region: CGRect, threshold: Double) throws -> [Candidate] {
        // Input is already oriented and scaled to 768x448. Region is in top-left 1280x720 coordinates.
        var input = image
        if region != full {
            let source = CGRect(x: region.minX*768/1280, y: (720-region.maxY)*448/720,
                                width: region.width*768/1280, height: region.height*448/720)
            let crop = CIImage(cvPixelBuffer: image).cropped(to: source)
                .transformed(by: .init(translationX: -source.minX, y: -source.minY))
                .transformed(by: .init(scaleX: 768/source.width, y: 448/source.height))
            context.render(crop, to: cropped)
            input = cropped
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)])
        let prediction = try model.prediction(from: features)
        guard let name = prediction.featureNames.first,
              let tensor = prediction.featureValue(for: name)?.multiArrayValue,
              tensor.dataType == .float32, tensor.shape.count == 3, tensor.shape[1].intValue == 56 else {
            throw MovementError.invalid("Unexpected tracking model output.")
        }
        let values = tensor.dataPointer.assumingMemoryBound(to: Float.self)
        let ch = tensor.strides[1].intValue, step = tensor.strides[2].intValue
        var people: [Candidate] = []
        for i in 0..<tensor.shape[2].intValue where values[4*ch+i*step] >= Float(threshold) {
            func v(_ channel: Int) -> Double { Double(values[channel*ch+i*step]) }
            let bottom = v(1)+v(3)/2
            var x = 0.0, y = 0.0, count = 0.0
            for k in [15,16] where v(7+k*3) >= 0.3 {
                x += v(5+k*3); y += v(6+k*3); count += 1
            }
            if region != full && count == 0 { continue }
            let ax = count > 0 ? x/count : v(0)
            let ay = count > 0 ? y/count : bottom
            let pixel = CGPoint(x: region.minX+ax*region.width/768,
                                         y: region.minY+(0.35*ay+0.65*bottom)*region.height/448)
            let foot = CourtFoot(pixel: pixel, metres: map.metres(pixel))
            guard (-0.7...6.8).contains(foot.metres.x), (-0.7...14.1).contains(foot.metres.y) else { continue }
            people.append(Candidate(foot: foot, score: v(4), area: v(2)*v(3)))
        }
        return people
    }

    func best(_ candidates: [Candidate], previous: CGPoint?) -> CourtFoot? {
        // Highest confidence wins overlapping proposals for a person. Penalize
        // distant alternatives when a recent observation is available.
        func rank(_ c: Candidate) -> Double {
            c.score - (previous.map { min(4,separation($0,c.foot.metres))*0.06 } ?? 0)
        }
        return candidates.max { rank($0) < rank($1) }?.foot
    }
}

struct RallyMovement: Codable {
    let start, end: Double
    let near, far: Double?
    func metres(for side: String) -> Double? { side == "B" ? far : near }
}

private struct MovementReport: Codable {
    var rallyCoverage: [Int]? = nil
    var tileMapVersion: Int? = nil
    var rallyDistances: [RallyMovement]? = nil
    let nearMetres, farMetres: Double
    let samples, nearObserved, farObserved: Int
    let coverage: [Int]
    let calibration: CourtCalibration?
}

private struct FootObservation: Codable {
    let time: Double
    let foot: CourtFoot
}

private struct MovementCheckpoint: Codable {
    let calibration: CourtCalibration
    let bytes: Int?
    let modified: Date?
    let duration: Double
    var near: [CGPoint?] = []
    var far: [CGPoint?] = []
    var times: [Double] = []
    var lastNear: FootObservation?
    var lastFar: FootObservation?

    static func file(for source: URL) -> URL { source.appendingPathExtension("movement-checkpoint-v1.json") }

    static func load(source: URL, duration: Double, calibration: CourtCalibration) throws -> Self {
        let info = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if let data = try? Data(contentsOf: file(for: source)),
           let saved = try? JSONDecoder().decode(Self.self, from: data),
           saved.bytes == info.fileSize, saved.modified == info.contentModificationDate,
           saved.calibration == calibration, saved.duration == duration,
           saved.times.count == saved.near.count, saved.times.count == saved.far.count,
           let last = saved.times.last, last >= 0, last < duration {
            return saved
        }
        return Self(calibration: calibration, bytes: info.fileSize, modified: info.contentModificationDate, duration: duration)
    }

    func rallyCoverage(_ rallies: [RecordedRally]) -> [Int]? {
        guard !rallies.isEmpty else { return nil }
        var counts = Array(repeating: 0, count: 61 * 134)
        var consumed = 0
        for rally in rallies.sorted(by: { $0.start < $1.start }) {
            let start = max(consumed, times.partitioningIndex(at: rally.start))
            let end = times.partitioningIndex(at: rally.end)
            guard start < end else { continue }
            for index in start..<end {
                for case let point? in [near[index], far[index]] {
                    guard (0...6.1).contains(point.x), (0...13.4).contains(point.y) else { continue }
                    let col = min(60, Int(point.x * 10)), row = min(133, Int(point.y * 10))
                    counts[row * 61 + col] += 1
                }
            }
            consumed = end
        }
        return counts
    }

    func rallyDistances(_ rallies: [RecordedRally]) -> [RallyMovement] {
        rallies.map { rally in
            let start = times.partitioningIndex(at: rally.start)
            let end = max(start, times.partitioningIndex(at: rally.end))
            let slice = start..<end
            let clock = Array(times[slice])
            func measured(_ track: [CGPoint?]) -> Double? {
                let positions = Array(track[slice])
                let seen = positions.indices.filter { positions[$0] != nil }.map { clock[$0] }
                guard seen.count >= 2, let first = seen.first, let last = seen.last,
                      rally.end > rally.start,
                      first - rally.start <= 1, rally.end - last <= 1,
                      Double(seen.count) >= 0.7 * Double(positions.count),
                      !zip(seen, seen.dropFirst()).contains(where: { $1 - $0 > 1 })
                else { return nil }
                return MovementRun.distance(positions, times: clock)
            }
            return RallyMovement(start: rally.start, end: rally.end, near: measured(near), far: measured(far))
        }
    }

    func save(for source: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(for: source), options: .atomic)
    }
}

private extension Array where Element == Double {
    func partitioningIndex(at time: Double) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = low + (high - low) / 2
            if self[mid] < time { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

private enum MovementRun {
    static func distance(_ positions: [CGPoint?], times: [Double]) -> Double {
        let samples = positions.indices.compactMap { i in positions[i].map { (times[i], $0) } }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return (sorted[(sorted.count-1)/2] + sorted[sorted.count/2])/2
        }
        var total = 0.0, previous: CGPoint?
        for i in samples.indices {
            let window = samples[max(0,i-2)...min(samples.count-1,i+2)].filter { abs($0.0 - samples[i].0) <= 0.25 }
            let point = CGPoint(x: median(window.map { $0.1.x }), y: median(window.map { $0.1.y }))
            if let previous {
                let elapsed = samples[i].0 - samples[i-1].0
                let step = separation(point, previous)
                if elapsed <= 2 && step <= 9 * elapsed { total += step }
            }
            previous = point
        }
        return total
    }

    static func run(source: URL, rallies: [RecordedRally], progress: (Double) -> Void) throws -> MovementReport {
        let asset = AVURLAsset(url: source)
        guard let track = asset.tracks(withMediaType: .video).first else { throw MovementError.invalid("No video track found.") }
        let calibration = try CourtScanner.resolve(source)
        guard let map = calibration.projection else { throw CourtScanError.needsCorners }
        let pose = try PoseReader(map: map)
        let maps = [map] + (calibration.otherViews ?? []).compactMap(CourtProjection.init)
        var intervalIndex = 0
        var previousView: Int?
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let length = asset.duration.seconds
        guard length.isFinite, length > 0 else { throw MovementError.invalid("Unknown match duration.") }
        var state = try MovementCheckpoint.load(source: source, duration: length, calibration: calibration)
        var savedThrough = state.times.last ?? 0
        var next = 0.0
        if let last = state.times.last {
            // Start just before the saved frame; the sample clock skips everything already counted.
            let start = CMTime(seconds: max(0, last - 0.1), preferredTimescale: 60_000)
            reader.timeRange = CMTimeRange(start: start, end: asset.duration)
            next = (floor((last + 0.0001) * 12) + 1) / 12
            progress(min(0.99, last / length))
        }
        guard reader.startReading() else { throw reader.error ?? MovementError.invalid("Could not open video.") }
        defer { reader.cancelReading() }
        let t = track.preferredTransform
        let orientation = CGAffineTransform(a: t.a, b: -t.b, c: -t.c, d: t.d, tx: 0, ty: 0)
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard time.isFinite, time + 0.0001 >= next else { continue }
            next = (floor((time + 0.0001) * 12) + 1) / 12
            if let intervals = calibration.intervals {
                while intervalIndex < intervals.count && time >= intervals[intervalIndex].end { intervalIndex += 1 }
                let span = intervalIndex < intervals.count ? intervals[intervalIndex] : nil
                let view = span.flatMap { time >= $0.start && maps.indices.contains($0.view) ? $0.view : nil }
                if view != previousView {
                    state.lastNear = nil
                    state.lastFar = nil
                    previousView = view
                }
                guard let view else {
                    state.times.append(time)
                    state.near.append(nil)
                    state.far.append(nil)
                    continue
                }
                pose.map = maps[view]
            }
            try autoreleasepool {
                guard let raw = CMSampleBufferGetImageBuffer(sample) else { throw MovementError.invalid("Unreadable video frame.") }
                let oriented = CIImage(cvPixelBuffer: raw).transformed(by: orientation)
                let bounds = oriented.extent
                let image = oriented.transformed(by: .init(translationX: -bounds.minX, y: -bounds.minY))
                    .transformed(by: .init(scaleX: 768/bounds.width, y: 448/bounds.height))
                pose.context.render(image, to: pose.resized)
                let people = try pose.detect(pose.resized, region: pose.full, threshold: 0.3)
                let n = pose.best(people.filter { $0.foot.metres.y < 6.7 }, previous: state.lastNear.flatMap { time-$0.time <= 1 ? $0.foot.metres : nil })
                var f = pose.best(people.filter { $0.foot.metres.y >= 6.7 }, previous: state.lastFar.flatMap { time-$0.time <= 1 ? $0.foot.metres : nil })
                if f == nil, let prev = state.lastFar, time-prev.time <= 1.5 {
                    let region = CGRect(x: min(920,max(0,prev.foot.pixel.x-180)), y: min(460,max(0,prev.foot.pixel.y-205)), width: 360,height: 260)
                    let candidates = try pose.detect(pose.resized, region: region, threshold: 0.34).filter {
                        $0.foot.metres.y >= 6.7 && separation($0.foot.metres, prev.foot.metres) <= min(2, 0.28 + 5.7*(time-prev.time))
                    }
                    f = pose.best(candidates, previous: prev.foot.metres)
                }
                if let n { state.lastNear = FootObservation(time: time, foot: n) }
                if let f { state.lastFar = FootObservation(time: time, foot: f) }
                state.times.append(time)
                state.near.append(n?.metres)
                state.far.append(f?.metres)
            }
            if time - savedThrough >= 10 {
                try state.save(for: source)
                savedThrough = time
            }
            if state.times.count % 12 == 1 { progress(min(0.99,time/length)) }
        }
        guard reader.status == .completed, !state.times.isEmpty else { throw reader.error ?? MovementError.invalid("Could not read the entire match.") }
        var coverage = Array(repeating: 0, count: CourtDensity.width * CourtDensity.height)
        for track in [state.near, state.far] {
            for case let point? in track {
                if let cell = CourtDensity.cell(point) { coverage[cell] += 1 }
            }
        }
        // Keep the finished track locally so revised rally boundaries need no new inference.
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(state).write(to: source.appendingPathExtension("movement-track.plist"), options: .atomic)
        return MovementReport(rallyCoverage: state.rallyCoverage(rallies), rallyDistances: state.rallyDistances(rallies), nearMetres: distance(state.near,times: state.times), farMetres: distance(state.far,times: state.times),
                              samples: state.times.count, nearObserved: state.near.compactMap { $0 }.count,
                              farObserved: state.far.compactMap { $0 }.count, coverage: coverage, calibration: calibration)
    }
}

// One inference pass at a time, even when several matches are opened.
private actor MovementProcessor {
    static let shared = MovementProcessor()

    func resegment(_ source: URL, report: MovementReport, rallies: [RecordedRally]) -> MovementReport? {
        guard let data = try? Data(contentsOf: source.appendingPathExtension("movement-track.plist")),
              let track = try? PropertyListDecoder().decode(MovementCheckpoint.self, from: data),
              let info = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              track.bytes == info.fileSize, track.modified == info.contentModificationDate,
              track.calibration == report.calibration, track.near.count == track.times.count, track.far.count == track.times.count
        else { return nil }
        var updated = report
        updated.rallyCoverage = track.rallyCoverage(rallies)
        updated.rallyDistances = track.rallyDistances(rallies)
        return updated
    }
    func analyze(_ source: URL, rallies: [RecordedRally], progress: @Sendable (Double) -> Void) throws -> MovementReport {
        try MovementRun.run(source: source, rallies: rallies, progress: progress)
    }
}

@MainActor @Observable final class MovementJobs {
    static let shared = MovementJobs()
    fileprivate struct Entry {
        var source: URL?
        var busy = false
        var progress: Double?
        var report: MovementReport?
        var needsCorners = false
        var remoteOnly = false
        var error: String?
        var syncMessage: String?
    }
    fileprivate var entries: [String: Entry] = [:]

    func isBusy(_ id: String) -> Bool { entries[id]?.busy == true }
    func forget(_ id: String) { entries.removeValue(forKey: id) }

    func distances(for id: String) -> [RallyMovement] { entries[id]?.report?.rallyDistances ?? [] }

    func start(video: CloudVideo, source: URL?, force: Bool = false) {
        let id = video.id
        if let source { entries[id, default: Entry()].source = source }
        let rallies = video.match?.review.rallies ?? []
        func matchesRallies(_ report: MovementReport?) -> Bool {
            if rallies.isEmpty { return true }
            guard report?.rallyCoverage?.count == 61 * 134, let rows = report?.rallyDistances, rows.count == rallies.count else { return false }
            return zip(rows, rallies).allSatisfy { $0.start == $1.start && $0.end == $1.end }
        }
        let existing = entries[id] ?? Entry()
        guard !existing.busy, force || (!existing.needsCorners && (!existing.remoteOnly || source != nil) &&
                (existing.report == nil || (source != nil && (existing.report?.calibration == nil || !matchesRallies(existing.report))))) else { return }
        entries[id, default: Entry()].busy = true
        entries[id]?.needsCorners = false
        entries[id]?.error = nil
        entries[id]?.progress = nil
        // This task is owned by the app, independently of the player or movement sheet.
        Task(priority: .utility) {
            defer { entries[id]?.busy = false; entries[id]?.progress = nil }
            do {
                let file = source?.appendingPathExtension("movement-v1.json")
                let savedCalibration = source.flatMap { try? Data(contentsOf: CourtCalibration.file(for: $0)) }
                    .flatMap { try? JSONDecoder().decode(CourtCalibration.self, from: $0) }
                @MainActor func usable(_ report: MovementReport) -> Bool {
                    guard entries[id]?.source != nil else { return true }
                    guard let calibration = report.calibration, calibration.projection != nil else { return false }
                    return savedCalibration == nil || calibration == savedCalibration
                }
                let pending = source.map { FileManager.default.fileExists(atPath: MovementCheckpoint.file(for: $0).path) } ?? false
                if !force && !pending {
                    if let file, let data = try? Data(contentsOf: file),
                       let report = try? JSONDecoder().decode(MovementReport.self, from: data), usable(report) {
                        entries[id]?.report = report
                        if matchesRallies(report) || source == nil {
                            await sync(file, id: id)
                            return
                        }
                        if let source, let updated = await MovementProcessor.shared.resegment(source, report: report, rallies: rallies) {
                            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
                            entries[id]?.report = updated
                            await sync(file, id: id)
                            return
                        }
                    }
                    let doc = try movementDocument(path: id, collection: "movement")
                    let snapshot = try? await doc.getDocument()
                    if let data = snapshot?.data()?["localReport"] as? Data,
                       let report = try? JSONDecoder().decode(MovementReport.self, from: data), usable(report), matchesRallies(report) || source == nil {
                        entries[id]?.report = report
                        entries[id]?.syncMessage = "Saved to Firebase"
                        return
                    }
                    if snapshot?.data()?["phase"] as? String == "done", snapshot?.data()?["localReport"] == nil, source == nil {
                        entries[id]?.remoteOnly = true
                        return
                    }
                }
                guard let source = entries[id]?.source, source.isFileURL else { return }
                let destination = source.appendingPathExtension("movement-v1.json")
                entries[id]?.remoteOnly = false
                entries[id]?.progress = 0
                let result = try await MovementProcessor.shared.analyze(source, rallies: rallies) { value in
                    Task { @MainActor in
                        if self.entries[id]?.busy == true, value > (self.entries[id]?.progress ?? 0) {
                            self.entries[id]?.progress = value
                        }
                    }
                }
                try JSONEncoder().encode(result).write(to: destination, options: .atomic)
                try? FileManager.default.removeItem(at: MovementCheckpoint.file(for: source))
                entries[id]?.progress = 1
                entries[id]?.report = result
                await sync(destination, id: id)
            } catch CourtScanError.needsCorners {
                entries[id]?.needsCorners = true
            } catch { entries[id]?.error = error.localizedDescription }
        }
    }

    fileprivate func sync(_ file: URL, id: String) async {
        entries[id]?.syncMessage = "Saving to Firebase…"
        do {
            try await MovementBackup.upload(file, path: id)
            entries[id]?.syncMessage = "Saved to Firebase"
        } catch { entries[id]?.syncMessage = "Sync failed · " + error.localizedDescription }
    }
}

struct MovementProgressLabel: View {
    let videoID: String

    var body: some View {
        if MovementJobs.shared.entries[videoID]?.needsCorners == true {
            Label("Movement · Set court in match details", systemImage: "viewfinder")
                .font(.caption).foregroundStyle(Club.muted)
        } else if let entry = MovementJobs.shared.entries[videoID], entry.busy, let fraction = entry.progress {
            HStack(spacing: 8) {
                Text("Movement")
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(Club.lime)
                    .accessibilityHidden(true)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Club.muted)
            .accessibilityElement(children: .combine)
        }
    }
}

struct OfflineMovementView: View {
    @Environment(\.matchPlayerSide) private var playerSide
    let replayRally: (Int) -> Void
    let video: CloudVideo
    let asset: AVAsset?
    private var source: URL? { (asset as? AVURLAsset)?.url }
    @State private var editingCourt = false
    private let jobs = MovementJobs.shared
    private var entry: MovementJobs.Entry { jobs.entries[video.id] ?? .init() }
    private var videoURL: URL? { source ?? entry.source }

    var body: some View {
        Group {
            if entry.remoteOnly { MovementDetails(video: video) } else {
                VStack(alignment: .leading, spacing: 16) {
                    if entry.busy {
                        if let fraction = entry.progress {
                            ProgressView(value: fraction) {
                                HStack {
                                    Text("Tracking players")
                                    Spacer()
                                    Text(fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                                }
                            }
                        } else { ProgressView("Checking movement…") }
                    }
                    if let report = entry.report {
                        MovementHeatmap(report: report)
                        if let playerSide, let rallies = video.match?.review.rallies, let rows = report.rallyDistances {
                            let ranked = rallies.indices.filter { i in
                                rows.indices.contains(i) && rows[i].start == rallies[i].start && rows[i].end == rallies[i].end && rows[i].metres(for: playerSide) != nil
                            }.sorted { (rows[$0].metres(for: playerSide) ?? 0) > (rows[$1].metres(for: playerSide) ?? 0) }.prefix(3)
                            if !ranked.isEmpty {
                                Text("Your longest distance").font(.headline)
                                ScrollView(.horizontal) {
                                    HStack(alignment: .top, spacing: 8) {
                                        ForEach(Array(ranked), id: \.self) { i in
                                            let rally = rallies[i]
                                            let score = points(playerSide == "B" ? Array(rally.score.reversed()) : rally.score)
                                            let opponent = playerSide == "A" ? "B" : "A"
                                            let opponentDistance = rows[i].metres(for: opponent).map {
                                                "\($0.formatted(.number.precision(.fractionLength(1)))) m"
                                            } ?? "—"
                                            if let metres = rows[i].metres(for: playerSide) {
                                                let yourDistance = "\(metres.formatted(.number.precision(.fractionLength(1)))) m"
                                                Button { replayRally(i) } label: {
                                                    VStack(alignment: .leading, spacing: 5) {
                                                        ClipThumbnail(asset: asset, seconds: rally.start)
                                                        HStack(alignment: .top) {
                                                            VStack(alignment: .leading) {
                                                                Text("You").font(.caption2)
                                                                Text(yourDistance).bold()
                                                            }.foregroundStyle(sideColor(playerSide, playerSide: playerSide))
                                                            Spacer(minLength: 4)
                                                            VStack(alignment: .trailing) {
                                                                Text("Opponent").font(.caption2)
                                                                Text(opponentDistance).bold()
                                                            }.foregroundStyle(sideColor(opponent, playerSide: playerSide))
                                                        }.font(.caption.monospacedDigit())
                                                        Text("Rally \(i + 1) · \(score)").font(.caption2).foregroundStyle(.secondary)
                                                    }.padding(6).frame(width: 142, alignment: .leading)
                                                        .background(Club.card, in: RoundedRectangle(cornerRadius: 8))
                                                }.buttonStyle(.plain)
                                                    .accessibilityLabel("Rally \(i + 1), \(score), You \(yourDistance), Opponent \(opponentDistance)")
                                            }
                                        }
                                    }
                                }.scrollIndicators(.hidden)
                            }
                        }
                    }
                    if let error = entry.error { Text(error).foregroundStyle(.secondary) }
                    if let url = videoURL, url.isFileURL {
                        if !entry.busy {
                            if entry.needsCorners {
                                Button("Set court corners") { editingCourt = true }.buttonStyle(.bordered)
                            } else if entry.report == nil || entry.error != nil {
                                Button("Retry analysis") { jobs.start(video: video, source: url, force: true) }
                            }
                        }
                    } else if entry.report == nil && !entry.busy {
                        Text("Open this match on the iPhone with its original video.")
                    }
                    if let message = entry.syncMessage, message.hasPrefix("Sync failed") {
                        Text(String(localized: "Sync failed · \(String(message.dropFirst("Sync failed · ".count)))")).font(.caption).foregroundStyle(Club.muted)
                        if let file = videoURL?.appendingPathExtension("movement-v1.json") {
                            Button("Retry sync") { Task { await jobs.sync(file, id: video.id) } }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                .sheet(isPresented: $editingCourt) {
                    if let source = videoURL {
                        CourtEditor(source: source) {
                            editingCourt = false
                            jobs.start(video: video, source: source, force: true)
                        }
                    }
                }
            }
        }
        .onChange(of: video.match?.review.rallies.map { [$0.start, $0.end] }, initial: true) { _, _ in
            jobs.start(video: video, source: videoURL)
        }
        .onChange(of: entry.busy) { _, busy in
            if !busy, entry.error == nil, !entry.needsCorners, (entry.remoteOnly || entry.report != nil), videoURL != nil {
                jobs.start(video: video, source: videoURL)
            }
        }
    }

}

struct MovementCourtRow<Court: View>: View {
    let near: Double?
    let far: Double?
    var courtWidth: CGFloat? = nil
    @ViewBuilder let court: () -> Court

    var body: some View {
        HStack(spacing: courtWidth == nil ? 12 : 20) {
            court().frame(width: courtWidth).frame(maxWidth: courtWidth ?? .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                MovementMetric(side: "B", metres: far).frame(maxHeight: .infinity)
                Divider()
                MovementMetric(side: "A", metres: near).frame(maxHeight: .infinity)
            }.frame(maxWidth: .infinity)
        }.fixedSize(horizontal: courtWidth != nil, vertical: true)
    }
}

struct MovementMetric: View {
    @Environment(\.matchPlayerSide) private var playerSide
    let side: String
    let metres: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(matchRole(side, playerSide: playerSide)).font(.subheadline.bold()).foregroundStyle(sideColor(side, playerSide: playerSide))
            if let metres {
                Text("\(metres.formatted(.number.precision(.fractionLength(1)))) m")
                    .font(.title2.bold()).monospacedDigit()
            } else { Text("Unobserved").font(.headline) }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }
}

// Historical full-video reports store tracking counts in 5 cm bins.
private enum CourtDensity {
    static let width = 170, height = 320

    static func cell(_ p: CGPoint) -> Int? {
        guard p.x >= -1, p.x <= 7.5, p.y >= -1.3, p.y <= 14.7 else { return nil }
        let x = min(width-1, Int(floor((p.x+1)*20)))
        let y = min(height-1, Int(floor((p.y+1.3)*20)))
        return y*width+x
    }

}

private struct HalfCourtDensity {
    let zones: [Int]
    let image: CGImage?
    var total: Int { zones.reduce(0, +) }

    private static let densityColors = [0x0d2119, 0x147446, 0x54bd49, 0xd3fc78]

    static func rgb(_ value: Double, colors: [Int] = [0x182920, 0x2e654c, 0x67ab76, 0xd3fc78]) -> [Double] {
        let index = min(1, max(0, value)) * 3
        let lo = Int(index), hi = min(lo + 1, 3)
        return [16, 8, 0].map { shift in
            let a = Double(colors[lo] >> shift & 255), b = Double(colors[hi] >> shift & 255)
            return a + (b - a) * (index - Double(lo))
        }
    }

    init(_ report: MovementReport, near: Bool) {
        let width = 61, height = 67
        var bins = Array(repeating: 0.0, count: width * height)
        var counts = Array(repeating: 0, count: 9)
        let rally = report.rallyCoverage?.count == width * height * 2
        let source = rally ? report.rallyCoverage! : report.coverage
        for (i, n) in source.enumerated() where n > 0 {
            let x: Double, y: Double
            if rally {
                x = (Double(i % width) + 0.5) / 10
                y = (Double(i / width) + 0.5) / 10
            } else if source.count == 512 {
                x = (Double(i % 16) + 0.5) * 6.1 / 16
                y = (Double(i / 16) + 0.5) * 13.4 / 32
            } else if source.count == CourtDensity.width * CourtDensity.height {
                x = (Double(i % CourtDensity.width) + 0.5) / 20 - 1
                y = (Double(i / CourtDensity.width) + 0.5) / 20 - 1.3
            } else { continue }
            guard (0...6.1).contains(x), (0...13.4).contains(y), near == (y < 6.7) else { continue }
            let across = (near ? x : 6.1 - x) / 6.1
            let depth = abs(y - 6.7) / 6.7
            counts[min(2, Int(depth * 3)) * 3 + min(2, Int(across * 3))] += n
            let row = min(height - 1, Int(depth * Double(height)))
            let column = min(width - 1, Int(across * Double(width)))
            bins[row * width + column] += Double(n)
        }
        zones = counts
        // Separable Gaussian with a 30 cm standard deviation.
        let kernel = (-9...9).map { exp(-Double($0 * $0) / 18) }
        func smooth(_ input: [Double], horizontally: Bool) -> [Double] {
            var output = Array(repeating: 0.0, count: input.count)
            for i in input.indices where input[i] > 0 {
                for (k, weight) in kernel.enumerated() {
                    let x = i % width + (horizontally ? k - 9 : 0)
                    let y = i / width + (horizontally ? 0 : k - 9)
                    if (0..<width).contains(x), (0..<height).contains(y) {
                        output[y * width + x] += input[i] * weight
                    }
                }
            }
            return output
        }
        let field = smooth(smooth(bins, horizontally: true), horizontally: false)
        let peak = max(1, field.max() ?? 0)
        var pixels = [UInt8]()
        for value in field {
            pixels.append(contentsOf: Self.rgb(sqrt(value / peak), colors: Self.densityColors).map { UInt8($0.rounded()) })
            pixels.append(255)
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

private struct CourtHalf: View {
    let map: HalfCourtDensity
    let zoned: Bool

    let upper: Bool

    var body: some View {
            Canvas { ctx, size in
                let w = size.width, h = size.height
                let rect = CGRect(origin: .zero, size: size)
                var court = ctx
                if upper {
                    court.translateBy(x: w, y: h)
                    court.rotate(by: .degrees(180))
                }
                if !zoned, let image = map.image {
                    court.draw(Image(decorative: image, scale: 1), in: rect)
                }
                var lines = Path(rect.insetBy(dx: 0.5, dy: 0.5))
                func line(_ x: Double, _ y: Double, _ x2: Double, _ y2: Double) {
                    lines.move(to: CGPoint(x: x*w, y: y*h))
                    lines.addLine(to: CGPoint(x: x2*w, y: y2*h))
                }
                if zoned {
                    let peak = Double(max(1, map.zones.max() ?? 0))
                    for i in 0..<9 {
                        let box = CGRect(x: CGFloat(i % 3)*w/3, y: CGFloat(i / 3)*h/3, width: w/3, height: h/3)
                        let rgb = HalfCourtDensity.rgb(Double(map.zones[i])/peak)
                        court.fill(Path(box), with: .color(Color(red: rgb[0]/255, green: rgb[1]/255, blue: rgb[2]/255)))
                    }
                    for t in [1.0/3, 2.0/3] { line(t,0,t,1); line(0,t,1,t) }
                }
                line(0.46/6.1,0,0.46/6.1,1); line(5.64/6.1,0,5.64/6.1,1)
                line(0,1.98/6.7,1,1.98/6.7); line(0,5.94/6.7,1,5.94/6.7)
                line(0.5,1.98/6.7,0.5,1)
                court.stroke(lines, with: .color(.white.opacity(0.4)), lineWidth: 0.65)
                if zoned && map.total > 0 {
                    for i in 0..<9 {
                        let cell = upper ? 8 - i : i
                        let point = CGPoint(x: (CGFloat(cell % 3)+0.5)*w/3, y: (CGFloat(cell / 3)+0.5)*h/3)
                        let percent = Int((100 * Double(map.zones[i]) / Double(map.total)).rounded())
                        let text = ctx.resolve(Text("\(percent)%").font(.caption.bold()).foregroundStyle(.white))
                        let size = text.measure(in: rect.size)
                        let tag = CGRect(x: point.x-size.width/2-3, y: point.y-size.height/2-1, width: size.width+6, height: size.height+2)
                        ctx.fill(Path(roundedRect: tag, cornerRadius: 4), with: .color(.black.opacity(0.65)))
                        ctx.draw(text, at: point)
                    }
                }
            }.aspectRatio(6.1/6.7, contentMode: .fit)
            .overlay { if map.total == 0 { Text("No observations").font(.caption2) } }
            .accessibilityLabel(zoned ? "Zone percentages" : "Position density")
    }
}

private struct MovementHeatmap: View {
    @Environment(\.matchPlayerSide) private var playerSide
    let report: MovementReport
    var prepared: [HalfCourtDensity]? = nil
    @State private var maps: [HalfCourtDensity] = []

    private func playerLine(_ side: String) -> some View {
        let near = side == "A"
        let metres = near ? report.nearMetres : report.farMetres
        let observed = near ? report.nearObserved : report.farObserved
        return HStack(spacing: 7) {
            Text(matchRole(side, playerSide: playerSide)).bold()
            if observed > 0 { Text("\(metres.formatted(.number.precision(.fractionLength(1)))) m").monospacedDigit() }
        }.font(.subheadline).foregroundStyle(sideColor(side, playerSide: playerSide))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let pair = prepared ?? maps
            if pair.count == 2 {
                let lower = playerSide ?? "A"
                let upper = lower == "A" ? "B" : "A"
                playerLine(upper)
                HStack(alignment: .top, spacing: 12) {
                    ForEach([false, true], id: \.self) { zoned in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(zoned ? "9 zones" : "Density").font(.caption.bold())
                            VStack(spacing: 0) {
                                CourtHalf(map: pair[upper == "A" ? 0 : 1], zoned: zoned, upper: true)
                                CourtHalf(map: pair[lower == "A" ? 0 : 1], zoned: zoned, upper: false)
                            }
                        }
                    }
                }
                playerLine(lower)
                Text(report.rallyCoverage == nil ? "Full video" : "During rallies")
                    .font(.caption).foregroundStyle(.secondary)
            } else { ProgressView() }
        }.task(id: report.rallyCoverage ?? report.coverage) {
            guard prepared == nil else { return }
            let result = await Task.detached(priority: .userInitiated) {
                [HalfCourtDensity(report, near: true), HalfCourtDensity(report, near: false)]
            }.value
            if !Task.isCancelled { maps = result }
        }
    }
}

@MainActor enum MovementBackup {
    static func backfill(uid: String) async {
        let suffix = ".movement-v1.json"
        do {
            let directory = try CloudVideo.directory(for: uid)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys:nil)
            for file in files where file.lastPathComponent.hasSuffix(suffix) {
                do {
                    let filename = String(file.lastPathComponent.dropLast(suffix.count))
                    let listing = directory.appendingPathComponent(filename + ".json")
                    let video = try JSONDecoder().decode(CloudVideo.self, from: Data(contentsOf: listing))
                    try await upload(file, path: video.id)
                } catch { print("Movement sync pending: \(error.localizedDescription)") }
            }
        } catch { print("Movement sync unavailable: \(error.localizedDescription)") }
    }

    static func upload(_ file: URL, path: String) async throws {
        let doc = try movementDocument(path: path, collection: "movement")
        var report = try JSONDecoder().decode(MovementReport.self, from: Data(contentsOf: file))
        report.tileMapVersion = 4
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(report)
        let digest = SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined()
        let marker = "movement.uploaded.dual-v4." + doc.path
        if UserDefaults.standard.string(forKey: marker) == digest { return }
        // A report cached on another device can outlive its deleted match.
        do { _ = try await Storage.storage().reference(withPath: path).getMetadata() }
        catch let error as NSError where error.domain == StorageErrorDomain &&
            error.code == StorageErrorCode.objectNotFound.rawValue { return }
        let date = try file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate ?? .distantPast
        let remote = try await doc.getDocument(source: .server).data()
        let imagePath = doc.path + "/" + digest + ".png"
        if remote?["heatmapPath"] as? String == imagePath || (remote?["analyzedAt"] as? Timestamp)?.dateValue() ?? .distantPast > date {
            UserDefaults.standard.set(digest, forKey: marker)
            return
        }
        guard report.samples > 0 else { throw URLError(.cannotDecodeContentData) }
        let maps = await Task.detached(priority: .utility) {
            [HalfCourtDensity(report, near: true), HalfCourtDensity(report, near: false)]
        }.value
        let renderer = ImageRenderer(content: MovementHeatmap(report: report, prepared: maps)
            .padding().frame(width:360).background(Club.page).environment(\.colorScheme,.dark))
        renderer.scale = 2
        guard let png = renderer.uiImage?.pngData() else { throw URLError(.cannotCreateFile) }
        let metadata = StorageMetadata()
        metadata.contentType = "image/png"
        _ = try await Storage.storage().reference(withPath:imagePath).putDataAsync(png,metadata:metadata)
        try await doc.setData([
            "phase":"done", "source":"ios-local", "frames":report.samples,
            "nearMeters":report.nearMetres, "farMeters":report.farMetres,
            "nearObserved":100 * Double(report.nearObserved)/Double(report.samples),
            "farObserved":100 * Double(report.farObserved)/Double(report.samples),
            "localReport":data, "heatmapPath":imagePath, "reportHash":digest,
            "analyzedAt":Timestamp(date:date), "updatedAt":FieldValue.serverTimestamp()
        ], merge:true)
        UserDefaults.standard.set(digest, forKey:marker)
    }
}

private struct CourtOverlay: View {
    let points: [CGPoint]
    var markCorners = false

    var body: some View {
        Canvas { context, size in
            func screen(_ p: CGPoint) -> CGPoint {
                CGPoint(x: p.x * size.width / 1280, y: p.y * size.height / 720)
            }
            if let map = CourtProjection(points) {
                var lines = Path()
                func segment(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) {
                    lines.move(to: screen(map.image(x0, y0)))
                    lines.addLine(to: screen(map.image(x1, y1)))
                }
                for x in [0.0, 0.46, 5.64, 6.1] { segment(x, 0, x, 13.4) }
                for y in [0.0, 0.76, 4.72, 8.68, 12.64, 13.4] { segment(0, y, 6.1, y) }
                segment(3.05, 0, 3.05, 4.72)
                segment(3.05, 8.68, 3.05, 13.4)
                context.stroke(lines, with: .color(.black.opacity(0.5)), lineWidth: 2.3)
                context.stroke(lines, with: .color(.yellow), lineWidth: 1.2)
            }
            if markCorners {
                for point in points {
                    let p = screen(point)
                    context.fill(Path(ellipseIn: CGRect(x:p.x-4,y:p.y-4,width:8,height:8)),with:.color(Club.lime))
                }
            }
        }.clipped()
    }
}

private struct CourtPreview: View {
    let source: URL
    let reportCalibration: CourtCalibration?
    let trackingStarted: Bool
    let editingCourt: Bool
    @State private var frame: CGImage?
    @State private var saved: CourtCalibration?

    private func loadCalibration() {
        saved = (try? Data(contentsOf: CourtCalibration.file(for: source)))
            .flatMap { try? JSONDecoder().decode(CourtCalibration.self, from: $0) }
    }

    var body: some View {
        Group {
            if let frame, let calibration = saved ?? reportCalibration {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Court alignment").font(.subheadline.bold())
                    Image(decorative: frame, scale: 1).resizable().aspectRatio(contentMode: .fit)
                        .overlay { CourtOverlay(points: calibration.corners) }
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Match frame with calibrated court lines")
                }
            }
        }
        .task(id: source) {
            frame = nil
            loadCalibration()
            let url = source
            let image = await Task.detached(priority: .utility) { try? CourtScanner.frame(url, at: 0.5) }.value
            if !Task.isCancelled { frame = image }
        }
        .onChange(of: trackingStarted) { _, started in if started { loadCalibration() } }
        .onChange(of: editingCourt) { _, editing in if !editing { loadCalibration() } }
    }
}

private struct CourtEditor: View {
    let source: URL
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var frame: CGImage?
    @State private var index = 0
    @State private var points: [CGPoint] = []
    @State private var error: String?
    private let instructions = ["Near left", "Near right", "Far right", "Far left"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Tap where each short service line meets the outer doubles sideline.")
                    if let frame {
                        Text(points.count < 4 ? "\(points.count + 1) of 4 · \(NSLocalizedString(instructions[points.count], comment: ""))" : "Check the lines against the court.")
                            .font(.headline)
                        Image(decorative: frame, scale: 1).resizable().aspectRatio(contentMode: .fit)
                            .overlay {
                                GeometryReader { area in
                                    CourtOverlay(points: points, markCorners: true).contentShape(Rectangle()).onTapGesture { p in
                                        guard points.count < 4 else { return }
                                        points.append(CGPoint(x:1280*p.x/area.size.width,y:720*p.y/area.size.height))
                                    }
                                }
                            }
                        if points.count == 4 && CourtProjection(points) == nil {
                            Text("Check the corner order and tap Undo to correct it.")
                        }
                        HStack {
                            Button("Undo") { _ = points.popLast() }.disabled(points.isEmpty)
                            Spacer()
                            Button("Change frame") { points = []; frameChange() }
                        }
                        Button("Save and analyze") {
                            do {
                                let calibration = CourtCalibration(corners: points, manual: true)
                                try JSONEncoder().encode(calibration).write(to: CourtCalibration.file(for: source), options: .atomic)
                                saved()
                            } catch { self.error = error.localizedDescription }
                        }.buttonStyle(.borderedProminent).disabled(CourtProjection(points) == nil)
                    } else if error == nil { ProgressView() }
                    if let error { Text(error) }
                }.padding()
            }.navigationTitle("Adjust court")
                .toolbar { Button("Cancel") { dismiss() } }
        }.task(id: index) {
            let fraction = [0.2,0.5,0.8][index], url = source
            do {
                let image = try await Task.detached(priority:.userInitiated) { try CourtScanner.frame(url, at:fraction) }.value
                if !Task.isCancelled { frame = image }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
    private func frameChange() { frame = nil; error = nil; index = (index+1)%3 }
}
