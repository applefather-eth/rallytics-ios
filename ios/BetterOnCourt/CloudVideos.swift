import SwiftUI
import Observation
import CryptoKit
import FirebaseAuth
import FirebaseStorage
import FirebaseFirestore
import BackgroundTasks
import Vision
import PhotosUI
import AVKit
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

struct CloudVideo: Identifiable, Codable {
    let id: String
    let title: String
    let size: Int64
    let created: Date
    var match: SavedMatch? = nil
    var analysisStatus: String? = nil
    var sourceExtension: String?
    var sourceBytes: Int64?
    var durationSeconds: Double?
    var sharedInvite: String? = nil
    var canonicalVideo: Bool? = nil
    var framesOnly: Bool { id.hasSuffix("/original.rframes") }
    func localSource(uid: String) throws -> URL? {
        guard let ext = sourceExtension, !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }),
              let bytes = sourceBytes, bytes > 0 else { return nil }
        let key = URL(fileURLWithPath: id).deletingLastPathComponent().lastPathComponent
        let file = try Self.directory(for: uid).appendingPathComponent(key + "-source." + ext)
        return (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(bytes) ? file : nil
    }
    func originalBackupPath(uid: String) -> String? {
        let parts = id.split(separator: "/").map(String.init)
        guard canonicalVideo != true, parts.count == 5, parts[0] == "users", parts[1] == uid, parts[2] == "videos",
              let ext = sourceExtension, ext.range(of: "^[a-z0-9]{1,8}$", options: .regularExpression) != nil else { return nil }
        return "users/\(uid)/sharedOriginals/\(parts[3])/source.\(ext)"
    }
    var photoAssetKey: String?
    var recordedAt: Date?

    static func recordingDate(at url: URL) async -> Date? {
        let asset = AVURLAsset(url: url)
        if let items = try? await asset.loadMetadata(for: .quickTimeMetadata) {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeMetadataCreationDate) {
                if let date = try? await item.load(.dateValue) { return date }
            }
        }
        guard let item = try? await asset.load(.creationDate) else { return nil }
        return try? await item.load(.dateValue)
    }

    static func playedNewestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.recordedAt == rhs.recordedAt { return lhs.id < rhs.id }
        return (lhs.recordedAt ?? .distantPast) > (rhs.recordedAt ?? .distantPast)
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var localizedAnalysisStatus: String? {
        guard let status = analysisStatus else { return nil }
        if status.hasPrefix("Analyzing · ") {
            return String(localized: "Analyzing") + String(status.dropFirst("Analyzing".count))
        }
        return NSLocalizedString(status, comment: "")
    }

    var matchTime: String { recordedAt.map { Self.clock.string(from: $0) } ?? "" }

    var matchTitle: String {
        guard let recordedAt else { return String(localized: "Match") }
        let day = recordedAt.formatted(.dateTime.day().month(.abbreviated).year())
        return String(localized: "Match") + " · " + day + " · " + matchTime
    }

    static func directory(for uid: String) throws -> URL {
        let manager = FileManager.default
        var dir = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true)
            .appendingPathComponent("Originals", isDirectory: true).appendingPathComponent(uid, isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        return dir
    }
    func originalURL(uid: String) throws -> URL {
        let digest = SHA256.hash(data: Data("\(id):\(size)".utf8)).map { String(format: "%02x", $0) }.joined()
        return try Self.directory(for: uid).appendingPathComponent(digest)
            .appendingPathExtension((id as NSString).pathExtension)
    }
    func hasOriginal(at file: URL) -> Bool {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(size)
    }
    func saveListing(for file: URL) throws {
        try JSONEncoder().encode(self).write(to: file.appendingPathExtension("json"), options: .atomic)
    }
    // Older builds stored the mobile rendition as a hashed MP4 in the cache root.
    static func clearLegacyMobileCache() {
        let manager = FileManager.default
        guard let root = manager.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let files = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for file in files where file.lastPathComponent.range(of: "^[a-f0-9]{64}\\.mp4$", options: .regularExpression) != nil {
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? manager.removeItem(at: file)
            }
        }
    }
    static func downloaded(for uid: String) throws -> [Self] {
        let files = try FileManager.default.contentsOfDirectory(at: directory(for: uid), includingPropertiesForKeys: nil)
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), let video = try? JSONDecoder().decode(Self.self, from: data),
                  video.id.hasPrefix("users/\(uid)/videos/"), (video.hasOriginal(at: file.deletingPathExtension()) || (try? video.localSource(uid: uid)) == file.deletingPathExtension()) else { return nil }
            return video
        }
    }

}

@MainActor @Observable final class CloudVideos {
    var videos: [CloudVideo] = []
    var analysisPercent: [String:Int] = [:]
    var estimatedFinish: [String:Date] = [:]
    private var samples: [String:(Int, Date)] = [:]

    private(set) var hasLoadedLibrary = false
    var loading = false
    var uploading = false
    var progress = 0.0
    var error: String?
    private var signInTask: Task<String, Error>?

    func userID() async throws -> String {
        if let user = Auth.auth().currentUser { return user.uid }
        if let signInTask { return try await signInTask.value }
        let task = Task { try await Auth.auth().signInAnonymously().user.uid }
        signInTask = task
        defer { signInTask = nil }
        return try await task.value
    }

    private var matchesListener: ListenerRegistration?
    private var listeningUID: String?
    private var results: [String: SavedMatch] = [:]
    private var statuses: [String: String] = [:]

    private func observeMatches(uid: String) {
        guard uid != listeningUID else { return }
        matchesListener?.remove()
        listeningUID = uid
        results = [:]
        statuses = [:]
        matchesListener = Firestore.firestore().collection("users").document(uid)
            .collection("matches").addSnapshotListener { [weak self] snapshot, error in
                Task { @MainActor in
                    guard let self, self.listeningUID == uid else { return }
                    guard let snapshot else {
                        self.error = error?.localizedDescription
                        return
                    }
                    for change in snapshot.documentChanges {
                        let data = change.document.data()
                        guard let path = data["storagePath"] as? String,
                              path.hasPrefix("users/\(uid)/videos/") else { continue }
                        if data["phase"] as? String == "running", let percent = data["percent"] as? Int {
                            let now = Date()
                            if let (before, time) = self.samples[path], percent > before, now.timeIntervalSince(time) >= 5 {
                                self.estimatedFinish[path] = now.addingTimeInterval(now.timeIntervalSince(time) * Double(100-percent) / Double(percent-before))
                            }
                            if self.samples[path]?.0 != percent { self.samples[path] = (percent, now) }
                            self.analysisPercent[path] = percent
                        } else {
                            self.samples[path] = nil; self.estimatedFinish[path] = nil
                            self.analysisPercent[path] = nil
                        }
                        if change.type == .removed {
                            self.results[path] = nil
                            self.statuses[path] = nil
                        } else {
                            self.statuses[path] = nil
                            self.results[path] = nil
                            switch data["phase"] as? String {
                            case "queued": self.statuses[path] = "Queued"
                            case "running": self.statuses[path] = "Analyzing · \(data["percent"] as? Int ?? 0)%"
                            case "error": self.statuses[path] = "Match analysis could not finish"
                            default:
                                do { self.results[path] = try change.document.data(as: SavedMatch.self) }
                                catch { self.statuses[path] = "Score unavailable" }
                            }
                        }
                        if let i = self.videos.firstIndex(where: { $0.id == path }) {
                            self.videos[i].match = self.results[path]
                            self.videos[i].analysisStatus = self.statuses[path]
                        }
                    }
                }
            }
    }

    private(set) var deleting: Set<String> = []
    private var libraryRevision = 0

    func deleteMatch(_ video: CloudVideo) async throws {
        let uid = try await userID()
        let match = try movementDocument(path: video.id, collection: "matches")
        guard !video.isProcessing, pending?.path != video.id, !MovementJobs.shared.isBusy(video.id),
              deleting.insert(video.id).inserted else {
            throw uploadError("Wait for the current operation to finish and try again.")
        }
        defer { deleting.remove(video.id) }
        if let path = video.originalBackupPath(uid: uid) {
            for task in await MatchTransfers.shared.session.allTasks where task.taskDescription == path {
                task.cancel()
            }
            originalUploads[path] = nil
            UserDefaults.standard.removeObject(forKey: "originalUploaded." + path)
        }
        let storage = Storage.storage().reference()
        func removeObject(_ ref: StorageReference) async throws {
            do { try await ref.delete() }
            catch let error as NSError where error.domain == StorageErrorDomain &&
                error.code == StorageErrorCode.objectNotFound.rawValue { }
        }
        let movement = try movementDocument(path: video.id, collection: "movement")
        let maps = try await storage.child(movement.path).listAll()
        for item in maps.items { try await removeObject(item) }
        let checkpoints = try await match.collection("checkpoints").getDocuments(source: .server)
        let batch = Firestore.firestore().batch()
        for checkpoint in checkpoints.documents { batch.deleteDocument(checkpoint.reference) }
        for collection in ["movementRequests", "scoreRequests"] {
            batch.deleteDocument(try movementDocument(path: video.id, collection: collection))
        }
        batch.deleteDocument(movement)
        batch.deleteDocument(match)
        try await batch.commit()
        try await removeObject(storage.child(video.id))
        let originals = try await storage.child("users/\(uid)/sharedOriginals/\(match.documentID)").listAll()
        for item in originals.items { try await removeObject(item) }

        let directory = try CloudVideo.directory(for: uid)
        let cached = try video.originalURL(uid: uid)
        var names = [cached.lastPathComponent]
        if let ext = video.sourceExtension, !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            names.append(match.documentID + "-source." + ext)
        }
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where names.contains(where: { file.lastPathComponent == $0 || file.lastPathComponent.hasPrefix($0 + ".") }) {
            try FileManager.default.removeItem(at: file)
        }
        libraryRevision += 1
        videos.removeAll { $0.id == video.id }
        results[video.id] = nil
        statuses[video.id] = nil
        MovementJobs.shared.forget(video.id)
        UserDefaults.standard.removeObject(forKey: "matchNames." + video.id)
        try JSONEncoder().encode(videos).write(to: directory.appendingPathComponent("library-index"), options: .atomic)
    }

    func refresh() async {
        guard !loading else { return }
        let revision = libraryRevision
        loading = true
        defer { hasLoadedLibrary = true; loading = false }
        do {
            let uid = try await userID()
            let prefix = "users/\(uid)/videos/"
            let index = try CloudVideo.directory(for: uid).appendingPathComponent("library-index")
            if videos.isEmpty || !videos.allSatisfy({ $0.id.hasPrefix(prefix) }) {
                if let data = try? Data(contentsOf: index),
                   let cached = try? JSONDecoder().decode([CloudVideo].self, from: data),
                   cached.allSatisfy({ $0.id.hasPrefix(prefix) }) {
                    videos = cached
                } else {
                    videos = try CloudVideo.downloaded(for: uid).sorted(by: CloudVideo.playedNewestFirst)
                }
            }
            observeMatches(uid: uid)
            await restoreUpload(uid: uid)
            CloudVideo.clearLegacyMobileCache()
            Task(priority: .utility) { await MovementBackup.backfill(uid: uid) }
            let root = Storage.storage().reference().child("users/\(uid)/videos")
            // Each upload has its own directory; listAll traverses pages, not directories.
            let folders = try await root.listAll()
            var loaded: [CloudVideo] = []
            for folder in folders.prefixes {
                let contents = try await folder.listAll()
                for item in contents.items {
                    let metadata = try await item.getMetadata()
                    guard metadata.contentType?.hasPrefix("video/") == true || (item.name == "original.rframes" && metadata.contentType == FramePackage.contentType) else { continue }
                    let cached = videos.first { $0.id == item.fullPath }
                    let match = statuses[item.fullPath] == nil ? (results[item.fullPath] ?? cached?.match) : nil
                    var listing = CloudVideo(id: item.fullPath,
                        title: metadata.customMetadata?["title"] ?? match?.name ?? item.name,
                        size: metadata.size, created: metadata.timeCreated ?? .distantPast,
                        match: match, analysisStatus: statuses[item.fullPath],
                        sourceExtension: metadata.customMetadata?["sourceExtension"],
                        sourceBytes: metadata.customMetadata?["sourceBytes"].flatMap(Int64.init),
                        durationSeconds: metadata.customMetadata?["durationSeconds"].flatMap(Double.init),
                        canonicalVideo: ["analysis-1080p-v1", "source-original-v1"].contains(metadata.customMetadata?["rendition"] ?? "") ? true : cached?.canonicalVideo,
                        photoAssetKey: metadata.customMetadata?["photoAssetKey"] ?? cached?.photoAssetKey,
                        recordedAt: metadata.customMetadata?["recordedAt"].flatMap(Double.init).map(Date.init(timeIntervalSince1970:)) ?? cached?.recordedAt)
                    if listing.recordedAt == nil {
                        var original = try? listing.localSource(uid: uid)
                        if original == nil, !listing.framesOnly, let file = try? listing.originalURL(uid: uid), listing.hasOriginal(at: file) { original = file }
                        if let original { listing.recordedAt = await CloudVideo.recordingDate(at: original) }
                    }
                    loaded.append(listing)
                }
            }
            for i in loaded.indices {
                loaded[i].match = results[loaded[i].id] ?? loaded[i].match
                loaded[i].analysisStatus = statuses[loaded[i].id]
            }
            guard revision == libraryRevision else { return }
            videos = loaded.sorted(by: CloudVideo.playedNewestFirst)
            scheduleOriginals()
            try? JSONEncoder().encode(videos).write(to: index, options: .atomic)

        } catch { if revision == libraryRevision { self.error = error.localizedDescription } }
    }

    private var pending: MatchUpload?
    private var worker: Task<Void, Never>?
    private var resumePreparation = false
    enum OriginalUploadState: Equatable {
        case preparing, uploading(Int), retrying, uploaded
    }

    private var originalUploads: [String: OriginalUploadState] = [:]

    func originalUploadState(for video: CloudVideo) -> OriginalUploadState? {
        guard let uid = Auth.auth().currentUser?.uid, let path = video.originalBackupPath(uid: uid) else { return nil }
        if let state = originalUploads[path] { return state }
        return UserDefaults.standard.bool(forKey: "originalUploaded." + path) ? .uploaded : nil
    }

    private func originalUploaded(_ path: String) {
        originalUploads[path] = .uploaded
        UserDefaults.standard.set(true, forKey: "originalUploaded." + path)
    }

    private var preparingOriginals = false
    private var rescanOriginals = false
    private var retryOriginals: Task<Void, Never>?
    private var retryDelay = 30

    private func retryOriginalsLater() {
        guard retryOriginals == nil else { return }
        let seconds = retryDelay
        retryDelay = min(1800, seconds * 2)
        retryOriginals = Task {
            try? await Task.sleep(for: .seconds(seconds))
            retryOriginals = nil
            scheduleOriginals()
        }
    }

    private func scheduleOriginals() {
        guard let user = Auth.auth().currentUser else { return }
        if preparingOriginals { rescanOriginals = true; return }
        preparingOriginals = true
        Task {
            defer {
                preparingOriginals = false
                if rescanOriginals { rescanOriginals = false; scheduleOriginals() }
            }
            let session = MatchTransfers.shared.session
            let tasks = await session.allTasks
            var active = Set(tasks.compactMap(\.taskDescription))
            for task in tasks {
                guard task.state == .running, let path = task.taskDescription, path.hasPrefix("users/"),
                      task.countOfBytesExpectedToSend > 0 else { continue }
                transferProgress(path, Double(task.countOfBytesSent) / Double(task.countOfBytesExpectedToSend))
            }
            for video in videos {
                guard let path = video.originalBackupPath(uid: user.uid),
                      !active.contains(path), !deleting.contains(video.id),
                      !UserDefaults.standard.bool(forKey: "originalUploaded." + path),
                      let file = try? video.localSource(uid: user.uid),
                      let bytes = video.sourceBytes, bytes <= 4 * 1024 * 1024 * 1024 else { continue }
                guard Auth.auth().currentUser?.uid == user.uid else { break }
                originalUploads[path] = .preparing
                let ref = Storage.storage().reference().child(path)
                do {
                    do {
                        let metadata = try await ref.getMetadata()
                        if metadata.size == bytes {
                            originalUploaded(path)
                        } else { originalUploads[path] = nil }
                        continue
                    } catch let error as NSError where error.domain == StorageErrorDomain &&
                        error.code == StorageErrorCode.objectNotFound.rawValue { }
                    let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "video/mp4"
                    let request = try await Self.uploadRequest(ref: ref, user: user, bytes: bytes,
                        contentType: mime.hasPrefix("video/") ? mime : "video/mp4", metadata: [:])
                    guard Auth.auth().currentUser?.uid == user.uid, !deleting.contains(video.id),
                          videos.contains(where: { $0.id == video.id }) else { continue }
                    let task = session.uploadTask(with: request, fromFile: file)
                    task.taskDescription = path
                    task.priority = URLSessionTask.lowPriority
                    active.insert(path)
                    originalUploads[path] = .uploading(0)
                    task.resume()
                } catch {
                    originalUploads[path] = .retrying
                    retryOriginalsLater()
                }
            }
        }
    }

    func becameActive() {
        scheduleOriginals()
        if resumePreparation && !uploading && pending != nil {
            resumePreparation = false
            retryUpload()
        }
    }
    private var selectedTitle = ""
    private var selectedFile: URL?
    var uploadTitle: String { pending?.title ?? selectedTitle }
    var uploadPreviewURL: URL? { (try? pending?.source()) ?? selectedFile }
    var uploadingPath: String? { pending?.path }
    var uploadStage = ""
    var uploadIssue: String?
    var hasPendingUpload: Bool { pending != nil }

    var hasUploadActivity: Bool { uploading || hasPendingUpload || uploadIssue != nil }

    var processingVideos: [CloudVideo] {
        videos.filter { $0.isProcessing && $0.id != uploadingPath }.sorted(by: CloudVideo.playedNewestFirst)
    }

    private func requestBackgroundPreparation() {
        if #available(iOS 26.0, *), UIApplication.shared.applicationState == .active {
            UploadRuntime.shared.begin { [weak self] in self?.worker?.cancel() }
        }
    }

    func startUpload(file: URL, title: String, ownsFile: Bool, playerReference: PlayerReference? = nil, photosDate: Date? = nil, photoAssetKey: String? = nil) {
        guard !uploading, pending == nil else { return }
        uploading = true
        // Hold only the short handoff to the system transfer, not an on-device encode.
        MatchTransfers.shared.library = self
        let handoff = UploadHandoff()
        selectedTitle = title
        selectedFile = file
        uploadStage = "Saving original"
        uploadIssue = nil
        progress = 0
        worker = Task {
            defer { handoff.end() }
            let access = file.startAccessingSecurityScopedResource()
            defer {
                if access { file.stopAccessingSecurityScopedResource() }
                if ownsFile { try? FileManager.default.removeItem(at: file) }
            }
            do {
                let uid = try await userID()
                let manifest = try MatchUpload.manifest(uid)
                guard !FileManager.default.fileExists(atPath: manifest.path) else { throw uploadError("Resume the pending upload first.") }
                let bytes = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                guard bytes > 0, bytes <= 4 * 1024 * 1024 * 1024 else { throw uploadError("Choose a video up to 4 GB.") }
                let ext = file.pathExtension.lowercased()
                guard MatchUpload.directExtensions.contains(ext),
                      UTType(filenameExtension: ext)?.preferredMIMEType?.hasPrefix("video/") == true else {
                    throw uploadError("Choose a supported video file.")
                }
                let embeddedDate = photosDate == nil ? await CloudVideo.recordingDate(at: file) : nil
                var job = MatchUpload(uid: uid, key: UUID().uuidString, title: title, ext: ext,
                                      sourceBytes: bytes, playerReference: playerReference, framesOnly: false, canonicalVideo: true, recordedAt: photosDate ?? embeddedDate, analysisLanguage: Bundle.main.preferredLocalizations.first, photoAssetKey: photoAssetKey, directSource: true, durationSeconds: nil)
                let original = try job.source()
                do {
                    let asset = AVURLAsset(url: file)
                    let seconds = try await asset.load(.duration).seconds
                    guard seconds.isFinite, seconds > 0, seconds <= 3600,
                          !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
                        throw uploadError(String(localized: "Choose a video up to 60 minutes long."))
                    }
                    job.durationSeconds = seconds
                    try await Task.detached(priority: .utility) {
                        let manager = FileManager.default
                        if ownsFile { try manager.moveItem(at: file, to: original) }
                        else { try manager.copyItem(at: file, to: original) }
                        // Keep the upload source readable when iOS locks after first unlock.
                        try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: original.path)
                    }.value
                    try JSONEncoder().encode(job).write(to: manifest, options: .atomic)
                } catch {
                    try? FileManager.default.removeItem(at: original)
                    throw error
                }
                pending = job
                await prepare(job)
            } catch {
                if #available(iOS 26.0, *) { UploadRuntime.shared.end(success: false) }
                uploading = false; uploadIssue = error.localizedDescription
            }
        }
    }

    func restoreUpload(uid: String) async {
        MatchTransfers.shared.library = self
        guard !uploading, pending == nil, let url = try? MatchUpload.manifest(uid),
              let data = try? Data(contentsOf: url), let job = try? JSONDecoder().decode(MatchUpload.self, from: data),
              job.uid == uid else { return }
        pending = job
        uploadStage = "Checking upload"
        uploading = true
        let tasks = await MatchTransfers.shared.session.allTasks
        if tasks.contains(where: { $0.taskDescription == job.key }) {
            uploadStage = "Uploading"
        } else { retryUpload() }
    }

    func retryUpload() {
        guard let job = pending else { return }
        if job.directSource != true { requestBackgroundPreparation() }
        uploading = true; uploadIssue = nil
        let handoff = job.directSource == true ? UploadHandoff() : nil
        worker = Task {
            defer { handoff?.end() }
            await prepare(job)
        }
    }

    private func prepare(_ job: MatchUpload) async {
        var allowance = UIBackgroundTaskIdentifier.invalid
        if job.directSource != true {
            allowance = UIApplication.shared.beginBackgroundTask(withName: "Prepare match upload") { [weak self] in
                if #available(iOS 26.0, *), UploadRuntime.shared.running {
                    // The longer grant now owns the preparation.
                } else if UIApplication.shared.applicationState != .active {
                    self?.worker?.cancel()
                }
                if allowance != .invalid { UIApplication.shared.endBackgroundTask(allowance); allowance = .invalid }
            }
        }
        defer { if allowance != .invalid { UIApplication.shared.endBackgroundTask(allowance) } }
        do {
            guard let user = Auth.auth().currentUser, user.uid == job.uid else { throw URLError(.userAuthenticationRequired) }
            let ref = Storage.storage().reference().child(job.path)
            // A background transfer can finish while the app is terminated.
            do {
                _ = try await ref.getMetadata()
                if #available(iOS 26.0, *) { UploadRuntime.shared.end(success: true) }
                await finish(job)
                return
            } catch {
                let failure = error as NSError
                guard failure.domain == StorageErrorDomain, failure.code == StorageErrorCode.objectNotFound.rawValue else { throw error }
            }
            let direct = job.directSource == true
            uploadStage = direct ? "Starting upload" : job.usesFrames ? "Extracting match frames" : "Preparing video"
            progress = 0
            let output = try (direct ? job.source() : job.rendition())
            if !direct && !FileManager.default.fileExists(atPath: output.path) {
                if job.usesFrames {
                    try await FramePackage.encode(source: job.source(), output: output) { fraction in
                        await MainActor.run {
                            self.progress = fraction
                            if #available(iOS 26.0, *) { UploadRuntime.shared.update(fraction) }
                        }
                    }
                } else if job.canonicalVideo == true {
                    try await MatchEncoder.encodeAnalysis(source: job.source(), output: output) { fraction in
                        await MainActor.run {
                            self.progress = fraction
                            if #available(iOS 26.0, *) { UploadRuntime.shared.update(fraction) }
                        }
                    }
                } else {
                    try await MatchEncoder.encode(source: job.source(), output: output)
                }
            }
            let duration: Double
            if let savedDuration = job.durationSeconds { duration = savedDuration }
            else { duration = try await AVURLAsset(url: job.source()).load(.duration).seconds }
            if direct { try await AnalysisBilling.shared.check(duration: duration) }
            let bytes = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard bytes > 0, Int64(bytes) <= 4 * 1024 * 1024 * 1024 else { throw uploadError("The prepared video exceeds the upload limit.") }
            var metadata = ["title": job.title, "durationSeconds": String(duration), "schemaVersion": "1",
                            "analysis": "rally-v1", "sourceExtension": job.ext, "sourceBytes": String(job.sourceBytes)]
            if direct { metadata["rendition"] = "source-original-v1" }
            else if job.canonicalVideo == true { metadata["rendition"] = "analysis-1080p-v1" }
            metadata["photoAssetKey"] = job.photoAssetKey
            metadata["analysisLanguage"] = job.analysisLanguage ?? Bundle.main.preferredLocalizations.first ?? "en"
            if let date = job.recordedAt { metadata["recordedAt"] = String(date.timeIntervalSince1970) }
            if let reference = job.playerReference {
                metadata["playerReference"] = String(decoding: try JSONEncoder().encode(reference), as: UTF8.self)
            }
            let request = try await Self.uploadRequest(ref: ref, user: user, bytes: Int64(bytes),
                                                      contentType: job.contentType, metadata: metadata)
            try Task.checkCancellation()
            let task = MatchTransfers.shared.session.uploadTask(with: request, fromFile: output)
            task.taskDescription = job.key
            uploadStage = "Uploading"; progress = 0
            task.resume()
            if #available(iOS 26.0, *) { UploadRuntime.shared.end(success: true) }
        } catch {
            if #available(iOS 26.0, *) { UploadRuntime.shared.end(success: false) }
            let failure = error as NSError
            NSLog("Rallytics upload preparation failed [%@:%ld]", failure.domain, failure.code)
            uploading = false
            resumePreparation = Task.isCancelled || UIApplication.shared.applicationState == .background
            uploadIssue = resumePreparation && job.directSource == true
                ? String(localized: "Upload queued. Reopen the app if it has not started.")
                : resumePreparation ? String(localized: "Preparation paused. Reopen the app to continue.") : error.localizedDescription
            if UIApplication.shared.applicationState == .active && Task.isCancelled { resumePreparation = false; uploadIssue = String(localized: "Preparation paused. Tap Retry to continue.") }
        }
    }

    private static func uploadRequest(ref: StorageReference, user: FirebaseAuth.User, bytes: Int64,
                                      contentType: String, metadata: [String: String]) async throws -> URLRequest {
        var endpoint = URLComponents(string: "https://firebasestorage.googleapis.com/v0/b/\(ref.bucket)/o")!
        endpoint.queryItems = [URLQueryItem(name: "name", value: ref.fullPath), URLQueryItem(name: "uploadType", value: "resumable")]
        var start = URLRequest(url: endpoint.url!)
        start.httpMethod = "POST"
        start.setValue("Firebase " + (try await user.getIDToken()), forHTTPHeaderField: "Authorization")
        for (key, value) in ["Content-Type":"application/json", "X-Goog-Upload-Protocol":"resumable",
                              "X-Goog-Upload-Command":"start", "X-Goog-Upload-Header-Content-Type":contentType,
                              "X-Goog-Upload-Header-Content-Length":String(bytes)] { start.setValue(value, forHTTPHeaderField: key) }
        start.httpBody = try JSONSerialization.data(withJSONObject: ["name": ref.fullPath, "contentType": contentType,
                                                                     "metadata": metadata])
        let (_, response) = try await URLSession.shared.data(for: start)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let address = http.value(forHTTPHeaderField: "X-Goog-Upload-URL"), let url = URL(string: address),
              url.scheme == "https" else { throw URLError(.badServerResponse) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    func pauseTransfer() async {
        guard let job = pending, uploadStage == "Uploading" else { return }
        for task in await MatchTransfers.shared.session.allTasks where task.taskDescription == job.key {
            task.cancel()
        }
    }

    func transferProgress(_ key: String, _ fraction: Double) {
        if key.hasPrefix("users/") {
            let state = OriginalUploadState.uploading(Int(min(1, max(0, fraction)) * 100))
            if originalUploads[key] != .uploaded && originalUploads[key] != state { originalUploads[key] = state }
        } else if pending?.key == key { progress = fraction }
    }

    func transferEnded(_ key: String, error: String?) {
        if key.hasPrefix("users/") {
            if error == nil {
                originalUploaded(key)
                retryDelay = 30
            } else if originalUploads[key] != .uploaded {
                originalUploads[key] = .retrying
                retryOriginalsLater()
            }
            return
        }
        guard let job = pending, job.key == key else { return }
        if let error { uploadIssue = error; uploading = false }
        else { worker = Task { await finish(job) } }
    }

    private func finish(_ job: MatchUpload) async {
        do {
            let file = try job.source()
            let remote = try await Storage.storage().reference().child(job.path).getMetadata()
            var listing = CloudVideo(id: job.path, title: job.title, size: remote.size, created: remote.timeCreated ?? Date(),
                                     sourceExtension: job.ext, sourceBytes: job.sourceBytes,
                                     durationSeconds: remote.customMetadata?["durationSeconds"].flatMap(Double.init), canonicalVideo: job.canonicalVideo, photoAssetKey: job.photoAssetKey, recordedAt: job.recordedAt)
            listing.match = results[job.path]
            listing.analysisStatus = statuses[job.path]
            videos.removeAll { $0.id == job.path }
            videos.insert(listing, at: 0)
            try listing.saveListing(for: file)
            scheduleOriginals()
            try FileManager.default.removeItem(at: MatchUpload.manifest(job.uid))
            if let output = try? job.rendition() { try? FileManager.default.removeItem(at: output) }
            PushCenter.shared.uploadCompleted()
            pending = nil; uploading = false; uploadIssue = nil
            await refresh()
        } catch { uploading = false; uploadIssue = error.localizedDescription }
    }

    func discardFailedUpload() async {
        guard !uploading, let job = pending else { return }
        uploading = true
        defer { uploading = false }
        do {
            // If finalization failed after delivery, keep the original available for replay.
            let remote = Storage.storage().reference().child(job.path)
            do {
                let metadata = try await remote.getMetadata()
                let listing = CloudVideo(id: job.path, title: job.title, size: metadata.size,
                                         created: metadata.timeCreated ?? Date(), sourceExtension: job.ext, sourceBytes: job.sourceBytes,
                                         durationSeconds: metadata.customMetadata?["durationSeconds"].flatMap(Double.init), canonicalVideo: job.canonicalVideo, photoAssetKey: job.photoAssetKey, recordedAt: job.recordedAt)
                try listing.saveListing(for: job.source())
            } catch {
                let failure = error as NSError
                guard failure.domain == StorageErrorDomain, failure.code == StorageErrorCode.objectNotFound.rawValue else { throw error }
                let original = try job.source()
                if FileManager.default.fileExists(atPath: original.path) { try FileManager.default.removeItem(at: original) }
            }
            try FileManager.default.removeItem(at: MatchUpload.manifest(job.uid))
            if let file = try? job.rendition() {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: file.appendingPathExtension("partial"))
                try? FileManager.default.removeItem(at: file.appendingPathExtension("v2.partial"))
            }
            pending = nil; uploadIssue = nil; resumePreparation = false
            await refresh()
        } catch { uploadIssue = error.localizedDescription }
    }

    private func uploadError(_ text: String) -> NSError {
        NSError(domain: "CloudVideos", code: 1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(text, comment: "")])
    }
}

// Cover only local staging and starting the background URLSession upload.
@MainActor private final class UploadHandoff {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Start match upload") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

// Only one match preparation runs at once. File transfer has its own background session.
@available(iOS 26.0, *)
@MainActor final class UploadRuntime {
    static let shared = UploadRuntime()
    private let identifier = "com.betteroncourt.ios.prepareUpload"
    private var activeTask: BGContinuedProcessingTask?
    private var cancel: (() -> Void)?
    private var completed: Int64 = 0
    var running: Bool { activeTask != nil }

    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask, self.cancel != nil else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.activeTask = task
                task.progress.totalUnitCount = 1000
                task.progress.completedUnitCount = self.completed
                task.expirationHandler = {
                    Task { @MainActor in
                        guard self.activeTask === task else { return }
                        if UIApplication.shared.applicationState == .active {
                            // The grant ended, but normal foreground preparation can continue.
                            task.setTaskCompleted(success: true)
                            self.activeTask = nil
                        } else {
                            self.cancel?()
                            self.end(success: false)
                        }
                    }
                }
            }
        }
    }

    func begin(cancel: @escaping () -> Void) {
        self.cancel = cancel
        completed = 0
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: String(localized: "Preparing match"), subtitle: String(localized: "Preparing match video for upload"))
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) }
        catch { NSLog("Background preparation unavailable: %@", error.localizedDescription) }
    }

    func update(_ fraction: Double) {
        completed = min(999, Int64(fraction * 1000))
        activeTask?.progress.completedUnitCount = completed
    }

    func end(success: Bool) {
        if success { activeTask?.progress.completedUnitCount = 1000 }
        activeTask?.setTaskCompleted(success: success)
        activeTask = nil
        cancel = nil
    }
}

struct MatchUpload: Codable {
    static let directExtensions: Set<String> = ["mov", "mp4", "m4v"]
    let uid, key, title, ext: String
    let sourceBytes: Int64
    var playerReference: PlayerReference? = nil
    let framesOnly: Bool? // Absent in pending transfers from earlier builds.
    var canonicalVideo: Bool? = nil // Keep the existing path/codec for pending legacy uploads.
    var recordedAt: Date?
    var analysisLanguage: String?
    var photoAssetKey: String?
    var directSource: Bool? = nil
    var durationSeconds: Double? = nil
    var usesFrames: Bool { framesOnly == true }
    var contentType: String {
        if usesFrames { return FramePackage.contentType }
        if directSource == true { return UTType(filenameExtension: ext)?.preferredMIMEType ?? "video/mp4" }
        return "video/mp4"
    }
    var path: String { "users/\(uid)/videos/\(key)/original." + (usesFrames ? "rframes" : directSource == true ? ext : "mp4") }
    func directory() throws -> URL { try CloudVideo.directory(for: uid) }
    func source() throws -> URL { try directory().appendingPathComponent(key + "-source." + ext) }
    func rendition() throws -> URL { try directory().appendingPathComponent(key + (usesFrames ? ".rframes" : canonicalVideo == true ? "-analysis.mp4" : "-720.mp4")) }
    static func manifest(_ uid: String) throws -> URL {
        try CloudVideo.directory(for: uid).appendingPathComponent("pending-upload")
    }
}

enum MatchEncoder {
    // Full-set analysis upload: one seekable SDR MP4; keep the original on-device.
    static func encodeAnalysis(source: URL, output: URL,
                               progress: @escaping @Sendable (Double) async -> Void = { _ in }) async throws {
        let work = Task.detached(priority: .userInitiated) {
            do {
                try await writeAnalysis(source: source, output: output, progress: progress)
            } catch {
                try Task.checkCancellation()
                let failure = error as NSError
                NSLog("Rallytics tuned video encode failed [%@:%ld]; trying compatible MP4 export", failure.domain, failure.code)
                try await exportCompatibleAnalysis(source: source, output: output, progress: progress)
            }
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func exportCompatibleAnalysis(source: URL, output: URL,
                                                progress: @escaping @Sendable (Double) async -> Void) async throws {
        let asset = AVURLAsset(url: source)
        let presets = await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPreset1920x1080,
                                                               with: asset, outputFileType: .mp4)
        let preset = presets ? AVAssetExportPreset1920x1080 : AVAssetExportPreset1280x720
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else { throw URLError(.cannotCreateFile) }
        let partial = output.deletingPathExtension().appendingPathExtension("compat.partial.mp4")
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        export.shouldOptimizeForNetworkUse = true
        let monitor = Task {
            while !Task.isCancelled {
                await progress(Double(export.progress))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { monitor.cancel() }
        try await export.export(to: partial, as: .mp4)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: output)
        await progress(1)
    }

    private static func writeAnalysis(source: URL, output: URL,
                                      progress: @escaping @Sendable (Double) async -> Void) async throws {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0, duration.seconds <= 3600,
              let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw URLError(.cannotDecodeContentData)
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw URLError(.cannotDecodeContentData)
        }
        let landscape = bounds.width >= bounds.height
        let scale = min(1, min((landscape ? 1920.0 : 1080.0) / bounds.width,
                               (landscape ? 1080.0 : 1920.0) / bounds.height))
        let width = max(2, Int(bounds.width * scale / 2) * 2)
        let height = max(2, Int(bounds.height * scale / 2) * 2)
        let nominalRate = try await track.load(.nominalFrameRate)
        let fps = nominalRate.isFinite && nominalRate > 0 ? Int32(max(1, min(30, nominalRate.rounded()))) : 30
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        composition.frameDuration = CMTime(value: 1, timescale: fps)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]

        let partial = output.deletingPathExtension().appendingPathExtension("partial.mp4")
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: duration)
        let writer = try AVAssetWriter(outputURL: partial, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let video = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        video.videoComposition = composition
        video.alwaysCopiesSampleData = false
        let compressed = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 5_500_000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ])
        guard reader.canAdd(video), writer.canAdd(compressed) else { throw URLError(.cannotCreateFile) }
        reader.add(video); writer.add(compressed)
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(video, compressed)]
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            // Decode and re-encode one camera audio track for consistent MP4 playback.
            let audio = AVAssetReaderAudioMixOutput(audioTracks: [audioTrack], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
            ])
            let aac = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000
            ])
            guard reader.canAdd(audio), writer.canAdd(aac) else { throw URLError(.cannotCreateFile) }
            reader.add(audio); writer.add(aac); pairs.append((audio, aac))
        }
        guard reader.startReading() else { throw reader.error ?? URLError(.cannotDecodeContentData) }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? URLError(.cannotCreateFile)
        }
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        writer.startSession(atSourceTime: .zero)
        var active = Array(repeating: true, count: pairs.count)
        var lastProgress = 0.0
        while active.contains(true) {
            try Task.checkCancellation()
            if reader.status == .failed { throw reader.error ?? URLError(.cannotDecodeContentData) }
            guard writer.status == .writing else { throw writer.error ?? URLError(.cannotCreateFile) }
            var progressed = false
            for i in pairs.indices where active[i] {
                let (input, output) = pairs[i]
                guard output.isReadyForMoreMediaData else { continue }
                if let sample = input.copyNextSampleBuffer() {
                    guard output.append(sample) else { throw writer.error ?? URLError(.cannotCreateFile) }
                    if i == 0 {
                        let fraction = min(0.99, CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration.seconds)
                        if fraction.isFinite, fraction >= lastProgress + 0.01 {
                            lastProgress = fraction
                            await progress(fraction)
                        }
                    }
                } else {
                    if reader.status == .failed { throw reader.error ?? URLError(.cannotDecodeContentData) }
                    output.markAsFinished()
                    active[i] = false
                }
                progressed = true
            }
            if !progressed { try await Task.sleep(for: .milliseconds(4)) }
        }
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? URLError(.cannotCreateFile) }
        try FileManager.default.moveItem(at: partial, to: output)
        await progress(1)
    }

    static func encode(source: URL, output: URL) async throws {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0, duration.seconds <= 3600,
              let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "Video", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Choose a video up to 60 minutes long.")])
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard bounds.width > 0, bounds.height > 0 else { throw URLError(.cannotDecodeContentData) }
        let landscape = bounds.width >= bounds.height
        let scale = min((landscape ? 1280 : 720) / bounds.width, (landscape ? 720 : 1280) / bounds.height)
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: max(2, floor(bounds.width * scale / 2) * 2),
                                        height: max(2, floor(bounds.height * scale / 2) * 2))
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw URLError(.cannotCreateFile)
        }
        export.videoComposition = composition
        let partial = output.deletingPathExtension().appendingPathExtension("partial.mp4")
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        export.outputURL = partial
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await withTaskCancellationHandler {
            await export.export()
        } onCancel: { export.cancelExport() }
        try Task.checkCancellation()
        guard export.status == .completed else { throw export.error ?? URLError(.cannotCreateFile) }
        try FileManager.default.moveItem(at: partial, to: output)
    }
}

final class MatchTransfers: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = MatchTransfers()
    static let identifier = "com.betteroncourt.match-upload.v1"
    @MainActor var finishedEvents: (() -> Void)?
    @MainActor weak var library: CloudVideos?
    lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytes: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend total: Int64) {
        guard total > 0, let key = task.taskDescription else { return }
        Task { @MainActor in library?.transferProgress(key, Double(totalBytesSent) / Double(total)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        Task { @MainActor in
            library?.transferEnded(key, error: error?.localizedDescription ?? ((200..<300).contains(status) ? nil : "Upload failed (HTTP \(status))."))
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in finishedEvents?(); finishedEvents = nil }
    }
}

struct PickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let suffix = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent("boc-\(UUID().uuidString).\(suffix)")
            try FileManager.default.copyItem(at: received.file, to: destination)
            return PickedVideo(url: destination)
        }
    }
}

struct MatchPoster: View {
    let video: CloudVideo
    @State private var frame: UIImage?
    @State private var assetDuration: Double?
    private var duration: Double? {
        [video.durationSeconds, video.match?.durationSeconds, assetDuration]
            .compactMap { $0 }.first { $0.isFinite && $0 > 0 }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { bounds in
                ZStack {
                    Club.line
                    if let frame {
                        Image(uiImage: frame).resizable().aspectRatio(contentMode: frame.size.height > frame.size.width ? .fit : .fill)
                    } else {
                        Image(systemName: "film").foregroundStyle(Club.muted)
                    }
                }
                .frame(width: bounds.size.width, height: bounds.size.height).clipped()
            }.accessibilityHidden(true)
        }
        .task(id: video.id + String(video.size) + String(video.posterSecond ?? -1)) {
            frame = nil
            assetDuration = nil
            guard let uid = Auth.auth().currentUser?.uid, video.id.hasPrefix("users/\(uid)/videos/"),
                  let original = try? video.originalURL(uid: uid) else { return }
            let cache = original.appendingPathExtension("oriented-court-frame-\(Int(video.posterSecond ?? -1)).jpg")
            if let cached = UIImage(contentsOfFile: cache.path) {
                frame = cached
                if duration != nil { return }
            }
            do {
                let url: URL
                if let source = try video.localSource(uid: uid) { url = source }
                else if video.hasOriginal(at: original) { url = original }
                else if video.framesOnly { return }
                else { url = try await Storage.storage().reference().child(video.id).downloadURL() }
                try Task.checkCancellation()
                let asset = AVURLAsset(url: url)
                let duration = try await asset.load(.duration).seconds
                try Task.checkCancellation()
                assetDuration = duration
                guard frame == nil else { return }
                let seconds = min(max(0, duration - 0.1), video.posterSecond ?? duration * 0.5)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 960, height: 960)
                let result = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
                try Task.checkCancellation()
                let image = UIImage(cgImage: result.image)
                frame = image
                try image.jpegData(compressionQuality: 0.82)?.write(to: cache, options: .atomic)
            } catch { return }
        }
    }
}

enum MatchSharing {
    static let host = RallyticsBuildConfiguration.shareHost
    private static let base = URL(string: "https://" + host)!
    private struct Published: Decodable { let invite: String }
    private struct Opened: Decodable { let match: SavedMatch; let playback: URL }
    private struct Failure: Decodable { let error: String }

    static func invite(from url: URL) -> String? {
        let parts = url.pathComponents
        let value: String?
        if url.scheme == "https", url.host == host, parts.count == 3, parts[1] == "m" {
            value = parts[2]
        } else if ["rallytics", "betteroncourt"].contains(url.scheme ?? ""), url.host == "match", parts.count == 2 {
            value = parts[1]
        } else {
            value = nil
        }
        return value.flatMap {
            $0.range(of: "^[a-f0-9]{64}$", options: .regularExpression) == nil ? nil : $0
        }
    }

    static func publish(_ video: CloudVideo, uid: String,
                        onProgress: @escaping (Double) -> Void) async throws -> URL {
        let key = URL(fileURLWithPath: video.id).deletingLastPathComponent().lastPathComponent
        guard video.id.hasPrefix("users/\(uid)/videos/"), let ext = video.sourceExtension,
              ext.range(of: "^[a-z0-9]{1,8}$", options: .regularExpression) != nil else {
            throw issue("The original video is unavailable.")
        }
        if video.canonicalVideo == true {
            let remoteExt = (video.id as NSString).pathExtension
            let data = try await request(method: "POST", body: ["match": key, "extension": remoteExt])
            let invite = try JSONDecoder().decode(Published.self, from: data).invite
            return base.appendingPathComponent("m").appendingPathComponent(invite)
        }
        let ref = Storage.storage().reference().child("users/\(uid)/sharedOriginals/\(key)/source.\(ext)")
        do {
            _ = try await ref.getMetadata()
        } catch let error as NSError where error.domain == StorageErrorDomain &&
            error.code == StorageErrorCode.objectNotFound.rawValue {
            guard let source = try video.localSource(uid: uid) else {
                throw issue("Open this match on the iPhone that uploaded it to share the original video.")
            }
            let metadata = StorageMetadata()
            let mediaType = UTType(filenameExtension: ext)?.preferredMIMEType
            metadata.contentType = mediaType?.hasPrefix("video/") == true ? mediaType : "video/mp4"
            do {
                _ = try await ref.putFileAsync(from: source, metadata: metadata) { progress in
                    guard let progress else { return }
                    onProgress(progress.fractionCompleted)
                }
            } catch {
                // An automatic backup can finish while the share sheet is uploading.
                guard let stored = try? await ref.getMetadata(), stored.size == video.sourceBytes else { throw error }
            }
        }
        let data = try await request(method: "POST", body: ["match": key, "extension": ext])
        let invite = try JSONDecoder().decode(Published.self, from: data).invite
        return base.appendingPathComponent("m").appendingPathComponent(invite)
    }

    static func revoke(_ video: CloudVideo) async throws {
        let key = URL(fileURLWithPath: video.id).deletingLastPathComponent().lastPathComponent
        _ = try await request(method: "DELETE", body: ["match": key])
    }

    static func open(_ invite: String) async throws -> CloudVideo {
        let result = try await resolve(invite)
        return CloudVideo(id: result.match.storagePath, title: result.match.name, size: 0,
                          created: Date(), match: result.match, sharedInvite: invite)
    }

    static func playback(_ invite: String) async throws -> URL { try await resolve(invite).playback }

    private static func resolve(_ invite: String) async throws -> Opened {
        let data = try await request(method: "GET", invite: invite)
        return try JSONDecoder().decode(Opened.self, from: data)
    }

    private static func request(method: String, invite: String? = nil, body: [String: String]? = nil) async throws -> Data {
        guard let user = Auth.auth().currentUser else { throw issue("Sign in again and retry.") }
        var endpoint = URLComponents(url: base.appendingPathComponent("api/match-share"), resolvingAgainstBaseURL: false)!
        if let invite { endpoint.queryItems = [URLQueryItem(name: "invite", value: invite)] }
        var request = URLRequest(url: endpoint.url!)
        request.httpMethod = method
        request.setValue(try await user.getIDToken(), forHTTPHeaderField: "X-Firebase-ID-Token")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw issue((try? JSONDecoder().decode(Failure.self, from: data).error) ?? "Match sharing is unavailable. Try again.")
        }
        return data
    }

    private static func issue(_ message: String) -> NSError {
        NSError(domain: "MatchSharing", code: 1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(message, comment: "")])
    }
}

struct CloudLibraryView: View {
    @Environment(CloudVideos.self) private var cloud
    @State private var quote: (video: CloudVideo, seconds: Int)?
    @State private var confirmAnalysis = false
    @State private var quoting = false
    @State private var push = PushCenter.shared
    @State private var deletionTarget: CloudVideo?
    @Environment(MatchPlayback.self) private var matchPlayback
    @State private var sides = UserDefaults.standard.dictionary(forKey: "home.playerSides") as? [String:String] ?? [:]
    @State private var requesting: Set<String> = []
    private var ordered: [CloudVideo] { cloud.videos.sorted(by: CloudVideo.playedNewestFirst) }
    private func open(_ video: CloudVideo, highlights: Bool = false) {
        matchPlayback.open(video, playerSide: effectiveSides[video.id], highlights: highlights)
    }
    private var effectiveSides: [String: String] {
        var result = [String: String]()
        for video in cloud.videos {
            let side = sides[video.id] ?? video.match?.review.suggestedSide
            if side == "A" || side == "B" { result[video.id] = side }
        }
        return result
    }
    private func chooseSide(_ side: String?, _ video: CloudVideo) {
        sides[video.id] = side ?? "cleared"
        UserDefaults.standard.set(sides, forKey: "home.playerSides")
    }
    private func previewCost(_ video: CloudVideo) {
        guard !quoting else { return }
        quoting = true
        Task {
            defer { quoting = false }
            do {
                var duration = video.durationSeconds ?? video.match?.durationSeconds
                if duration == nil {
                    let uid = try await cloud.userID()
                    let original = try video.originalURL(uid: uid)
                    let url: URL
                    if let source = try video.localSource(uid: uid) { url = source }
                    else if video.hasOriginal(at: original) { url = original }
                    else { url = try await Storage.storage().reference().child(video.id).downloadURL() }
                    duration = try await AVURLAsset(url: url).load(.duration).seconds
                }
                guard let duration, let seconds = AnalysisCredits.cost(duration) else {
                    throw NSError(domain: "Video", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Couldn’t calculate the credit cost for this video.")])
                }
                try await AnalysisBilling.shared.check(duration: duration)
                quote = (video, seconds)
                confirmAnalysis = true
            } catch { cloud.error = error.localizedDescription }
        }
    }
    private func analyze(_ video: CloudVideo) {
        guard requesting.insert(video.id).inserted else { return }
        Task {
            do {
                let ref = try movementDocument(path: video.id, collection: "scoreRequests")
                try await ref.setData(["ext": (video.id as NSString).pathExtension, "requestedAt": FieldValue.serverTimestamp()])
            } catch {
                requesting.remove(video.id)
                cloud.error = error.localizedDescription
            }
        }
    }
    var body: some View {
        let resolvedSides = effectiveSides
        let showLoading = cloud.videos.isEmpty && (!cloud.hasLoadedLibrary || cloud.loading)
        let emptyLibrary = cloud.videos.isEmpty && !showLoading && cloud.error == nil
            && !cloud.uploading && !cloud.hasPendingUpload && cloud.uploadIssue == nil
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image("RallyticsWordmark").resizable().scaledToFit()
                        .frame(width: 142).accessibilityLabel("Rallytics")
                    Spacer()
                }
                MatchActivityRows(cloud: cloud)
                if !cloud.videos.isEmpty {
                    if let latest = ordered.first(where: { $0.isFinishedSet && !$0.isTraining }) {
                        HomeFeature(video: latest, side: resolvedSides[latest.id], selectSide: { chooseSide($0, latest) },
                                    open: { open(latest, highlights: $0) })
                    }
                    HomeWeek(videos: ordered, sides: resolvedSides)
                    let groups = Dictionary(grouping: ordered) { $0.recordedAt.map { Calendar.current.startOfDay(for: $0) } ?? .distantPast }
                    ForEach(groups.keys.sorted(by: >), id: \.self) { day in
                        Text(day == .distantPast ? String(localized: "DATE UNKNOWN") : homeDay(day)).font(.caption.bold()).tracking(1.2).foregroundStyle(Club.muted)
                        ForEach(groups[day] ?? []) { video in
                            HomeRow(video: video, side: resolvedSides[video.id], requested: requesting.contains(video.id),
                                    open: { open(video) }, analyze: { previewCost(video) },
                                    selectSide: { chooseSide($0, video) },
                                    canDelete: !video.isProcessing && cloud.uploadingPath != video.id && !MovementJobs.shared.isBusy(video.id),
                                    delete: { deletionTarget = video })
                                .disabled(cloud.deleting.contains(video.id))
                        }
                    }
                } else if emptyLibrary {
                    HomeEmptyLibrary()
                }
                if let error = cloud.error {
                    Text(error).foregroundStyle(.red)
                    Button("Try again") { Task { await cloud.refresh() } }
                }
            }.padding(20).frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .opacity(showLoading ? 0 : 1)
        .accessibilityHidden(showLoading)
        .allowsHitTesting(!showLoading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Club.page.ignoresSafeArea())
        .overlay {
            if showLoading {
                ProgressView().tint(Club.lime).accessibilityLabel("Loading matches")
            }
        }
        .task { await cloud.refresh() }
        .refreshable { await cloud.refresh() }
        .task(id: push.pendingMatchID) {
            guard let id = push.pendingMatchID else { return }
            if !openNotification(id) { await cloud.refresh(); _ = openNotification(id) }
        }
        .onChange(of: cloud.videos.map(\.id)) { _, _ in
            if let id = push.pendingMatchID { _ = openNotification(id) }
        }
        .alert("Delete match?", isPresented: Binding(get: { deletionTarget != nil }, set: { if !$0 { deletionTarget = nil } }), presenting: deletionTarget) { video in
            Button("Cancel", role: .cancel) {}
            Button("Delete match", role: .destructive) {
                Task {
                    do {
                        try await cloud.deleteMatch(video)
                        if matchPlayback.video?.id == video.id { matchPlayback.stop() }
                        sides.removeValue(forKey: video.id)
                        UserDefaults.standard.set(sides, forKey: "home.playerSides")
                        requesting.remove(video.id)
                    } catch { cloud.error = error.localizedDescription }
                }
            }
        } message: { video in
            Text("Remove \(video.title) and its analysis from Rallytics? Your video in Photos is kept.")
        }
        .confirmationDialog("Analyze video?", isPresented: $confirmAnalysis, titleVisibility: .visible, presenting: quote) { quote in
            Button(String(localized: "Analyze · \(AnalysisCredits.label(quote.seconds))")) { analyze(quote.video) }
        } message: { quote in
            if let balance = AnalysisBilling.shared.availableSeconds {
                Text(AnalysisCredits.projection(balance: balance, cost: quote.seconds) + "\n" + String(localized: "Rallytics sends match frames to OpenAI for scoring when you choose Analyze."))
            }
        }
    }
    private func openNotification(_ id: String) -> Bool {
        guard let uid = Auth.auth().currentUser?.uid,
              let match = cloud.videos.first(where: { $0.id.hasPrefix("users/\(uid)/videos/\(id)/") }) else { return false }
        open(match)
        push.pendingMatchID = nil
        return true
    }

}

private func photoKey(_ identifier: String) -> String {
    SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
}

private struct UploadVideoGrid: View {
    let assets: [PHAsset]
    let videos: [CloudVideo]
    let select: (PHAsset) -> Void

    // Earlier versions saved the recording date and duration but no Photos identifier.
    private var previouslyUploadedAssets: Set<String> {
        let older = videos.filter { $0.photoAssetKey == nil && $0.recordedAt != nil }
        guard !older.isEmpty else { return [] }
        let datedAssets = assets.compactMap { asset in
            asset.creationDate.map { (Int($0.timeIntervalSince1970), asset) }
        }
        let bySecond = Dictionary(grouping: datedAssets, by: { $0.0 })
        var matches = Set<String>()
        for video in older {
            guard let date = video.recordedAt, let duration = video.durationSeconds else { continue }
            let candidates = bySecond[Int(date.timeIntervalSince1970), default: []].filter {
                abs($0.1.duration - duration) < 0.05
            }
            if candidates.count == 1, let asset = candidates.first?.1 {
                matches.insert(asset.localIdentifier)
            }
        }
        return matches
    }

    var body: some View {
        let exact = Set(videos.compactMap(\.photoAssetKey))
        let legacyIDs = previouslyUploadedAssets
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                ForEach(assets, id: \.localIdentifier) { asset in
                    let uploaded = exact.contains(photoKey(asset.localIdentifier)) || legacyIDs.contains(asset.localIdentifier)
                    Button { select(asset) } label: {
                        UploadVideoThumbnail(asset: asset, uploaded: uploaded)
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}

private struct UploadVideoThumbnail: View {
    let asset: PHAsset
    let uploaded: Bool
    @State private var image: UIImage?
    @State private var request: PHImageRequestID?

    var body: some View {
        Rectangle().fill(Club.card).aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height).clipped()
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text(clock(asset.duration)).font(.caption.bold()).foregroundStyle(.white)
                    .padding(3).background(.black.opacity(0.7), in: Capsule()).padding(3)
            }
            .overlay(alignment: .topLeading) {
                if uploaded {
                    Label("Uploaded", systemImage: "checkmark.circle.fill")
                        .font(.caption2.bold()).foregroundStyle(Club.lime)
                        .padding(4).background(Club.page.opacity(0.92), in: Capsule()).padding(3)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(asset.creationDate?.formatted() ?? String(localized: "Match video")))
            .accessibilityValue(Text(uploaded ? String(localized: "Uploaded") + ", " + clock(asset.duration) : clock(asset.duration)))
            .onAppear {
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = true
                request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 360, height: 360),
                    contentMode: .aspectFill, options: options) { thumbnail, _ in
                    if let thumbnail { Task { @MainActor in image = thumbnail } }
                }
            }
            .onDisappear {
                if let request { PHImageManager.default().cancelImageRequest(request) }
            }
    }
}

struct CloudUploadView: View {
    @Environment(CloudVideos.self) private var cloud
    @Environment(\.scenePhase) private var scenePhase
    @State private var libraryAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var photoVideos: [PHAsset] = []
    @State private var selectedAsset: PHAsset?
    @State private var selection: [PhotosPickerItem] = []
    @State private var playerReference: PlayerReference?
    @State private var previewPlayer: AVPlayer?
    @State private var ownedFile: URL?
    @State private var matchName = ""
    @State private var importID: UUID?
    @State private var importing = false
    @State private var importError: String?
    private var busy: Bool { importing || cloud.uploading || cloud.hasPendingUpload }
    @State private var costSeconds: Int?
    private var canUpload: Bool {
        guard let costSeconds, let balance = AnalysisBilling.shared.availableSeconds else { return false }
        return ownedFile != nil && !busy && !cloud.hasPendingUpload && !cloud.uploading && balance >= costSeconds
    }
    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    if cloud.hasUploadActivity || !cloud.processingVideos.isEmpty {
                        ViewThatFits(in: .vertical) {
                            activityRows.fixedSize(horizontal: false, vertical: true)
                            ScrollView { activityRows }
                                .frame(height: geometry.size.height * 0.4)
                        }
                        .frame(maxHeight: geometry.size.height * 0.4)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    videoLibrary
                }
            }
            .background(Club.page)
            .navigationTitle("Upload video").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: Binding(
                get: { importID != nil },
                set: { if !$0 { returnToLibrary() } }
            )) {
                Group {
                    if ownedFile != nil { selectedVideoDetails }
                    else { ProgressView("Opening video…") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Club.page)
                .navigationTitle("Match video")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if access == .notDetermined { access = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
            libraryAccess = access
            if access == .limited || access == .authorized {
                let options = PHFetchOptions()
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                let result = PHAsset.fetchAssets(with: .video, options: options)
                photoVideos = result.objects(at: IndexSet(integersIn: 0..<result.count))
            } else { photoVideos = [] }
        }
        .onDisappear { previewPlayer?.pause() }
        .onChange(of: selection.first) { _, item in
            if let item { selectedAsset = nil; importVideo(item) }
        }
    }

    private var activityRows: some View {
        VStack(alignment: .leading, spacing: 12) {
            MatchActivityRows(cloud: cloud)
        }.padding(16)
    }

    private var videoLibrary: some View {
        VStack(spacing: 8) {
            if let importError { Text(importError).font(.caption).foregroundStyle(.red) }
            if libraryAccess == .authorized || libraryAccess == .limited {
                UploadVideoGrid(assets: photoVideos, videos: cloud.videos) { asset in
                    selectedAsset = asset
                    importAsset(asset)
                }
                .disabled(busy)
                if libraryAccess == .limited || photoVideos.isEmpty {
                    PhotosPicker(selection: $selection, maxSelectionCount: 1, matching: .videos, preferredItemEncoding: .current, photoLibrary: .shared()) {
                        Label("Videos", systemImage: "film")
                    }.disabled(busy)
                }
            } else {
                PhotosPicker(selection: $selection, maxSelectionCount: 1, selectionBehavior: .continuous, matching: .videos, preferredItemEncoding: .current, photoLibrary: .shared()) {
                    Label("Videos", systemImage: "film")
                }
                .photosPickerStyle(.inline)
                .photosPickerAccessoryVisibility(.hidden)
                .photosPickerDisabledCapabilities(.collectionNavigation)
                .disabled(busy)
                .frame(maxHeight: .infinity)
            }
        }
    }

    private var selectedVideoDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let file = ownedFile {
                    PlayerReferencePicker(file: file, reference: $playerReference).id(file)
                }
                if let previewPlayer {
                    DisclosureGroup("Preview video") {
                    OrientedVideoPreview(player: previewPlayer)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                if ownedFile != nil {
                    HStack {
                        Image(systemName: "pencil").foregroundStyle(.secondary)
                        TextField("Badminton match", text: $matchName)
                            .accessibilityLabel("Match name")
                    }.font(.subheadline)
                }
                if let importError { Text(importError).font(.caption).foregroundStyle(.red) }
                if let costSeconds, let balance = AnalysisBilling.shared.availableSeconds {
                    Text(AnalysisCredits.projection(balance: balance, cost: costSeconds))
                        .font(.subheadline).foregroundStyle(Club.muted)
                }
                Text("Analyze uploads the original video to Rallytics for scoring. You can switch apps while it uploads.")
                    .font(.footnote).foregroundStyle(Club.muted)
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            analyzeButton
                .frame(maxWidth: 480)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
        }
    }

    private var analyzeButton: some View {
        Button {
            guard canUpload, let file = ownedFile else { return }
            ownedFile = nil
            let typed = matchName.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = typed.isEmpty ? "Badminton match" : String(typed.prefix(200))
            var photosDate: Date?
            let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if (access == .authorized || access == .limited), let id = selection.first?.itemIdentifier {
                photosDate = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject?.creationDate
            }
            cloud.startUpload(file: file, title: title,
                              ownsFile: true, playerReference: playerReference, photosDate: selectedAsset?.creationDate ?? photosDate,
                              photoAssetKey: (selectedAsset?.localIdentifier ?? selection.first?.itemIdentifier).map(photoKey))
            returnToLibrary()
        } label: {
            Text(costSeconds.map { String(localized: "Analyze · \(AnalysisCredits.label($0))") } ?? String(localized: "Checking cost…"))
                .font(.headline.bold())
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 50)
                .foregroundStyle(canUpload ? Club.page : Club.muted)
                .background(canUpload ? Club.lime : Club.card, in: Capsule())
                .overlay { Capsule().strokeBorder(canUpload ? Color.clear : Club.line) }
        }.buttonStyle(.plain)
        .disabled(!canUpload)
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
    }

    private func importAsset(_ asset: PHAsset) {
        importFile {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .fullSizeVideo }) ?? resources.first(where: { $0.type == .video }) else {
                throw URLError(.cannotOpenFile)
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension((resource.originalFilename as NSString).pathExtension)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            do {
                try await PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options)
                return file
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
    }

    private func importVideo(_ item: PhotosPickerItem) {
        importFile {
            guard let picked = try await item.loadTransferable(type: PickedVideo.self) else {
                throw URLError(.cannotOpenFile)
            }
            return picked.url
        }
    }

    private func importFile(_ load: @escaping () async throws -> URL) {
        let id = UUID()
        importID = id
        importing = true; importError = nil
        Task {
            defer { if importID == id { importing = false } }
            do {
                let file = try await load()
                guard importID == id else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                clearTemporary(); ownedFile = file
                previewPlayer = AVPlayer(url: file)
                let duration = try await AVURLAsset(url: file).load(.duration).seconds
                guard importID == id else { return }
                guard let seconds = AnalysisCredits.cost(duration) else {
                    importError = String(localized: "Choose a video up to 60 minutes long.")
                    return
                }
                costSeconds = seconds
                try await AnalysisBilling.shared.refreshBalance()
            } catch {
                guard importID == id else { return }
                if ownedFile == nil { returnToLibrary() }
                importError = error.localizedDescription
            }
        }
    }

    private func returnToLibrary() {
        guard importID != nil else { return }
        importID = nil
        importing = false
        clearTemporary()
        selectedAsset = nil
        selection = []
        matchName = ""
        importError = nil
    }

    private func clearTemporary() {
        costSeconds = nil
        playerReference = nil
        previewPlayer?.pause(); previewPlayer = nil
        if let ownedFile { try? FileManager.default.removeItem(at: ownedFile) }
        ownedFile = nil
    }
}

struct PlayerReference: Codable {
    let frame: Int
    let x, y, w, h: Double
    var rect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

private struct SelectionFrame {
    let index: Int
    let image: CGImage
    let boxes: [CGRect]

    static func load(_ url: URL) async throws -> [Self] {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let indices = Set(zip([2.0, 8, 16, 28], [0.12, 0.3, 0.5, 0.75]).map {
            Int(min($0.0, duration * $0.1) * 3)
        }).sorted()
        var frames = [Self]()
        for index in indices {
            try Task.checkCancellation()
            guard let sample = try? await generator.image(at: FramePackage.sampleTime(index: index, duration: duration)) else { continue }
            let image = sample.image
            let width = CGFloat(image.width), height = CGFloat(image.height)
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            var boxes = [CGRect]()
            for roi in [unit, CGRect(x: 0.18, y: 0.26, width: 0.64, height: 0.52)] {
                let pixels = roi.applying(.init(scaleX: width, y: height)).integral
                guard let crop = image.cropping(to: pixels) else { continue }
                let request = VNDetectHumanRectanglesRequest()
                request.upperBodyOnly = false
                try? VNImageRequestHandler(cgImage: crop).perform([request])
                for person in request.results ?? [] {
                    let b = person.boundingBox
                    let box = CGRect(x: (pixels.minX + b.minX*pixels.width)/width,
                                     y: (pixels.minY + (1-b.maxY)*pixels.height)/height,
                                     width: b.width*pixels.width/width, height: b.height*pixels.height/height).intersection(unit)
                    guard !box.isEmpty, !boxes.contains(where: {
                        let overlap = $0.intersection(box)
                        return !overlap.isNull && overlap.width*overlap.height > 0.65*min(box.width*box.height, $0.width*$0.height)
                    }) else { continue }
                    boxes.append(box)
                }
            }
            frames.append(Self(index: index, image: sample.image, boxes: boxes))
        }
        return frames
    }
}

private struct PlayerReferencePicker: View {
    let file: URL
    @Binding var reference: PlayerReference?
    @State private var frames = [SelectionFrame]()
    @State private var current = 0
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tap yourself on court").font(.headline)
            if frames.indices.contains(current) {
                let frame = frames[current]
                Image(decorative: frame.image, scale: 1).resizable().scaledToFit()
                    .overlay {
                        GeometryReader { geo in
                            ZStack {
                                ForEach(frame.boxes.indices, id: \.self) { i in
                                    outline(frame.boxes[i], size: geo.size, color: .white)
                                        .accessibilityHidden(true)
                                }
                                if let reference, reference.frame == frame.index {
                                    outline(reference.rect, size: geo.size, color: Club.lime)
                                }
                            }.frame(width: geo.size.width, height: geo.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture { point in
                                let x = point.x/geo.size.width, y = point.y/geo.size.height
                                let hit = frame.boxes.filter { $0.contains(CGPoint(x: x, y: y)) }
                                    .min { $0.width*$0.height < $1.width*$1.height }
                                let rect = hit ?? CGRect(x: min(0.88,max(0,x-0.06)), y: min(0.72,max(0,y-0.14)), width: 0.12, height: 0.28)
                                reference = PlayerReference(frame: frame.index, x: rect.minX, y: rect.minY, w: rect.width, h: rect.height)
                            }
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 10))
                HStack {
                    if frames.count > 1 {
                        Button("Another frame") { current = (current+1) % frames.count; reference = nil }
                    }
                    Spacer()
                    if reference != nil { Button("Clear selection") { reference = nil } }
                }.font(.subheadline)
                if let reference, reference.frame == frame.index,
                   let portrait = frame.image.cropping(to: reference.rect.applying(
                       .init(scaleX: CGFloat(frame.image.width), y: CGFloat(frame.image.height))
                   ).integral) {
                    HStack(spacing: 12) {
                        Image(decorative: portrait, scale: 1)
                            .resizable().scaledToFit()
                            .frame(width: 80, height: 96)
                            .background(Club.page, in: RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Selected player").font(.headline)
                            Text("Tap another player on the court to change your selection.")
                                .font(.subheadline).foregroundStyle(Club.muted)
                        }
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Club.card, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    Text("Optional. You can also choose your side after analysis.")
                        .font(.caption).foregroundStyle(Club.muted)
                }
            } else if loading {
                ProgressView("Finding players…")
            } else {
                Text("You can choose your side after analysis.").font(.caption)
            }
        }.task(id: file) {
            let found = (try? await SelectionFrame.load(file)) ?? []
            guard !Task.isCancelled else { return }
            frames = found
            current = found.firstIndex { $0.boxes.filter { (0.2...0.8).contains($0.midX) }.count >= 2 } ?? 0
            loading = false
        }
    }

    private func outline(_ rect: CGRect, size: CGSize, color: Color) -> some View {
        RoundedRectangle(cornerRadius: 3).strokeBorder(color, lineWidth: color == .white ? 1.5 : 3)
            .frame(width: rect.width*size.width, height: rect.height*size.height)
            .position(x: rect.midX*size.width, y: rect.midY*size.height)
    }
}
