import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// RLYFRM01, duration in microseconds (UInt64 BE), then length-prefixed JPEGs
// (UInt32 BE) in chronological order. Frame i represents time i / 3.
enum FramePackage {
    static let contentType = "application/vnd.rallytics.frames"
    static let maxBytes = 512 * 1024 * 1024

    // FFmpeg fps=3 rounds input timestamps to the nearest output slot and keeps
    // the last frame before the half-slot boundary. Keep i/3 as the label.
    static func sampleTime(index: Int, duration: Double) -> CMTime {
        let lastTick = max(0, Int64((duration * 60000).rounded(.up)) - 1)
        return CMTime(value: min(Int64(index) * 20000 + 9999, lastTick), timescale: 60000)
    }

    static func encode(source: URL, output: URL, progress: (Double) async -> Void) async throws {
        let asset = AVURLAsset(url: source)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, seconds <= 3600 else { throw URLError(.cannotDecodeContentData) }
        let micros = UInt64(max(1, (seconds * 1_000_000).rounded()))
        let count = Int((micros * 3 + 999_999) / 1_000_000)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // A trimmed movie may start between sample times. Keep exact decoding for
        // normal frames and use the nearest sample only when a timestamp has no image.
        let nearest = AVAssetImageGenerator(asset: asset)
        nearest.appliesPreferredTrackTransform = true
        nearest.maximumSize = generator.maximumSize
        nearest.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 6)
        nearest.requestedTimeToleranceAfter = nearest.requestedTimeToleranceBefore
        if #available(iOS 18.0, macOS 15.0, *) {
            generator.dynamicRangePolicy = .matchSource
            nearest.dynamicRangePolicy = .matchSource
        }
        let context = CIContext(options: [.cacheIntermediates: false])
        // Resume only frames produced by this sampling and encoding policy.
        let partial = output.appendingPathExtension("v2.partial")
        try? FileManager.default.removeItem(at: output.appendingPathExtension("partial"))
        var header = Data("RLYFRM01".utf8)
        withUnsafeBytes(of: micros.bigEndian) { header.append(contentsOf: $0) }
        if !FileManager.default.fileExists(atPath: partial.path) { try header.write(to: partial, options: .atomic) }
        let file = try FileHandle(forUpdating: partial)
        defer { try? file.close() }
        let frameBudget = (maxBytes - header.count) / count - 4
        let completed = try resume(file, header: header, count: count, budget: frameBudget)
        await progress(Double(completed) / Double(count))
        // Batch decode nearby times. Place by requested time even if AVFoundation
        // delivers results out of order, and keep memory bounded on long matches.
        for start in stride(from: completed, to: count, by: 30) {
            try Task.checkCancellation()
            let times = (start..<min(count, start + 30)).map { sampleTime(index: $0, duration: seconds) }
            var frames = [Int: Data]()
            for await result in generator.images(for: times) {
                try Task.checkCancellation()
                let image: CGImage
                do { image = try result.image }
                catch {
                    try Task.checkCancellation()
                    image = try await nearest.image(at: result.requestedTime).image
                }
                let index = Int(result.requestedTime.convertScale(3, method: .roundTowardZero).value)
                frames[index] = try jpeg(image, budget: frameBudget, context: context)
            }
            for index in start..<(start + times.count) {
                guard let jpeg = frames[index] else { throw URLError(.cannotDecodeContentData) }
                try withUnsafeBytes(of: UInt32(jpeg.count).bigEndian) { try file.write(contentsOf: Data($0)) }
                try file.write(contentsOf: jpeg)
            }
            await progress(Double(start + times.count) / Double(count))
        }
        try file.synchronize()
        try FileManager.default.moveItem(at: partial, to: output)
    }

    // The package itself is the checkpoint. Only append after the last complete JPEG.
    private static func resume(_ file: FileHandle, header: Data, count: Int, budget: Int) throws -> Int {
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        guard try file.read(upToCount: header.count) == header else {
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: header)
            return 0
        }
        var offset = UInt64(header.count)
        var frames = 0
        while frames < count, offset + 4 <= size {
            guard let prefix = try file.read(upToCount: 4), prefix.count == 4 else { break }
            let length = prefix.reduce(0) { $0 * 256 + Int($1) }
            let next = offset + 4 + UInt64(length)
            guard (4...budget).contains(length), next <= size,
                  try file.read(upToCount: 2) == Data([0xff, 0xd8]) else { break }
            try file.seek(toOffset: next - 2)
            guard try file.read(upToCount: 2) == Data([0xff, 0xd9]) else { break }
            offset = next
            frames += 1
        }
        try file.truncate(atOffset: offset)
        try file.seek(toOffset: offset)
        return frames
    }

    private static func jpeg(_ input: CGImage, budget: Int, context: CIContext) throws -> Data {
        var image = input
        if let space = input.colorSpace, CGColorSpaceIsHLGBased(space) || CGColorSpaceIsPQBased(space) {
            // The reference FFmpeg pipeline preserves nonlinear source values in
            // its 8-bit JPEGs. Avoid a separate HDR-to-SDR tone map in ImageIO.
            let ci = CIImage(cgImage: input)
            guard let rgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let encoded = context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: space),
                  let tagged = encoded.copy(colorSpace: rgb) else { throw URLError(.cannotDecodeContentData) }
            image = tagged
        }
        for quality in [0.45, 0.30, 0.20, 0.10] {
            let data = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw URLError(.cannotCreateFile)
            }
            CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { throw URLError(.cannotCreateFile) }
            if data.length <= budget { return data as Data }
        }
        throw URLError(.dataLengthExceedsMaximum)
    }
}
