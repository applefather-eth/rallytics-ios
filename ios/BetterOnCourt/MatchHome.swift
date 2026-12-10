import SwiftUI
import FirebaseStorage
import FirebaseFirestore
import CryptoKit
import AVKit
import AVFoundation
import Photos

extension CloudVideo {
    var seconds: Double? { match?.durationSeconds ?? durationSeconds }
    var isTraining: Bool { seconds.map { $0 > 0 && $0 < 60 } ?? false }
    var isProcessing: Bool { analysisStatus == "Queued" || analysisStatus?.hasPrefix("Analyzing") == true }
    var isFinishedSet: Bool {
        guard let score = match?.review.score, score.count == 2 else { return false }
        let high = max(score[0], score[1]), low = min(score[0], score[1])
        return low >= 0 && ((high == 21 && low <= 19) || (22...30).contains(high) && high-low == 2 || high == 30 && low == 29)
    }
    var posterSecond: Double? {
        guard let rally = match?.review.rallies.filter({ $0.start >= 0 && $0.end > $0.start && !$0.uncertain })
            .max(by: { $0.end-$0.start < $1.end-$1.start }) else { return nil }
        return (rally.start + rally.end)/2
    }
    func won(as side: String?) -> Bool? {
        guard isFinishedSet, let side, let score = match?.review.score else { return nil }
        return side == (score[0] > score[1] ? "A" : "B")
    }
    func label(for side: String) -> String {
        let names = UserDefaults.standard.dictionary(forKey: "matchNames." + id) as? [String:String]
        return names?[side] ?? match?.review.players[side] ?? String(localized: "Side \(side)")
    }
    func caption(side: String?) -> String {
        if isTraining { return String(localized: "Training clip") }
        if let side { return String(localized: "vs \(label(for: side == "A" ? "B" : "A"))") }
        return title == "Badminton match" ? String(localized: "Badminton match") : title
    }
}

func homeDay(_ date: Date) -> String {
    if Calendar.current.isDateInToday(date) { return String(localized: "TODAY") }
    if Calendar.current.isDateInYesterday(date) { return String(localized: "YESTERDAY") }
    return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)).uppercased()
}

private extension View {
    func homeCard() -> some View {
        background(Club.card, in: RoundedRectangle(cornerRadius: 19))
            .overlay { RoundedRectangle(cornerRadius: 19).strokeBorder(Club.line.opacity(0.8)) }
    }
}

struct MatchActivityRows: View {
    let cloud: CloudVideos

    var body: some View {
        if cloud.hasUploadActivity {
            HomeUploadCell(cloud: cloud)
        }
        ForEach(cloud.processingVideos) { video in
            HomeProgress(video: video, percent: cloud.analysisPercent[video.id],
                         finish: cloud.estimatedFinish[video.id])
        }
    }
}

struct HomeUploadCell: View {
    let cloud: CloudVideos
    @State private var preview: UIImage?
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Club.line
                if let preview { Image(uiImage: preview).resizable().scaledToFill() }
                else { Image(systemName: "film").foregroundStyle(Club.muted) }
            }.frame(width: 65, height: 50).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 5) {
                Text(cloud.uploadTitle.isEmpty ? "Match video" : cloud.uploadTitle)
                    .font(.subheadline.bold()).lineLimit(1)
                if let issue = cloud.uploadIssue {
                    Text(issue).font(.caption).foregroundStyle(Club.muted)
                    if cloud.hasPendingUpload {
                        HStack {
                            Button("Retry upload") { cloud.retryUpload() }
                            Button("Discard", role: .destructive) { Task { await cloud.discardFailedUpload() } }
                        }.font(.caption)
                    }
                } else if ["Uploading", "Extracting match frames"].contains(cloud.uploadStage) {
                    Text("\(NSLocalizedString(cloud.uploadStage, comment: "")) · \(Int(cloud.progress * 100))%").font(.caption)
                    ProgressView(value: cloud.progress)
                    if cloud.uploadStage == "Uploading" {
                        Button("Stop upload") { Task { await cloud.pauseTransfer() } }.font(.caption)
                    }
                } else {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.mini)
                        Text(LocalizedStringKey(cloud.uploadStage)).font(.caption).foregroundStyle(Club.muted)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(12).homeCard()
        .task(id: cloud.uploadPreviewURL) {
            guard let url = cloud.uploadPreviewURL else { preview = nil; return }
            let asset = AVURLAsset(url: url)
            guard let length = try? await asset.load(.duration).seconds, length.isFinite, length > 0 else { return }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 200, height: 150)
            if let result = try? await generator.image(at: CMTime(seconds: length/2, preferredTimescale: 600)), !Task.isCancelled {
                preview = UIImage(cgImage: result.image)
            }
        }
    }
}

struct HomeProgress: View {
    let video: CloudVideo
    let percent: Int?
    let finish: Date?
    private var stage: String {
        switch percent ?? 0 {
        case ..<12: return String(localized: "Preparing your match")
        case 12..<76: return String(localized: "Finding rallies")
        case 76..<95: return String(localized: "Checking points")
        default: return String(localized: "Finishing your score")
        }
    }
    var body: some View {
        HStack(spacing: 12) {
            MatchPoster(video: video).frame(width: 65, height: 50).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(percent == nil ? "Queued for analysis" : "Analyzing video").bold()
                    Spacer()
                    if let percent { Text("\(percent)%").monospacedDigit().foregroundStyle(Club.lime) }
                }
                Text(video.title).font(.caption).foregroundStyle(Club.muted).lineLimit(1)
                if let percent {
                    TimelineView(.periodic(from: .now, by: 15)) { tick in
                        let left = finish?.timeIntervalSince(tick.date) ?? 0
                        Text(left > 0 ? String(localized: "\(stage) · ~\(Int(ceil(left / 60))) min left") : stage)
                            .font(.caption).foregroundStyle(Club.muted)
                    }
                    ProgressView(value: Double(percent), total: 100)
                }
            }
        }.padding(12).homeCard()
    }
}

private struct ScoreTrace: View {
    let review: Review
    let side: String?
    var body: some View {
        let index = side == "B" ? 1 : 0
        let scores = ([review.initial] + review.rallies.map(\.score)).filter { $0.count == 2 }
        let leads = scores.map { $0[index] - $0[1-index] }
        if let first = scores.first, let last = scores.last, scores.count > 1 {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading) {
                    Text(side == nil ? "A" : "YOU").foregroundStyle(Club.lime)
                    Spacer()
                    Text(side == nil ? "B" : "OPP").foregroundStyle(Club.muted)
                }.frame(height: 40)
                VStack(spacing: 3) {
                    Canvas { context, size in
                        let mid = size.height / 2
                        let magnitude = CGFloat(max(1, leads.map { abs($0) }.max() ?? 1))
                        var line = Path()
                        var end = CGPoint.zero
                        for (i, lead) in leads.enumerated() {
                            end = CGPoint(x: 3 + CGFloat(i) / CGFloat(leads.count-1) * (size.width-6),
                                          y: mid - CGFloat(lead) / magnitude * (mid-4))
                            if i == 0 { line.move(to: end) } else { line.addLine(to: end) }
                        }
                        var area = line
                        area.addLine(to: CGPoint(x: end.x, y: mid))
                        area.addLine(to: CGPoint(x: 3, y: mid))
                        area.closeSubpath()
                        var baseline = Path()
                        baseline.move(to: CGPoint(x: 0, y: mid))
                        baseline.addLine(to: CGPoint(x: size.width, y: mid))
                        context.stroke(baseline, with: .color(Club.line), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                        for upper in [true, false] {
                            var layer = context
                            layer.clip(to: Path(CGRect(x: 0, y: upper ? 0 : mid, width: size.width, height: mid)))
                            let color = upper ? Club.lime : Club.muted
                            layer.fill(area, with: .color(color.opacity(0.14)))
                            layer.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                        }
                        context.fill(Path(ellipseIn: CGRect(x: end.x-3, y: end.y-3, width: 6, height: 6)),
                                     with: .color(leads.last! >= 0 ? Club.lime : Club.muted))
                    }.frame(height: 40)
                    HStack {
                        Text("\(first[index])–\(first[1-index])")
                        Spacer()
                        Text("Rally \(review.rallies.count / 2)").opacity(review.rallies.count >= 2 ? 1 : 0)
                        Spacer()
                        Text("\(last[index])–\(last[1-index])")
                    }.foregroundStyle(Club.muted)
                }
            }.font(.caption2.weight(.semibold))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(side == nil ? "Side A's lead after each rally" : "Your lead after each rally")
                .accessibilityValue("\(last[index]) to \(last[1-index])")
        }
    }
}

private struct HomeScore: View {
    let score: [Int]
    let side: String?
    let font: Font

    var body: some View {
        if score.count == 2 {
            let order = side == "B" ? [1, 0] : [0, 1]
            HStack(spacing: 1) {
                Text(String(score[order[0]])).foregroundStyle(side == nil ? Color.primary : Club.lime)
                Text("–").foregroundStyle(Club.line)
                Text(String(score[order[1]])).foregroundStyle(Club.muted)
            }.font(font).monospacedDigit().fixedSize().accessibilityElement(children: .ignore)
                .accessibilityLabel("\(matchRole(order[0] == 0 ? "A" : "B", playerSide: side)) \(score[order[0]]), \(matchRole(order[1] == 0 ? "A" : "B", playerSide: side)) \(score[order[1]])")
        }
    }
}

struct MatchActionStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        configuration.label
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(prominent ? Club.page : Color.primary)
            .background(prominent ? Club.lime : Color.clear, in: shape)
            .overlay { shape.strokeBorder(prominent ? Color.clear : Club.line) }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct HomeFeature: View {
    let video: CloudVideo
    let side: String?
    let selectSide: (String?) -> Void
    let open: (Bool) -> Void
    private func insight(_ review: Review) -> String {
        var best = 0, streak = 0, previous = "", leader = ""
        for r in review.rallies {
            guard ["A","B"].contains(r.winner), r.serve != "unclear" else { streak = 0; previous = ""; continue }
            streak = r.winner == previous ? streak+1 : 1
            previous = r.winner
            if streak > best { best = streak; leader = r.winner }
        }
        let ties = review.rallies.filter { $0.score.count == 2 && $0.score[0] == $0.score[1] && ["A","B"].contains($0.winner) }.count
        let winner = review.score[0] > review.score[1] ? "A" : "B"
        let closed = streak >= 2 && previous == winner && video.isFinishedSet
        let player = closed ? winner : leader
        let subject = side == nil ? video.label(for: player) : matchRole(player, playerSide: side)
        var summary = String(localized: "\(review.rallies.count) rallies recorded.")
        if closed {
            summary = String(localized: "\(subject) won \(streak) straight points to close it out.")
        } else if best >= 2 {
            summary = String(localized: "\(subject) won \(best) straight points.")
        }
        if ties > 0 { summary += " " + (ties == 1 ? String(localized: "Tied once.") : String(localized: "Tied \(ties) times.")) }
        return summary
    }
    var body: some View {
        if let review = video.match?.review {
            VStack(alignment: .leading,spacing: 0) {
                Button { open(false) } label: {
                    Color.clear.aspectRatio(2.5, contentMode: .fit)
                        .overlay { MatchPoster(video: video) }.clipped()
                        .overlay { LinearGradient(colors: [.clear, Club.card.opacity(0.85)], startPoint: .center, endPoint: .bottom) }
                        .overlay {
                            Image(systemName: "play.fill").font(.title3).foregroundStyle(.white)
                                .frame(width: 46, height: 46).background(.black.opacity(0.58), in: Circle())
                                .overlay { Circle().stroke(.white.opacity(0.25)) }
                        }
                        .overlay(alignment: .topLeading) {
                            Text("LATEST MATCH").tracking(1).padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.black.opacity(0.68), in: Capsule()).padding(11)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if let seconds = video.seconds {
                                Text(clock(seconds)).monospacedDigit().padding(4)
                                    .background(.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 5)).padding(10)
                            }
                        }.font(.caption2.bold()).foregroundStyle(.white)
                }.buttonStyle(.plain).accessibilityLabel("Play latest match")
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .bottom, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let win = video.won(as: side) {
                                Text(win ? "● YOU WON" : "● YOU LOST").font(.caption2.bold()).tracking(1)
                                    .foregroundStyle(win ? Club.lime : Club.muted)
                            }
                            HomeScore(score: review.score, side: side, font: .system(size: 37, weight: .heavy))
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(video.caption(side: side)).font(.subheadline.weight(.semibold))
                                .multilineTextAlignment(.trailing)
                            Text([video.recordedAt?.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)), String(localized: "\(review.rallies.count) rallies")].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(Club.muted)
                        }
                    }
                    Divider()
                    if side == nil {
                        Text("Which side are you?").font(.subheadline.bold())
                        MatchSideButtons(video: video, selected: side, showClothing: true, select: selectSide)
                    }
                    Text(insight(review)).font(.subheadline).foregroundStyle(.primary)
                    ScoreTrace(review: review, side: side)
                    HStack {
                        if review.rallies.contains(where: { !$0.uncertain }) {
                            Button { open(true) } label: {
                                Label("Watch highlights", systemImage: "play.fill")
                            }.buttonStyle(MatchActionStyle(prominent: true))
                        }
                        Button { open(false) } label: {
                            HStack {
                                Text("Analysis")
                                Image(systemName: "chevron.right").font(.caption)
                            }
                        }.buttonStyle(MatchActionStyle(prominent: false))
                    }.font(.subheadline.bold())
                }.padding(14)
            }.background(Club.card).clipShape(RoundedRectangle(cornerRadius:19))
                .overlay { RoundedRectangle(cornerRadius:19).strokeBorder(Club.line) }
        }
    }
}

struct HomeWeek: View {
    let videos: [CloudVideo]
    let sides: [String:String]
    private func metric(_ value: String,_ label: String, bright: Bool = false) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(value).font(.title.bold()).foregroundStyle(bright ? Club.lime : .white)
            Text(LocalizedStringKey(label)).font(.caption2).foregroundStyle(Club.muted)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    var body: some View {
        let week = Calendar.current.dateInterval(of: .weekOfYear, for: Date())
        let recent = videos.filter { $0.recordedAt.map { week?.contains($0) == true } == true }
        let sets = recent.filter { !$0.isTraining && $0.isFinishedSet }
        let outcomes = sets.compactMap { $0.won(as: sides[$0.id]) }
        let rallies = recent.flatMap { $0.match?.review.rallies ?? [] }
        let seconds = rallies.filter { !$0.uncertain }.reduce(0.0) { $0 + max(0,$1.end-$1.start) }
        let known = recent.compactMap { video -> (Int,Int)? in
            guard let side = sides[video.id], let review = video.match?.review else { return nil }
            let valid = review.rallies.filter { $0.serve != "unclear" && ["A","B"].contains($0.winner) }
            return (valid.filter { $0.winner == side }.count, valid.count)
        }
        let total = known.reduce(0) { $0+$1.1 }
        VStack(alignment:.leading,spacing:12) {
            HStack { Text("This week").font(.headline); Spacer(); if let week { Text(week.start.formatted(.dateTime.day().month(.abbreviated)) + " – " + week.end.addingTimeInterval(-1).formatted(.dateTime.day().month(.abbreviated))).font(.caption).foregroundStyle(Club.muted) } }
            HStack {
                metric("\(sets.count)","MATCHES")
                metric(outcomes.isEmpty ? "—" : "\(outcomes.filter { $0 }.count)","WINS",bright:true)
                metric("\(Int((seconds/60).rounded()))","MIN PLAY")
                metric(total == 0 ? "—" : "\(Int((100*Double(known.reduce(0) { $0+$1.0 })/Double(total)).rounded()))%","RALLY WIN")
            }
            if !outcomes.isEmpty {
                Divider()
                HStack(spacing: 5) { Text("Recent").font(.caption).foregroundStyle(Club.muted)
                    ForEach(Array(outcomes.prefix(5).reversed().enumerated()),id:\.offset) { _, win in
                        Text(win ? "W" : "L").font(.caption2.bold()).padding(5).foregroundStyle(win ? Club.lime : Club.muted)
                            .background(win ? Club.lime.opacity(0.12) : Club.line.opacity(0.35), in: RoundedRectangle(cornerRadius: 5))
                    }
                    Spacer(minLength: 0)
                    let wins = sets.prefix { $0.won(as: sides[$0.id]) == true }.count
                    if wins >= 2 { Text("\(wins) win streak").font(.caption.bold()).foregroundStyle(Club.lime) }
                }
            }
        }.padding(15).background(Club.card, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct MatchSideButtons: View {
    let video: CloudVideo
    let selected: String?
    var showClothing = false
    let select: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(["A", "B"], id: \.self) { option in
                Button { select(option) } label: {
                    VStack(spacing: 3) {
                        HStack {
                            if option == selected { Image(systemName: "checkmark") }
                            Text("Side \(option)").bold()
                        }
                        if showClothing { Text(video.label(for: option)).font(.caption) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 6)
                    .foregroundStyle(.primary)
                    .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Club.line) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Side " + option + ", " + video.label(for: option))
                .accessibilityAddTraits(option == selected ? .isSelected : [])
            }
        }
    }
}

struct HomeRow: View {
    let video: CloudVideo
    let side: String?
    let requested: Bool
    let open: () -> Void
    let analyze: () -> Void
    let selectSide: (String) -> Void
    let canDelete: Bool
    let delete: () -> Void
    private var needsSide: Bool { side == nil && video.match?.review.score.count == 2 }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                HStack(spacing:10) {
                    MatchPoster(video:video).frame(width:84,height:57).clipShape(RoundedRectangle(cornerRadius:8))
                        .overlay(alignment:.bottomTrailing) {
                            if let seconds = video.seconds {
                                Text(clock(seconds)).font(.caption2.bold()).padding(3).background(.black.opacity(0.7),in:RoundedRectangle(cornerRadius:4)).padding(3)
                            }
                        }
                    VStack(alignment:.leading,spacing:4) {
                        Text(video.caption(side: side)).font(.subheadline.bold()).lineLimit(2)
                        Text([video.matchTime,video.match.map { String(localized: "\($0.review.rallies.count) rallies") } ?? video.localizedAnalysisStatus ?? (requested ? String(localized: "Requested") : String(localized: "Uploaded"))].filter { !$0.isEmpty }.joined(separator:" · "))
                            .font(.caption).foregroundStyle(Club.muted).lineLimit(2)
                    }
                    Spacer(minLength:0)
                    if let score = video.match?.review.score {
                        VStack(alignment: .trailing, spacing: 2) {
                            HomeScore(score: score, side: side, font: .title3.bold())
                            if let won = video.won(as: side) {
                                Text(won ? "WON" : "LOST").font(.caption2.bold()).tracking(0.8).foregroundStyle(Club.muted)
                            }
                        }
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            .accessibilityIdentifier("match-row-" + video.id)
            MovementProgressLabel(videoID: video.id)
            if side == nil, video.match?.review.score.count == 2 {
                Text("Which side are you?").font(.caption.bold()).foregroundStyle(Club.muted)
                MatchSideButtons(video: video, selected: side, select: selectSide)
            }
            if video.match == nil && video.analysisStatus == nil && !requested {
                Button("Analyze ›",action:analyze).font(.caption.bold()).foregroundStyle(Club.lime)
            }
        }.padding(.vertical, 8)
        .padding(.horizontal, needsSide ? 10 : 0)
        .background(needsSide ? Club.card : Color.clear, in: RoundedRectangle(cornerRadius: 14))
        .overlay(alignment: .bottom) { if !needsSide { Divider() } }
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 13))
        .contextMenu {
            Button(role: .destructive, action: delete) { Label("Delete match", systemImage: "trash") }
                .disabled(!canDelete)
        }
    }
}

struct HomeEmptyLibrary: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CourtArtwork()
                .aspectRatio(1.34, contentMode: .fit)
                .accessibilityHidden(true)
            Text("Add your first match")
                .font(.largeTitle.weight(.bold)).tracking(-1.1)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 28)
            Text("Upload a badminton video to see the score, replay rallies, and explore your movement.")
                .font(.body).foregroundStyle(Club.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)

        }
        .frame(maxWidth: 480, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.top, 32)
    }
}

private struct CourtArtwork: View {
    var body: some View {
        Canvas { context, size in
            var art = context
            art.scaleBy(x: size.width / 360, y: size.height / 270)
            let bounds = CGRect(x: 0, y: 0, width: 360, height: 270)
            art.fill(Path(bounds), with: .linearGradient(
                Gradient(colors: [Color(red: 0.14, green: 0.29, blue: 0.21), Club.card]),
                startPoint: .zero, endPoint: CGPoint(x: 360, y: 270)))
            var court = art
            court.translateBy(x: 185, y: 145)
            court.rotate(by: .degrees(-22))
            var lines = Path(CGRect(x: -182, y: -100, width: 364, height: 200))
            for y in [-83, 83] { lines.move(to: .init(x: -182, y: y)); lines.addLine(to: .init(x: 182, y: y)) }
            for x in [-161, -54, 0, 54, 161] { lines.move(to: .init(x: x, y: -100)); lines.addLine(to: .init(x: x, y: 100)) }
            for x in [-182, 54] { lines.move(to: .init(x: x, y: 0)); lines.addLine(to: .init(x: x + 128, y: 0)) }
            court.stroke(lines, with: .color(Club.muted.opacity(0.24)), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}

struct LocalHighlight: Codable, Identifiable {
    let id: String
    let title: String
    let matchDate: Date?
    let duration: Double
    let savedAt: Date

    var match: String?
    var start: Double?
    var end: Double?

    static let changed = Notification.Name("SavedHighlightsChanged")

    static func directory(_ uid: String) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("SavedHighlights").appendingPathComponent(uid)
    }

    func movie(in directory: URL) -> URL {
        directory.appendingPathComponent(id).appendingPathComponent("clip.mov")
    }

    static func list(in directory: URL) throws -> [Self] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return [] }
        let folders = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return folders.compactMap { folder -> Self? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
                  let clip = try? JSONDecoder().decode(Self.self, from: data),
                  clip.id == folder.lastPathComponent, clip.match != nil || files.fileExists(atPath: clip.movie(in: directory).path) else { return nil }
            return clip
        }.sorted { $0.savedAt > $1.savedAt }
    }

    static func save(uid: String, match: String, title: String, matchDate: Date?,
                     start: Double, end: Double) throws {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { throw URLError(.cannotDecodeContentData) }
        let folder = try directory(uid)
        let key = "\(match)/\(Int((start * 600).rounded()))-\(Int((end * 600).rounded()))"
        let id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let target = folder.appendingPathComponent(id)
        let files = FileManager.default
        guard !files.fileExists(atPath: target.path) else { return }
        let stage = folder.appendingPathComponent("." + UUID().uuidString)
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: stage) }
        let clip = Self(id: id, title: title, matchDate: matchDate, duration: end - start, savedAt: Date(), match: match, start: start, end: end)
        try JSONEncoder().encode(clip).write(to: stage.appendingPathComponent("info.json"))
        try files.moveItem(at: stage, to: target)
        NotificationCenter.default.post(name: changed, object: uid)
        Task { try? await clip.syncToCloud(uid: uid) }
    }

    func syncToCloud(uid: String, deleted: Bool = false) async throws {
        guard let match, let start, let end, match.hasPrefix("users/\(uid)/videos/") else { return }
        try await Firestore.firestore().collection("users").document(uid).collection("highlights").document(id).setData([
            "title": String(title.prefix(300)), "match": match, "start": start, "end": end,
            "savedAt": Timestamp(date: savedAt), "deleted": deleted
        ])
    }

    @MainActor static func sync(uid: String) async throws {
        let directory = try Self.directory(uid)
        let local = try list(in: directory)
        let remote = try await Firestore.firestore().collection("users").document(uid).collection("highlights").getDocuments()
        let known = Set(remote.documents.map(\.documentID))
        for clip in local where !known.contains(clip.id) { try await clip.syncToCloud(uid: uid) }
        for doc in remote.documents {
            let row = doc.data(), folder = directory.appendingPathComponent(doc.documentID)
            guard doc.documentID.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { continue }
            if row["deleted"] as? Bool == true {
                if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
                continue
            }
            guard let title = row["title"] as? String, let match = row["match"] as? String,
                  match.hasPrefix("users/\(uid)/videos/"), let start = row["start"] as? Double,
                  let end = row["end"] as? Double, start >= 0, end > start,
                  let savedAt = row["savedAt"] as? Timestamp else { continue }
            let clip = Self(id: doc.documentID, title: title, matchDate: nil, duration: end-start,
                            savedAt: savedAt.dateValue(), match: match, start: start, end: end)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(clip).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
        }
    }
}

private extension MatchPlayback {
    func openHighlight(_ clip: LocalHighlight, in video: CloudVideo, rallyIndex: Int? = nil) {
        let sides = UserDefaults.standard.dictionary(forKey: "home.playerSides") as? [String: String]
        open(video, playerSide: sides?[video.id] ?? video.match?.review.suggestedSide)
        if let start = clip.start, let end = clip.end, start.isFinite, end.isFinite, end > start {
            playback.replayWindow(start..<end, rallyIndex: rallyIndex)
        }
    }
}

struct MatchHighlightsSection: View {
    @Environment(MatchPlayback.self) private var session
    let uid: String
    let videos: [CloudVideo]
    @State private var selected: LocalHighlight?
    @State private var error: String?

    @State private var savedRanges: Set<String> = []

    private func rangeKey(_ clip: LocalHighlight) -> String {
        "\(clip.match ?? "")/\(clip.start ?? 0)/\(clip.end ?? 0)"
    }

    private func refreshBookmarks() {
        do {
            let clips = try LocalHighlight.list(in: LocalHighlight.directory(uid))
            savedRanges = Set(clips.map(rangeKey))
        } catch { self.error = error.localizedDescription }
    }

    private var groupedClips: [RallyHighlightKind: [(video: CloudVideo, clip: LocalHighlight, rallyIndex: Int?)]] {
        var groups: [RallyHighlightKind: [(video: CloudVideo, clip: LocalHighlight, rallyIndex: Int?)]] = [:]
        for video in videos.sorted(by: CloudVideo.playedNewestFirst) {
            guard let match = video.match else { continue }
            let rallies = match.review.rallies
            for clip in matchHighlights(rallies, name: video.label) {
                let range = playbackWindow(from: rallies[clip.first].start, to: rallies[clip.last].end, duration: match.durationSeconds)
                let highlight = LocalHighlight(id: video.id + "-" + String(clip.id), title: clip.title,
                                               matchDate: video.recordedAt, duration: range.upperBound - range.lowerBound,
                                               savedAt: video.created, match: video.id, start: range.lowerBound, end: range.upperBound)
                groups[clip.kind, default: []].append((video, highlight, clip.first == clip.last ? clip.first : nil))
            }
        }
        return groups
    }

    var body: some View {
        let groups = groupedClips
        VStack(alignment: .leading, spacing: 14) {
            ForEach(RallyHighlightKind.allCases, id: \.self) { kind in
                if let clips = groups[kind] {
                    Text(kind.heading).font(.subheadline.weight(.semibold)).foregroundStyle(Club.muted)
                        .padding(.horizontal, 12).accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: highlightColumns, spacing: 2) {
                        ForEach(clips, id: \.clip.id) { video, clip, index in
                            Button { session.openHighlight(clip, in: video, rallyIndex: index) } label: {
                                HighlightTile(uid: uid, clip: clip) { try await highlightSource(video, uid: uid) }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    guard let start = clip.start, let end = clip.end else { return }
                                    do {
                                        try LocalHighlight.save(uid: uid, match: video.id, title: clip.title,
                                                                matchDate: video.recordedAt, start: start, end: end)
                                    } catch { self.error = error.localizedDescription }
                                } label: { Label("Save", systemImage: "bookmark") }
                                .disabled(savedRanges.contains(rangeKey(clip)))
                                Button { selected = clip } label: { Label("Share", systemImage: "square.and.arrow.up") }
                            }
                        }
                    }
                }
            }
            if groups.isEmpty { galleryPlaceholder("film.stack", label: "No highlights yet") }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .onAppear { refreshBookmarks() }
        .onReceive(NotificationCenter.default.publisher(for: LocalHighlight.changed)) { event in
            if event.object as? String == uid { refreshBookmarks() }
        }
        .sheet(item: $selected) { clip in
            SavedClipPlayer(clip: clip) {
                guard let video = videos.first(where: { $0.id == clip.match }) else { throw URLError(.fileDoesNotExist) }
                return try await highlightSource(video, uid: uid)
            }
        }
    }
}

struct SavedHighlightsSection: View {
    @Environment(MatchPlayback.self) private var session
    let uid: String
    let videos: [CloudVideo]
    @State private var clips: [LocalHighlight] = []
    @State private var selection: LocalHighlight?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !clips.isEmpty, let directory = try? LocalHighlight.directory(uid) {
                LazyVGrid(columns: highlightColumns, spacing: 2) {
                    ForEach(clips) { clip in
                        Button {
                            if let video = videos.first(where: { $0.id == clip.match }), clip.start != nil, clip.end != nil {
                                session.openHighlight(clip, in: video)
                            } else { selection = clip }
                        } label: {
                            HighlightTile(uid: uid, clip: clip) { try await source(clip, directory) }
                        }.buttonStyle(.plain)
                        .contextMenu {
                            Button { selection = clip } label: { Label("Share", systemImage: "square.and.arrow.up") }
                            Button("Remove saved clip", role: .destructive) {
                                Task {
                                    do {
                                        try await clip.syncToCloud(uid: uid, deleted: true)
                                        try FileManager.default.removeItem(at: directory.appendingPathComponent(clip.id))
                                        reload()
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                }
                .sheet(item: $selection) { clip in
                    SavedClipPlayer(clip: clip) {
                        try await source(clip, directory)
                    }
                }
            }
            if clips.isEmpty && error == nil {
                galleryPlaceholder("bookmark", label: "No saved highlights")
            }
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { reload() }
        .task(id: uid) {
            do { try await LocalHighlight.sync(uid: uid); reload() }
            catch { self.error = error.localizedDescription }
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalHighlight.changed)) { event in
            if event.object as? String == uid { reload() }
        }
    }

    private func source(_ clip: LocalHighlight, _ directory: URL) async throws -> URL {
        guard let match = clip.match else { return clip.movie(in: directory) }
        guard let video = videos.first(where: { $0.id == match }) else { throw URLError(.fileDoesNotExist) }
        return try await highlightSource(video, uid: uid)
    }

    private func reload() {
        do { clips = try LocalHighlight.list(in: LocalHighlight.directory(uid)); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

private let highlightColumns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 2)

func galleryPlaceholder(_ symbol: String, label: LocalizedStringKey) -> some View {
    Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity).padding(.top, 80).accessibilityLabel(Text(label))
}

@MainActor private func highlightSource(_ video: CloudVideo, uid: String) async throws -> URL {
    if let source = try video.localSource(uid: uid) { return source }
    if !video.framesOnly, let cached = try? video.originalURL(uid: uid), video.hasOriginal(at: cached) { return cached }
    if let invite = video.sharedInvite { return try await MatchSharing.playback(invite) }
    if video.framesOnly, let path = video.originalBackupPath(uid: uid) {
        return try await Storage.storage().reference().child(path).downloadURL()
    }
    guard !video.framesOnly, video.id.hasPrefix("users/\(uid)/videos/") else { throw URLError(.fileDoesNotExist) }
    return try await Storage.storage().reference().child(video.id).downloadURL()
}

// All gallery tiles share the same decoder budget, including the saved section.
private actor HighlightThumbnails {
    static let shared = HighlightThumbnails()
    private let frames: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private let disk = URLCache(memoryCapacity: 0, diskCapacity: 64 * 1024 * 1024,
                                directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                                    .appendingPathComponent("HighlightThumbnails"))
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func image(key: String, seconds: Double, source: @MainActor () async throws -> URL) async throws -> UIImage {
        if let hit = frames.object(forKey: key as NSString) { return hit }
        // Skip work for tiles that pass through the viewport during a quick swipe.
        try await Task.sleep(nanoseconds: 90_000_000)
        if active < 2 { active += 1 }
        else { await withCheckedContinuation { waiting.append($0) } }
        defer {
            if waiting.isEmpty { active -= 1 }
            else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        if let hit = frames.object(forKey: key as NSString) { return hit }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        // This URL identifies a local cache entry. No request is sent.
        let request = URLRequest(url: URL(string: "https://thumbnails.invalid/" + digest)!)
        if let data = disk.cachedResponse(for: request)?.data, let raw = UIImage(data: data),
           let image = raw.preparingForDisplay() {
            remember(image, key)
            return image
        }

        let url = try await source()
        try Task.checkCancellation()
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let result = try await withTaskCancellationHandler {
            try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        } onCancel: { generator.cancelAllCGImageGeneration() }
        try Task.checkCancellation()
        let image = UIImage(cgImage: result.image)
        remember(image, key)
        if let data = image.jpegData(compressionQuality: 0.78) {
            let response = URLResponse(url: request.url!, mimeType: "image/jpeg",
                                       expectedContentLength: data.count, textEncodingName: nil)
            disk.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
        }
        return image
    }

    private func remember(_ image: UIImage, _ key: String) {
        guard let cg = image.cgImage else { return }
        frames.setObject(image, forKey: key as NSString, cost: cg.bytesPerRow * cg.height)
    }
}

private struct HighlightTile: View {
    let uid: String
    let clip: LocalHighlight
    let source: () async throws -> URL
    @State private var frame: UIImage?
    var body: some View {
        let key = "\(uid)/\(clip.match ?? clip.id)/\(clip.start ?? 0)/\(clip.duration)"
        Color.black.aspectRatio(frame.map { $0.size.width / max(1, $0.size.height) } ?? 16.0 / 9.0, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    if let frame {
                        Image(uiImage: frame).resizable().scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height).clipped()
                    } else {
                        Image(systemName: "film").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Club.card)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text(clock(clip.duration)).font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white).shadow(color: .black, radius: 2).padding(5)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(clip.title)).accessibilityValue(Text(clock(clip.duration)))
            .task(id: key) {
                do {
                    let seconds = (clip.start ?? 0) + min(3, clip.duration / 2)
                    let image = try await HighlightThumbnails.shared.image(key: key, seconds: seconds, source: source)
                    try Task.checkCancellation()
                    frame = image
                } catch { return }
            }
    }
}

private struct SavedClipPlayer: View {
    let clip: LocalHighlight
    let source: () async throws -> URL
    @State private var player = AVPlayer()
    @State private var exportedClip: URL?
    @State private var exporting = false
    @State private var exportMessage: String?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let failure { ContentUnavailableView("Highlight unavailable", systemImage: "film", description: Text(failure)) }
                else {
                    VStack {
                        VideoPlayer(player: player)
                        HStack {
                            Button { exportClip(saveToPhotos: true) } label: { Label("Save clip to Photos", systemImage: "square.and.arrow.down") }
                            Spacer()
                            if let exportedClip {
                                ShareLink(item: exportedClip)
                            } else {
                                Button { exportClip(saveToPhotos: false) } label: { Label("Prepare to share", systemImage: "square.and.arrow.up") }
                            }
                        }
                        .labelStyle(.iconOnly)
                        .disabled(player.currentItem == nil || exporting)
                        .padding()
                        if exporting { ProgressView() }
                        if let exportMessage { Text(exportMessage).font(.footnote).padding(.bottom) }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button { dismiss() } label: { Label("Done", systemImage: "xmark") }.labelStyle(.iconOnly) }
        }
        .task {
            do {
                let asset = AVURLAsset(url: try await source())
                let item: AVPlayerItem
                if let start = clip.start, let end = clip.end {
                    let length = try await asset.load(.duration).seconds
                    let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                            end: CMTime(seconds: min(end, length), preferredTimescale: 600))
                    guard range.duration.seconds > 0 else { throw URLError(.cannotDecodeContentData) }
                    let composition = AVMutableComposition()
                    try await composition.insertTimeRange(range, of: asset, at: .zero)
                    if let sourceTrack = try await asset.loadTracks(withMediaType: .video).first,
                       let target = composition.tracks(withMediaType: .video).first {
                        target.preferredTransform = try await sourceTrack.load(.preferredTransform)
                    }
                    item = AVPlayerItem(asset: composition)
                } else { item = AVPlayerItem(asset: asset) }
                try Task.checkCancellation()
                player.replaceCurrentItem(with: item)
                player.play()
            } catch {
                if !Task.isCancelled { failure = String(localized: "The original video could not be opened.") }
            }
        }
        .onDisappear {
            player.pause()
            if let exportedClip { try? FileManager.default.removeItem(at: exportedClip) }
        }
    }

    private func exportClip(saveToPhotos: Bool) {
        guard !exporting, let asset = player.currentItem?.asset else { return }
        exporting = true
        exportMessage = nil
        Task {
            defer { exporting = false }
            do {
                if saveToPhotos {
                    let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                    guard permission == .authorized || permission == .limited else {
                        exportMessage = String(localized: "Allow Rallytics to add clips to Photos in Settings.")
                        return
                    }
                }
                if exportedClip == nil {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
                    try await ClipWatermark.export(asset, to: url)
                    exportedClip = url
                }
                if saveToPhotos, let exportedClip {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: exportedClip, options: nil)
                    }
                    exportMessage = String(localized: "Clip saved to Photos.")
                }
            } catch {
                exportMessage = error.localizedDescription
            }
        }
    }
}
