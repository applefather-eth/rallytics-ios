import SwiftUI
import AVKit

struct MatchDetailView: View {
    @Environment(CourtAPI.self) private var api
    @State var match: CourtMatch
    @State private var player: AVPlayer?
    @State private var localVideo: URL?
    @State private var videoLoading = false
    @State private var selected: Rally?
    @State private var adding = false
    @State private var error: String?
    @State private var rate: Float = 1
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let player {
                    VideoPlayer(player: player).frame(height: 235).clipShape(RoundedRectangle(cornerRadius: 20))
                    Picker("Tốc độ phát", selection: $rate) {
                        Text("0.25×").tag(Float(0.25)); Text("0.5×").tag(Float(0.5)); Text("1×").tag(Float(1))
                    }.pickerStyle(.segmented).onChange(of: rate) { _, value in player.defaultRate = value; if player.rate != 0 { player.rate = value } }
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "play.rectangle").font(.system(size: 44)).foregroundStyle(.mint)
                        if videoLoading { ProgressView("Đang tải bản xem trước…") }
                        else if match.video_path != nil { Button("Mở video") { Task { await openVideo() } }.buttonStyle(.bordered) }
                        else { Text(match.statusLabel).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity).frame(height: 220).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
                }
                Text(match.message).font(.subheadline).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
                HStack {
                    stat("Pha cầu", "\(match.summary.rallies)")
                    stat("Đã xác nhận", "\(match.summary.confirmed)")
                    stat("Điểm tạm tính", "\(match.summary.score[0])–\(match.summary.score[1])")
                }
                HStack {
                    Text("Xem lại từng pha").font(.title3.bold()); Spacer()
                    Button { adding = true } label: { Image(systemName: "plus.circle.fill").font(.title2) }.disabled(match.status != "review")
                }
                if match.rallies.isEmpty {
                    Text("Chưa có pha cầu. Khi video sẵn sàng, nhấn + để đánh dấu thời gian của một pha.").foregroundStyle(.secondary)
                }
                ForEach(Array(match.rallies.enumerated()), id: \.element.id) { index, rally in
                    HStack {
                        Button {
                            player?.seek(to: CMTime(seconds: rally.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                            player?.playImmediately(atRate: rate)
                        } label: {
                            HStack {
                                Text(String(format: "%02d", index + 1)).font(.title3.monospacedDigit().bold()).foregroundStyle(.mint).frame(width: 34)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("\(timestamp(rally.start)) → \(timestamp(rally.end))").font(.subheadline.bold())
                                    Text(rally.confirmed ? "Đã xác nhận" : "Cần kiểm tra").font(.caption).foregroundStyle(rally.confirmed ? .mint : .orange)
                                }
                                Spacer()
                                Text("\(rally.score[0])–\(rally.score[1])").monospacedDigit()
                            }
                        }.buttonStyle(.plain)
                        Button { selected = rally } label: { Image(systemName: "pencil.circle").font(.title2) }.padding(.leading, 8)
                    }.padding(16).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
                }
            }.padding(20)
        }.navigationTitle(match.title).navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selected) { rally in RallyEditor(match: match, rally: rally) { match = $0 } }
            .sheet(isPresented: $adding) { RallyEditor(match: match, rally: nil) { match = $0 } }
            .task {
                while !Task.isCancelled {
                    do {
                        match = try await api.fetch("/matches/\(match.id)")
                        try await Task.sleep(for: .seconds(5))
                    } catch is CancellationError { break }
                    catch { self.error = error.localizedDescription; break }
                }
            }
            .onDisappear { player?.pause(); player = nil; if let localVideo { try? FileManager.default.removeItem(at: localVideo) }; localVideo = nil }
    }
    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) { Text(value).font(.title2.bold()); Text(title).font(.caption).foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12).background(.mint.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }
    private func openVideo() async {
        guard let path = match.video_path else { return }
        videoLoading = true; error = nil
        defer { videoLoading = false }
        do { let url = try await api.video(path); localVideo = url; player = AVPlayer(url: url) }
        catch { self.error = error.localizedDescription }
    }
}
struct RallyEditor: View {
    @Environment(CourtAPI.self) private var api
    @Environment(\.dismiss) private var dismiss
    let match: CourtMatch
    let rally: Rally?
    let onSave: (CourtMatch) -> Void
    @State private var start: Double
    @State private var end: Double
    @State private var winner: String
    @State private var confirmed: Bool
    @State private var busy = false
    @State private var error: String?
    @State private var confirmDelete = false
    init(match: CourtMatch, rally: Rally?, onSave: @escaping (CourtMatch) -> Void) {
        self.match = match; self.rally = rally; self.onSave = onSave
        _start = State(initialValue: rally?.start ?? 0)
        _end = State(initialValue: rally?.end ?? min(10, match.duration))
        _winner = State(initialValue: rally?.winner ?? "")
        _confirmed = State(initialValue: rally?.confirmed ?? false)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("Thời gian (giây)") {
                    TextField("Bắt đầu", value: $start, format: .number).keyboardType(.decimalPad)
                    TextField("Kết thúc", value: $end, format: .number).keyboardType(.decimalPad)
                }
                Section("Người thắng pha") {
                    Picker("Người thắng", selection: $winner) {
                        Text("Chưa xác định").tag(""); Text(match.near).tag("N"); Text(match.far).tag("F")
                    }
                    Toggle("Tôi đã kiểm tra pha này", isOn: $confirmed)
                    Text("Backend sẽ cập nhật điểm các pha tiếp theo sau khi lưu.").font(.caption).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red) }
                if rally != nil { Button("Xóa pha nhận nhầm", role: .destructive) { confirmDelete = true }.disabled(busy) }
            }.navigationTitle(rally == nil ? "Thêm pha cầu" : "Kiểm tra pha cầu")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Hủy") { dismiss() }.disabled(busy) }
                    ToolbarItem(placement: .confirmationAction) { Button("Lưu") { Task { await save() } }.disabled(busy) }
                }
                .confirmationDialog("Xóa pha này?", isPresented: $confirmDelete) {
                    Button("Xóa pha", role: .destructive) { Task { await save(deleting: true) } }
                }
                .interactiveDismissDisabled(busy)
        }
    }
    private func save(deleting: Bool = false) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let path = "/matches/\(match.id)/rallies" + (rally.map { "/\($0.id)" } ?? "")
            let result: CourtMatch = try await api.fetch(path, method: deleting ? "DELETE" : (rally == nil ? "POST" : "PUT"), json: deleting ? nil : ["start":start,"end":end,"winner":winner.isEmpty ? NSNull() : winner as Any,"confirmed":confirmed])
            onSave(result); await api.refresh(); dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
