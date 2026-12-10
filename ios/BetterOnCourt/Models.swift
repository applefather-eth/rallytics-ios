import Foundation

struct Rally: Codable, Identifiable, Hashable {
    let id: String
    var start: Double
    var end: Double
    var winner: String?
    var confirmed: Bool
    var score: [Int]
}
struct MatchSummary: Codable {
    let rallies: Int
    let confirmed: Int
    let playing_seconds: Double
    let score: [Int]
}
struct CourtMatch: Codable, Identifiable {
    let id: String
    var title: String
    var near: String
    var far: String
    var status: String
    var message: String
    var duration: Double
    var video_path: String?
    var rallies: [Rally]
    var summary: MatchSummary
    var statusLabel: String {
        switch status {
        case "awaiting_upload": "Chờ video"
        case "processing": "Đang xử lý"
        case "failed": "Cần thử lại"
        default: "Xem lại"
        }
    }
}
func timestamp(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%02d:%02d", s / 60, s % 60)
}
