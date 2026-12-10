import Foundation
import Observation

@MainActor @Observable final class CourtAPI {
    var baseURL: String { didSet { UserDefaults.standard.set(baseURL, forKey: "server") } }
    var token: String { didSet { UserDefaults.standard.set(token, forKey: "devToken") } }
    var matches: [CourtMatch] = []
    var error: String?
    init() {
        // Migrate the development build away from Mac/loopback endpoints.
        let saved = UserDefaults.standard.string(forKey: "server") ?? ""
        let configured = Bundle.main.object(forInfoDictionaryKey: "BOCBackendURL") as? String ?? ""
        baseURL = URL(string: saved)?.scheme == "https" ? saved : configured
        token = UserDefaults.standard.string(forKey: "devToken") ?? ""
    }
    func request(_ path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        guard !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "BetterOnCourt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chưa cấu hình API online. Thêm địa chỉ HTTPS trong Cài đặt."])
        }
        guard let base = URL(string: baseURL), base.scheme == "https", base.host != nil,
              let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }
    func checked(_ data: Data, _ response: URLResponse) throws -> Data {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"]
            throw NSError(domain: "BetterOnCourt", code: 1, userInfo: [NSLocalizedDescriptionKey: message.map { String(describing: $0) } ?? "Không kết nối được backend."])
        }
        return data
    }
    func fetch<T: Decodable>(_ path: String, method: String = "GET", json: [String: Any]? = nil) async throws -> T {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await URLSession.shared.data(for: request(path, method: method, body: body))
        return try JSONDecoder().decode(T.self, from: checked(data, response))
    }
    func refresh() async {
        do { matches = try await fetch("/matches"); error = nil }
        catch { self.error = error.localizedDescription }
    }
    func create(title: String, near: String, far: String, nearScore: Int, farScore: Int) async throws -> CourtMatch {
        try await fetch("/matches", method: "POST", json: ["title":title,"near":near,"far":far,"starting_near":nearScore,"starting_far":farScore])
    }
    func upload(_ file: URL, match: CourtMatch) async throws {
        let current: CourtMatch = try await fetch("/matches/\(match.id)")
        if current.status == "processing" || current.status == "review" { await refresh(); return }
        var req = try request("/matches/\(match.id)/upload", method: "PUT")
        req.timeoutInterval = 3600
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.upload(for: req, fromFile: file)
        _ = try checked(data, response)
        await refresh()
    }
    func remove(_ match: CourtMatch) async throws {
        let (data, response) = try await URLSession.shared.data(for: request("/matches/\(match.id)", method: "DELETE"))
        _ = try checked(data, response)
        await refresh()
    }
    func video(_ path: String) async throws -> URL {
        let (temporary, response) = try await URLSession.shared.download(for: request(path))
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw URLError(.badServerResponse) }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }
}
