import SwiftUI
import AVFAudio
import FirebaseCore
import FirebaseAuth
import GoogleSignIn
import FirebaseFirestore
import FirebaseMessaging
import UserNotifications

final class FirebaseAppDelegate: NSObject, UIApplicationDelegate, MessagingDelegate, UNUserNotificationCenterDelegate {
    @MainActor static var phoneOrientations: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .phone ? Self.phoneOrientations : .all
    }

    @MainActor static func setMatchOrientationPolicy(open: Bool) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        phoneOrientations = open ? .allButUpsideDown : .portrait
        updateOrientation(open ? nil : .portrait)
    }

    @MainActor static func updateOrientation(_ target: UIInterfaceOrientationMask?) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive && $0.keyWindow != nil }) else { return }
        var controller = scene.keyWindow?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
        if let target {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: target))
        }
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == MatchTransfers.identifier else { completionHandler(); return }
        MatchTransfers.shared.finishedEvents = completionHandler
        _ = MatchTransfers.shared.session
    }
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if #available(iOS 26.0, *) { UploadRuntime.shared.register() }
        // AVPlayer activates the session when playback begins.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        } catch {
            NSLog("Could not configure video playback audio: %@", error.localizedDescription)
        }
        FirebaseApp.configure()
        UNUserNotificationCenter.current().delegate = self
        Messaging.messaging().delegate = self
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Messaging.messaging().apnsToken = token
        Messaging.messaging().token { token, _ in
            Task { @MainActor in await PushCenter.shared.register(token) }
        }
    }

    func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        Task { @MainActor in await PushCenter.shared.register(fcmToken) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let id = response.notification.request.content.userInfo["videoId"] as? String {
            await MainActor.run { PushCenter.shared.pendingMatchID = id }
        }
    }

}

@MainActor @Observable final class PushCenter {
    static let shared = PushCenter()
    var pendingMatchID: String?
    private let uploaded = "push.hasUploaded"
    private var syncing = false
    private var latestToken: String?

    func uploadCompleted() {
        UserDefaults.standard.set(true, forKey: uploaded)
        activate()
    }

    func activate() {
        guard UserDefaults.standard.bool(forKey: uploaded), UIApplication.shared.applicationState == .active else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            var status = await center.notificationSettings().authorizationStatus
            if status == .notDetermined {
                guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
                status = .authorized
            }
            if [.authorized, .provisional, .ephemeral].contains(status) {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    func register(_ token: String?) async {
        guard let token, !token.isEmpty, UserDefaults.standard.bool(forKey: uploaded),
              Messaging.messaging().apnsToken != nil else { return }
        latestToken = token
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while let next = latestToken, let uid = Auth.auth().currentUser?.uid {
            latestToken = nil
            let key = "push.registered." + uid
            let old = UserDefaults.standard.string(forKey: key)
            guard old != next else { continue }
            let db = Firestore.firestore()
            let devices = db.collection("users").document(uid).collection("devices")
            let batch = db.batch()
            batch.setData(["platform": "ios", "updatedAt": FieldValue.serverTimestamp()], forDocument: devices.document(next))
            if let old { batch.deleteDocument(devices.document(old)) }
            do {
                try await batch.commit()
                UserDefaults.standard.set(next, forKey: key)
            } catch {
                // APNs registration on the next activation retries Firestore registration.
                NSLog("Could not register notifications: %@", error.localizedDescription)
            }
        }
    }
}

@main struct BetterOnCourtApp: App {
    @UIApplicationDelegateAdaptor(FirebaseAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var cloud = CloudVideos()
    @State private var invitation: String?
    @State private var matchPlayback = MatchPlayback()
    @State private var invitationError: String?

    var body: some Scene {
        WindowGroup {
            BillingRoot()
                .onOpenURL { url in
                    if GIDSignIn.sharedInstance.handle(url) { return }
                    if let invite = MatchSharing.invite(from: url) { invitation = invite }
                }
                .task(id: invitation) {
                    guard let invitation else { return }
                    defer { if self.invitation == invitation { self.invitation = nil } }
                    do {
                        _ = try await cloud.userID()
                        let video = try await MatchSharing.open(invitation)
                        try Task.checkCancellation()
                        matchPlayback.open(video, playerSide: nil)
                    } catch {
                        if !Task.isCancelled { invitationError = error.localizedDescription }
                    }
                }
                .fullScreenCover(isPresented: $matchPlayback.isPresented, onDismiss: {
                    matchPlayback.startWithHighlight = false
                    if #unavailable(iOS 26.0) { matchPlayback.stop() }
                }) {
                    if let video = matchPlayback.video {
                        RallyReplay(video: cloud.videos.first { $0.id == video.id } ?? video,
                                    startWithHighlight: matchPlayback.startWithHighlight,
                                    playerSide: matchPlayback.playerSide, playback: matchPlayback.playback)
                    }
                }
                .alert("Couldn’t open match", isPresented: Binding(
                    get: { invitationError != nil },
                    set: { if !$0 { invitationError = nil } }
                )) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(invitationError ?? "")
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    matchPlayback.playback.sceneChanged(to: phase)
                    if phase == .active { PushCenter.shared.activate() }
                }
                .environment(cloud)
                .environment(matchPlayback)
                .tint(Club.lime)
                .preferredColorScheme(.dark)
        }
    }
}
