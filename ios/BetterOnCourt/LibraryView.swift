import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(CourtAPI.self) private var api
    @State private var showUpload = false
    @State private var pendingDelete: CourtMatch?
    @State private var demoLoading = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("RALLYTICS").font(.caption.bold()).tracking(3).foregroundStyle(.mint)
                    Text("Mỗi pha cầu,\nmột bước tiến.").font(.system(size: 36, weight: .bold, design: .rounded))
                    Text("Xem lại trận đấu. Hiểu cách bạn chơi.").foregroundStyle(.secondary)
                    Button { showUpload = true } label: {
                        Label("Thêm trận đấu", systemImage: "plus.circle.fill").font(.headline).frame(maxWidth: .infinity).padding(10)
                    }.buttonStyle(.borderedProminent).foregroundStyle(.black).padding(.top, 10)
                }.padding(24).background(.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 28))
                if let error = api.error {
                    VStack(alignment: .leading) {
                        Label("Chưa kết nối được server", systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("Thử lại") { Task { await api.refresh() } }
                    }
                }
                HStack { Text("Trận đấu của bạn").font(.title3.bold()); Spacer(); Text("\(api.matches.count)").foregroundStyle(.secondary) }
                if api.matches.isEmpty {
                    ContentUnavailableView("Bắt đầu từ một trận đấu", systemImage: "figure.badminton", description: Text("Tải video quay cố định sau sân hoặc khám phá trận mẫu."))
                }
                ForEach(api.matches) { match in
                    NavigationLink { MatchDetailView(match: match) } label: { MatchCard(match: match) }
                        .buttonStyle(.plain)
                        .contextMenu { Button("Xóa trận", role: .destructive) { pendingDelete = match } }
                }
                Button { Task {
                    demoLoading = true
                    defer { demoLoading = false }
                    do { let _: CourtMatch = try await api.fetch("/demo", method: "POST"); await api.refresh() }
                    catch { api.error = error.localizedDescription }
                } } label: { Label(demoLoading ? "Đang mở…" : "Khám phá trận mẫu", systemImage: "play.circle") }
                    .disabled(demoLoading)
            }.padding(20)
        }.background(Color.black).navigationTitle("Trận đấu").navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showUpload) { UploadView() }
            .confirmationDialog("Xóa trận và video trên backend?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
                Button("Xóa trận", role: .destructive) {
                    guard let match = pendingDelete else { return }
                    Task { do { try await api.remove(match) } catch { api.error = error.localizedDescription } }
                }
            }
            .refreshable { await api.refresh() }
            .task {
                while !Task.isCancelled {
                    await api.refresh()
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                }
            }
    }
}
struct MatchCard: View {
    let match: CourtMatch
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "figure.badminton").font(.title).foregroundStyle(.mint).frame(width: 56, height: 70).background(.mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 7) {
                Text(match.title).font(.headline)
                Text("\(match.near) · \(match.far)").font(.subheadline).foregroundStyle(.secondary)
                Text("\(match.statusLabel)  ·  \(match.summary.rallies) pha  ·  \(timestamp(match.duration))").font(.caption).foregroundStyle(.mint)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }.padding(16).background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 22))
    }
}
struct UploadView: View {
    @Environment(CourtAPI.self) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var title = "Buổi cầu lông của tôi"
    @State private var near = "Bạn"
    @State private var far = "Đối thủ"
    @State private var nearScore = 0
    @State private var farScore = 0
    @State private var pickFile = false
    @State private var selectedFile: URL?
    @State private var created: CourtMatch?
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                Section("Video trận đơn") {
                    Text("Quay cố định từ sau sân, thấy rõ toàn sân. Tối đa 60 phút / 4 GB.").foregroundStyle(.secondary)
                    Button(selectedFile?.lastPathComponent ?? "Chọn video từ Files") { pickFile = true }.disabled(busy || created != nil)
                }
                Section("Thông tin trận") {
                    TextField("Tên trận", text: $title)
                    TextField("Người gần camera", text: $near)
                    TextField("Người xa camera", text: $far)
                    Stepper("Điểm đầu: \(nearScore) – \(farScore) (gần)", value: $nearScore, in: 0...99)
                    Stepper("Điểm người xa: \(farScore)", value: $farScore, in: 0...99)
                }.disabled(busy || created != nil)
                Section {
                    Button { Task { await submit() } } label: {
                        HStack { if busy { ProgressView() }; Text(busy ? "Đang tải video…" : "Tải lên và chuẩn bị video") }
                    }.disabled(selectedFile == nil || busy || title.trimmingCharacters(in: .whitespaces).isEmpty || near.isEmpty || far.isEmpty)
                    Text("Giữ app mở trong lúc tải lên ở bản phát triển này. Sau khi tải xong, backend tiếp tục xử lý khi bạn rời app.").font(.caption).foregroundStyle(.secondary)
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }.navigationTitle("Thêm trận đấu").toolbar { ToolbarItem(placement: .cancellationAction) { Button("Đóng") { dismiss() }.disabled(busy) } }
                .interactiveDismissDisabled(busy)
                .fileImporter(isPresented: $pickFile, allowedContentTypes: [.movie]) { result in
                    switch result { case .success(let url): selectedFile = url; case .failure(let e): error = e.localizedDescription }
                }
        }
    }
    private func submit() async {
        guard let file = selectedFile else { return }
        busy = true; error = nil
        defer { busy = false }
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        do {
            let match: CourtMatch
            if let created { match = created } else {
                match = try await api.create(title: title, near: near, far: far, nearScore: nearScore, farScore: farScore)
                created = match
            }
            try await api.upload(file, match: match)
            dismiss()
        } catch { self.error = error.localizedDescription; await api.refresh() }
    }
}
