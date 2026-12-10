import AVFoundation
import CoreGraphics
import simd

// Image coordinates match the tracking pipeline's upright 1280 × 720 space.
struct CourtCalibration: Codable, Equatable {
    let corners: [CGPoint]
    let manual: Bool
    struct Interval: Codable, Equatable {
        let start, end: Double
        let view: Int
    }
    var otherViews: [[CGPoint]]?
    var intervals: [Interval]?
    static let reference = CourtCalibration(corners: [
        CGPoint(x: 256.66, y: 536.03), CGPoint(x: 1049.61, y: 558.81),
        CGPoint(x: 910.35, y: 480.49), CGPoint(x: 410.17, y: 468.22)
    ], manual: false)

    static func file(for source: URL) -> URL { source.appendingPathExtension("court-v1.json") }

    var projection: CourtProjection? { CourtProjection(corners) }
}

struct CourtProjection {
    private let forward: simd_double3x3
    private let inverse: simd_double3x3

    init?(_ corners: [CGPoint]) {
        guard corners.count == 4, corners.allSatisfy({ (0...1280).contains($0.x) && (0...720).contains($0.y) }) else { return nil }
        let p = corners.map { SIMD2<Double>($0.x, $0.y) }
        guard p[1].x - p[0].x > 50, p[2].x - p[3].x > 40,
              p[0].y - p[3].y > 12, p[1].y - p[2].y > 12 else { return nil }
        let a = p[1]-p[2], b = p[3]-p[2], c = p[0]-p[1]+p[2]-p[3]
        let det = a.x*b.y - b.x*a.y
        guard abs(det) > 1 else { return nil }
        let g = (c.x*b.y - b.x*c.y)/det, h = (a.x*c.y - c.x*a.y)/det
        let u = p[1]*(1+g)-p[0], v = p[3]*(1+h)-p[0]
        let m = simd_double3x3(columns: (SIMD3(u.x,u.y,g), SIMD3(v.x,v.y,h), SIMD3(p[0].x,p[0].y,1)))
        guard abs(m.determinant) > 1, [0.0, 1.0].allSatisfy({ x in
            [0.0, 13.4].allSatisfy { 1 + g*x + h*($0-4.72)/3.96 > 0.01 }
        }) else { return nil }
        forward = m
        inverse = m.inverse
    }
    func image(_ x: Double, _ y: Double) -> CGPoint {
        let p = forward * SIMD3(x/6.1,(y-4.72)/3.96,1)
        return CGPoint(x:p.x/p.z, y:p.y/p.z)
    }
    func metres(_ point: CGPoint) -> CGPoint {
        let p = inverse * SIMD3(point.x,point.y,1)
        return CGPoint(x:6.1*p.x/p.z, y:4.72+3.96*p.y/p.z)
    }
}

private struct PaintFrame {
    var bytes = [UInt8](repeating: 0, count: 1280*720)
    init?(_ image: CGImage) {
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 1280, height: 720,
                bitsPerComponent: 8, bytesPerRow: 1280, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1280, height: 720))
            return true
        }
        if !ok { return nil }
    }
    func strength(_ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x-a.x, dy = b.y-a.y, length = hypot(dx,dy)
        guard length > 10 else { return 0 }
        let nx = -dy/length, ny = dx/length
        var hits = 0, count = 0
        for i in 0..<64 {
            let t = (Double(i)+0.5)/64, x = a.x+dx*t, y = a.y+dy*t
            guard x >= 8, x < 1272, y >= 8, y < 712 else { continue }
            func pixel(_ offset: Double) -> Int {
                Int(bytes[Int(y+ny*offset+0.5)*1280+Int(x+nx*offset+0.5)])
            }
            let paint = max(pixel(-1),pixel(0),pixel(1))
            if paint > max(pixel(-6),pixel(6))+9 { hits += 1 }
            count += 1
        }
        return count >= 15 ? Double(hits)/Double(count) : 0
    }
    func confidence(_ map: CourtProjection) -> Double {
        var scores = [0.0,0.46,5.64,6.1].map { strength(map.image($0,0.6),map.image($0,12.4)) }
        scores += [4.72,8.68].map { strength(map.image(0.15,$0),map.image(5.95,$0)) }
        scores.append(strength(map.image(3.05,0.5),map.image(3.05,4.5)))
        return scores.sorted()[1...4].reduce(0,+)/4
    }
    // Fit the paint itself. The two endpoints may shift independently with camera tilt or zoom.
    func fit(_ a: CGPoint, _ b: CGPoint, radius: Int) -> (CGPoint,CGPoint) {
        let len = hypot(b.x-a.x,b.y-a.y)
        let nx = -(b.y-a.y)/len, ny = (b.x-a.x)/len
        func shifted(_ p: CGPoint, _ offset: Int) -> CGPoint {
            CGPoint(x:p.x+Double(offset)*nx,y:p.y+Double(offset)*ny)
        }
        var best = -1.0, first = 0, last = 0
        func search(_ aa: ClosedRange<Int>, _ bb: ClosedRange<Int>, step: Int) {
            for u in stride(from:aa.lowerBound, through:aa.upperBound, by:step) {
                for v in stride(from:bb.lowerBound, through:bb.upperBound, by:step) {
                    let score = strength(shifted(a,u),shifted(b,v)) - Double(abs(u)+abs(v))*0.001
                    if score > best { best = score; first = u; last = v }
                }
            }
        }
        search(-radius...radius,-radius...radius,step:4)
        search((first-4)...(first+4),(last-4)...(last+4),step:1)
        return (shifted(a,first),shifted(b,last))
    }
    // Vote for painted lines across the floor before assigning them badminton-court coordinates.
    // A side line is x = offset + slope * (y - 600); a cross line is y = offset + slope * (x - 640).
    private struct Line {
        let slope, offset: Double
        let votes: Int
        func intersect(_ cross: Line) -> CGPoint {
            let x = (offset + slope * (cross.offset - 600 - 640 * cross.slope)) / (1 - slope * cross.slope)
            return CGPoint(x: x, y: cross.offset + cross.slope * (x - 640))
        }
    }

    private func floorLines(side: Bool) -> [Line] {
        var pixels: [(x: Int, y: Int)] = []
        for y in stride(from: 245, to: 712, by: side ? 3 : 1) {
            for x in stride(from: 8, to: 1272, by: side ? 1 : 4) {
                let i = y * 1280 + x, step = side ? 7 : 4 * 1280
                if Int(bytes[i]) > Int(max(bytes[i-step], bytes[i+step])) + 8 {
                    pixels.append((x,y))
                }
            }
        }
        var peaks: [Line] = []
        let steps = side ? -108...108 : -15...15
        for index in steps {
            let slope = Double(index) * (side ? 0.05 : 0.005)
            if side && abs(slope) < 0.15 { continue }
            var votes = [Int](repeating: 0, count: side ? 880 : 360)
            for p in pixels {
                let offset = side ? Double(p.x) - slope * Double(p.y-600) + 240 : Double(p.y) - slope * Double(p.x-640)
                let bin = Int(offset / 2)
                if votes.indices.contains(bin) { votes[bin] += 1 }
            }
            for bin in 1..<votes.count-1 where votes[bin] >= 18 && votes[bin] >= votes[bin-1] && votes[bin] > votes[bin+1] {
                peaks.append(Line(slope: slope, offset: Double(2*bin+1) - (side ? 240 : 0), votes: votes[bin]))
            }
        }
        var selected: [Line] = []
        for line in peaks.sorted(by: { $0.votes > $1.votes }) {
            if selected.contains(where: { abs($0.offset-line.offset) < (side ? 14 : 5) && abs($0.slope-line.slope) < (side ? 0.28 : 0.025) }) { continue }
            selected.append(line)
            if selected.count == (side ? 55 : 32) { break }
        }
        return selected
    }

    func globalCandidates() -> [CourtCalibration] {
        let sides = floorLines(side: true), crosses = floorLines(side: false)
        var ranked: [(Double, CourtCalibration)] = []
        var cutoff = 0.40
        for left in sides where left.slope < 0 {
            for right in sides where right.slope > 0 {
                for near in crosses {
                    let a = left.intersect(near), b = right.intersect(near)
                    let width = b.x-a.x, mid = (a.x+b.x)/2
                    guard (350...1260).contains(width), (280...1000).contains(mid),
                          a.x >= 0, b.x < 1280 else { continue }
                    for far in crosses where near.offset-far.offset > 22 && near.offset-far.offset < 180 && abs(near.slope-far.slope) < 0.06 {
                        let aligned = Line(slope: near.slope, offset: far.offset, votes: far.votes)
                        let c = right.intersect(aligned), d = left.intersect(aligned)
                        guard (0.35...0.87).contains((c.x-d.x)/width) else { continue }
                        let candidate = CourtCalibration(corners: [a,b,c,d], manual: false)
                        guard let map = candidate.projection else { continue }
                        // These three markings are independent of the four generating lines.
                        let centre = strength(map.image(3.05,0.5),map.image(3.05,4.5))
                        guard centre > 0.25 else { continue }
                        let inner = [0.46,5.64].map { strength(map.image($0,0.6),map.image($0,12.4)) }
                        let score = (centre + inner[0] + inner[1])/3
                        if score > cutoff {
                            ranked.append((score,candidate))
                            if ranked.count >= 48 {
                                ranked.sort { $0.0 > $1.0 }
                                ranked.removeLast(24)
                                cutoff = ranked.last!.0
                            }
                        }
                    }
                }
            }
        }
        return ranked.sorted { $0.0 > $1.0 }.prefix(24).map { $0.1 }
    }
    func candidate(_ seed: CourtProjection, radius: Int) -> CourtCalibration? {
        let left = fit(seed.image(0,2),seed.image(0,11),radius:radius)
        let right = fit(seed.image(6.1,2),seed.image(6.1,11),radius:radius)
        let near = fit(seed.image(0.2,4.72),seed.image(5.9,4.72),radius:min(48,radius))
        let far = fit(seed.image(0.2,8.68),seed.image(5.9,8.68),radius:min(48,radius))
        func cross(_ a: (CGPoint,CGPoint), _ b: (CGPoint,CGPoint)) -> CGPoint? {
            let dx=a.1.x-a.0.x, dy=a.1.y-a.0.y, ex=b.1.x-b.0.x, ey=b.1.y-b.0.y
            let det=dx*ey-dy*ex
            guard abs(det)>1 else { return nil }
            let t=((b.0.x-a.0.x)*ey-(b.0.y-a.0.y)*ex)/det
            return CGPoint(x:a.0.x+t*dx,y:a.0.y+t*dy)
        }
        let points = [cross(left,near),cross(right,near),cross(right,far),cross(left,far)].compactMap { $0 }
        return CourtProjection(points) == nil ? nil : CourtCalibration(corners:points,manual:false)
    }
}

enum CourtScanner {
    static func frame(_ source: URL, at fraction: Double) throws -> CGImage {
        let asset = AVURLAsset(url:source)
        let generator = AVAssetImageGenerator(asset:asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width:1280,height:1280)
        return try generator.copyCGImage(at: CMTime(seconds:asset.duration.seconds*fraction,preferredTimescale:600),actualTime:nil)
    }
    static func resolve(_ source: URL) throws -> CourtCalibration {
        let file = CourtCalibration.file(for:source)
        if let data = try? Data(contentsOf:file), let saved = try? JSONDecoder().decode(CourtCalibration.self,from:data),
           saved.projection != nil { return saved }
        func samples(_ fractions: [Double]) -> [PaintFrame] {
            fractions.compactMap { f in
                autoreleasepool { (try? frame(source, at: f)).flatMap(PaintFrame.init) }
            }
        }
        let anchors = [0.2, 0.5, 0.8]
        let frames = samples(anchors)
        guard frames.count == anchors.count else { throw CourtScanError.needsCorners }
        var result: CourtCalibration
        if let fixed = fit(frames) {
            result = fixed
        } else {
            var views: [CourtCalibration] = []
            for (index, fraction) in anchors.enumerated() {
                if views.contains(where: { view in view.projection.map { frames[index].confidence($0) >= 0.64 } == true }) { continue }
                let nearby = samples([fraction - 0.02, fraction + 0.02])
                if nearby.count == 2, let view = fit([nearby[0], frames[index], nearby[1]], reference: views.first) {
                    views.append(view)
                }
            }
            guard let first = views.first else { throw CourtScanError.needsCorners }
            result = first
            result.otherViews = views.dropFirst().map(\.corners)
            let maps = views.compactMap(\.projection)
            let duration = AVURLAsset(url: source).duration.seconds
            guard duration.isFinite, duration > 0 else { throw CourtScanError.needsCorners }
            func view(at seconds: Double) -> Int? {
                guard let frame = samples([min(seconds / duration, 0.999)]).first else { return nil }
                let scores = maps.map { frame.confidence($0) }
                guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] >= 0.55 else { return nil }
                return best
            }
            var spans: [CourtCalibration.Interval] = []
            func record(_ lo: Double, _ hi: Double, _ a: Int?, _ b: Int?) {
                if a != b {
                    guard hi - lo > 0.75 else { return }
                    let mid = (lo + hi) / 2, middleView = view(at: mid)
                    record(lo, mid, a, middleView)
                    record(mid, hi, middleView, b)
                } else if let a {
                    if let prev = spans.last, prev.view == a, prev.end == lo {
                        spans[spans.count - 1] = .init(start: prev.start, end: hi, view: a)
                    } else { spans.append(.init(start: lo, end: hi, view: a)) }
                }
            }
            var time = 0.0, previous = view(at: 0)
            while time < duration {
                let next = min(time + 5, duration), current = view(at: next)
                record(time, next, previous, current)
                previous = current
                time = next
            }
            guard !spans.isEmpty else { throw CourtScanError.needsCorners }
            result.intervals = spans
        }
        try JSONEncoder().encode(result).write(to: file, options: .atomic)
        return result
    }

    private static func fit(_ frames: [PaintFrame], reference: CourtCalibration? = nil) -> CourtCalibration? {
        let preset = CourtCalibration.reference
        guard let seed = preset.projection, frames.count == 3 else { return nil }
        func validate(_ map: CourtProjection) -> Double { frames.map { $0.confidence(map) }.min() ?? 0 }
        var result = preset, best = validate(seed)
        if best < 0.78 {
            for frame in frames {
                for radius in [16,32,64] {
                    guard let candidate = frame.candidate(seed, radius: radius), let map = candidate.projection else { continue }
                    let confidence = validate(map)
                    if confidence > best { best = confidence; result = candidate }
                }
            }
        }
        if best < 0.64 {
            var median = frames[0]
            for i in median.bytes.indices {
                let a = frames[0].bytes[i], b = frames[1].bytes[i], c = frames[2].bytes[i]
                median.bytes[i] = max(min(a,b), min(max(a,b),c))
            }
            for candidate in median.globalCandidates() {
                guard let map = candidate.projection else { continue }
                for fitted in [candidate, median.candidate(map, radius: 8)].compactMap({ $0 }) {
                    guard let fit = fitted.projection else { continue }
                    if let reference {
                        // After a camera bump, a service box misidentified as the full court is often half as wide.
                        let width = fitted.corners[1].x - fitted.corners[0].x
                        let previousWidth = reference.corners[1].x - reference.corners[0].x
                        guard (0.7...1.5).contains(width / previousWidth) else { continue }
                    }
                    let score = validate(fit)
                    if score > best { best = score; result = fitted }
                }
            }
        }
        return best >= 0.64 ? result : nil
    }
}
enum CourtScanError: Error { case needsCorners }
