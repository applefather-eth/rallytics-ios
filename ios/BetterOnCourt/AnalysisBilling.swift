import SwiftUI
import FirebaseAuth
import FirebaseCore
import GoogleSignIn
import RevenueCat
import RevenueCatUI

// Public source builds must use the developer's own services.
enum RallyticsBuildConfiguration {
    static func value(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.hasPrefix("$(")
        else { return nil }
        return value
    }

    static func httpsURL(_ key: String) -> URL? {
        guard let value = value(key), let url = URL(string: value),
              url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil
        else { return nil }
        return url
    }

    static var shareHost: String {
        guard let host = value("RallyticsShareHost"),
              host.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil
        else { return "rallytics.example.invalid" }
        return host
    }

    static func missing(_ setting: String) -> NSError {
        NSError(domain: "RallyticsConfiguration", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(setting) is not configured in Local.xcconfig."])
    }
}

enum AnalysisCredits {
    static func label(_ seconds: Int) -> String {
        let value = (Double(seconds) / 60).formatted(.number.precision(.fractionLength(0...2)))
        return seconds == 60 ? String(localized: "\(value) credit") : String(localized: "\(value) credits")
    }

    static func cost(_ duration: Double) -> Int? {
        guard duration.isFinite, duration > 0, duration <= 3600 else { return nil }
        return Int(ceil(duration))
    }

    static func projection(balance: Int, cost: Int) -> String {
        balance >= cost ? String(localized: "\(label(balance - cost)) after analysis") : String(localized: "\(label(cost - balance)) more needed")
    }
}

@MainActor @Observable
final class AnalysisBilling {
    static let shared = AnalysisBilling()
    private(set) var activeProductID: String?
    var entitled: Bool { activeProductID != nil }
    private(set) var availableSeconds: Int?
    private(set) var packages: [Package] = []
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var referralCode: String?
    var issue: String?
    var canOpen: Bool { entitled || (availableSeconds ?? 0) > 0 }

    func start(cloud: CloudVideos) async {
        guard !busy else { return }
        busy = true
        issue = nil
        defer { busy = false; loaded = true }
        do {
            let uid = try await cloud.userID()
            if !Purchases.isConfigured {
                guard let key = RallyticsBuildConfiguration.value("RallyticsRevenueCatAPIKey") else {
                    throw RallyticsBuildConfiguration.missing("RevenueCat SDK key")
                }
                Purchases.configure(withAPIKey: key, appUserID: uid)
            } else if Purchases.shared.appUserID != uid {
                _ = try await Purchases.shared.logIn(uid)
            }
            apply(try await Purchases.shared.customerInfo())
            async let offered = Purchases.shared.offerings()
            do { try await refreshBalance() }
            catch { issue = error.localizedDescription }
            packages = try await offered.current?.availablePackages ?? []
        } catch { issue = error.localizedDescription }
    }

    private func apply(_ info: CustomerInfo) {
        activeProductID = info.entitlements.active["pro"]?.productIdentifier
    }

    func refreshBalance(applying code: String? = nil) async throws {
        guard let user = Auth.auth().currentUser else { throw URLError(.userAuthenticationRequired) }
        let token = try await user.getIDTokenResult(forcingRefresh: true).token
        guard let url = RallyticsBuildConfiguration.httpsURL("RallyticsBalanceURL") else {
            throw RallyticsBuildConfiguration.missing("Analysis balance URL")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let code {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["code": code])
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            struct Failure: Decodable { let error: String }
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error
            throw NSError(domain: "Rallytics", code: 2, userInfo: [NSLocalizedDescriptionKey: message ?? String(localized: "Couldn’t load your credit balance.")])
        }
        struct Balance: Decodable {
            let availableSeconds: Int
            let referralCode: String?
        }
        let balance = try JSONDecoder().decode(Balance.self, from: data)
        availableSeconds = balance.availableSeconds
        referralCode = balance.referralCode
    }

    func check(duration: Double) async throws {
        try await refreshBalance()
        guard Double(availableSeconds ?? 0) >= ceil(duration) else {
            throw NSError(domain: "Rallytics", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "You need more analysis credits. Open Analysis credits to top up.")])
        }
    }

    func purchase(_ package: Package) async {
        guard !busy, Purchases.isConfigured else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await Purchases.shared.purchase(package: package)
            guard !result.userCancelled else { return }
            apply(result.customerInfo)
            try await refreshBalance()
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    func restore() async {
        guard !busy, Purchases.isConfigured else { return }
        busy = true
        defer { busy = false }
        do {
            apply(try await Purchases.shared.restorePurchases())
            try await refreshBalance()
            issue = canOpen ? nil : String(localized: "No active plan or remaining credits were found.")
        } catch { issue = error.localizedDescription }
    }
}

private enum AnalysisOffer: String, CaseIterable, Identifiable {
    case weekly, yearly, lifetime, minutes30, minutes100
    static let subscriptionPlans: [Self] = [.weekly, .yearly]
    var id: Self { self }
    var productID: String { (Bundle.main.bundleIdentifier ?? "org.example.rallytics") + "." + rawValue }
    var details: (name: String, quota: String, period: String, usPrice: String) {
        switch self {
        case .weekly: (String(localized: "Weekly"), String(localized: "40 analysis minutes each week"), String(localized: "/ week"), "$5.00")
        case .yearly: (String(localized: "Yearly"), String(localized: "70 analysis minutes each month"), String(localized: "/ year"), "$99.00")
        case .lifetime: (String(localized: "Lifetime"), String(localized: "2,500 total analysis minutes"), String(localized: "one time"), "$299.99")
        case .minutes30: (String(localized: "30 credits"), String(localized: "Never expires"), String(localized: "one time"), "$2.99")
        case .minutes100: (String(localized: "100 credits"), String(localized: "Never expires"), String(localized: "one time"), "$8.99")
        }
    }
    var isPack: Bool { self == .minutes30 || self == .minutes100 }
}

struct AnalysisPaywall: View {
    @Environment(CloudVideos.self) private var cloud
    let billing: AnalysisBilling
    @State private var draftCode = ""
    @FocusState private var editingCode: Bool
    @State private var applyingCode = false
    private var normalizedCode: String { draftCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }

    @State private var manage = false
    @State private var pickedOffer: AnalysisOffer = .yearly
    private var selection: AnalysisOffer {
        if pickedOffer.isPack == billing.entitled { return pickedOffer }
        return billing.entitled ? .minutes30 : .yearly
    }

    private func package(_ offer: AnalysisOffer) -> Package? {
        billing.packages.first { $0.storeProduct.productIdentifier == offer.productID }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if billing.entitled {
                    creditAccount
                } else {
                    Image("RallyticsBadge").resizable().frame(width: 74, height: 74)
                        .clipShape(RoundedRectangle(cornerRadius: 18)).accessibilityHidden(true)
                    Text("Review your game\nwith Rallytics")
                        .font(.system(.largeTitle, design: .rounded, weight: .bold))
                        .multilineTextAlignment(.center).padding(.top, 6)
                    Text("Replay your rallies and see how each point was won.")
                        .foregroundStyle(Club.muted).multilineTextAlignment(.center).frame(maxWidth: 310)
                    VStack(spacing: 9) {
                        ForEach(AnalysisOffer.subscriptionPlans) { offer in
                            offerCard(offer)
                        }
                    }.padding(.top, 8)
                }
                referralEntry
                if !billing.entitled, let seconds = billing.availableSeconds {
                    LabeledContent("Available credits", value: AnalysisCredits.label(seconds))
                        .padding(16).background(Club.card, in: RoundedRectangle(cornerRadius: 15))
                }
                profileLinks
                if let issue = billing.issue { Text(issue).font(.footnote).foregroundStyle(Club.muted) }
            }.frame(maxWidth: 480).padding(.horizontal, 18).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { checkout }
        .background(Club.page.ignoresSafeArea()).tint(Club.gold)
        .sheet(isPresented: $manage) { CustomerCenterView() }
    }

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var balanceSize: CGFloat = 64

    private var profileLinks: some View {
        VStack(alignment: .leading, spacing: 12) {
            GoogleAccountLink()
            Link("Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
            NavigationLink { WebConnectionView() } label: {
                Label("Connect web", systemImage: "laptopcomputer")
            }
            Link("Support", destination: URL(string: "https://rallytics.club/support.html")!)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Club.card, in: RoundedRectangle(cornerRadius: 15))
    }

    private var referralEntry: some View {
        HStack(spacing: 12) {
            Image(systemName: billing.referralCode == nil ? "ticket" : "checkmark.circle.fill")
                .foregroundStyle(Club.gold)
                .accessibilityHidden(true)
            if let code = billing.referralCode {
                Text(verbatim: code).font(.body.monospaced().weight(.semibold))
                    .accessibilityLabel(Text("Referral code") + Text(" ") + Text(verbatim: code))
                Spacer()
                Button { Task { await billing.start(cloud: cloud) } } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Refresh").disabled(billing.busy)
            } else {
                TextField("Enter referral code", text: $draftCode,
                          prompt: Text("Enter referral code").foregroundStyle(Club.muted))
                    .textFieldStyle(.plain).focused($editingCode)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .submitLabel(.done).onSubmit(applyReferral)
                    .disabled(applyingCode)
                if applyingCode {
                    ProgressView().frame(width: 44, height: 44)
                } else if !normalizedCode.isEmpty {
                    Button(action: applyReferral) {
                        Image(systemName: "arrow.right.circle.fill")
                            .font(.title2).frame(width: 44, height: 44)
                    }.accessibilityLabel("Apply").disabled(billing.busy)
                }
            }
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .padding(.leading, 16).padding(.trailing, 6).frame(minHeight: 52)
        .background(Club.card, in: RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15)
                .strokeBorder(editingCode ? Club.gold : Club.line)
                .allowsHitTesting(false)
        }
    }

    private func applyReferral() {
        guard !applyingCode, !billing.busy, !normalizedCode.isEmpty else { return }
        let code = normalizedCode
        applyingCode = true
        Task {
            defer { applyingCode = false }
            do {
                try await billing.refreshBalance(applying: code)
                draftCode = ""
                editingCode = false
                billing.issue = nil
            } catch { billing.issue = error.localizedDescription }
        }
    }

    private var creditAccount: some View {
        let plan = AnalysisOffer.allCases.first { $0.productID == billing.activeProductID }
        return VStack(alignment: .leading, spacing: 20) {
            Text("Plan & credits").font(.largeTitle.bold())
            VStack(alignment: .leading, spacing: 8) {
                Label("Available credits", systemImage: "wallet.bifold").font(.headline)
                if let seconds = billing.availableSeconds {
                    Text((Double(seconds) / 60).formatted(.number.precision(.fractionLength(0...2))))
                        .font(.system(size: balanceSize, weight: .bold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.45)
                        .accessibilityLabel(AnalysisCredits.label(seconds))
                } else if billing.busy {
                    ProgressView().tint(Club.buttonInk)
                } else {
                    Button("Retry balance") { Task { await billing.start(cloud: cloud) } }
                        .buttonStyle(.bordered)
                }
                Text("1 credit = 1 minute of video").font(.footnote)
            }
            .foregroundStyle(Club.buttonInk)
            .padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(Club.uploadFill, in: RoundedRectangle(cornerRadius: 22))

            VStack(alignment: .leading, spacing: 8) {
                Label(plan.map { String(localized: "Current plan · \($0.details.name) Pro") } ?? String(localized: "Current plan · Pro"),
                      systemImage: "crown.fill").font(.headline)
                if plan == .weekly || plan == .yearly {
                    Button("Manage subscription") { manage = true }.font(.subheadline)
                }
            }
            Divider()
            Text("Add credits").font(.title2.bold())
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                ForEach(AnalysisOffer.allCases.filter(\.isPack)) { offer in
                    let chosen = selection == offer
                    Button { pickedOffer = offer } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(chosen ? Club.gold : Club.muted)
                            Text(offer.details.name).font(.title3.bold()).foregroundStyle(.white)
                            Text(package(offer)?.localizedPriceString ?? "US " + offer.details.usPrice)
                                .font(.subheadline).foregroundStyle(Club.muted)
                        }
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(chosen ? Club.gold.opacity(0.12) : Club.card, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(chosen ? Club.gold : Club.line))
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            Text("Purchased credits never expire.").font(.footnote).foregroundStyle(Club.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func offerCard(_ offer: AnalysisOffer) -> some View {
        let chosen = offer == selection
        let info = offer.details
        return Button { pickedOffer = offer } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(info.name).font(.headline)
                    Text(info.quota).font(.subheadline).foregroundStyle(Club.muted)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(package(offer)?.localizedPriceString ?? "US " + info.usPrice)
                        .font(.title3.bold()).foregroundStyle(chosen ? Club.gold : .white)
                    Text(info.period).font(.caption).foregroundStyle(Club.muted)
                }
            }.padding(.horizontal, 17).padding(.vertical, 12)
                .background(chosen ? Club.gold.opacity(0.13) : Club.card, in: RoundedRectangle(cornerRadius: 19))
                .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(chosen ? Club.gold : Club.line, lineWidth: chosen ? 1.6 : 1))
        }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var checkout: some View {
        let item = package(selection)
        return VStack(spacing: 10) {
            if item == nil && !billing.busy {
                HStack {
                    Text("App Store price unavailable.").foregroundStyle(Club.muted)
                    Button("Try again") { Task { await billing.start(cloud: cloud) } }
                }.font(.footnote)
            }
            Button {
                guard let item else { return }
                Task { await billing.purchase(item) }
            } label: {
                Text(selection.isPack ? String(localized: "Add \(selection.details.name)") : String(localized: "Start with \(selection.details.name)"))
                    .font(.headline.bold()).foregroundStyle(Club.buttonInk).frame(maxWidth: .infinity)
                    .padding(.vertical, 16).background(Club.uploadFill, in: RoundedRectangle(cornerRadius: 16))
            }.opacity(item == nil || billing.busy ? 0.6 : 1)
            .disabled(item == nil || billing.busy || applyingCode || (billing.referralCode == nil && !normalizedCode.isEmpty))
            HStack {
                Button("Restore Purchases") { Task { await billing.restore() } }.disabled(billing.busy)
                Spacer()
                Menu("Terms & Privacy") {
                    Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                    Link("Privacy", destination: URL(string: "https://rallytics.club/privacy.html")!)
                }
            }.font(.footnote.weight(.semibold)).foregroundStyle(Club.muted)
        }.padding(16).frame(maxWidth: 480).background(Club.card, in: RoundedRectangle(cornerRadius: 23))
            .padding(.horizontal, 16).padding(.vertical, 6).frame(maxWidth: .infinity).background(Club.page)
    }
}

private struct WebConnectionView: View {
    @Environment(CloudVideos.self) private var cloud
    @State private var code = ""
    @State private var busy = false
    @State private var approved = false
    @State private var issue: String?
    @FocusState private var editing: Bool
    private var normalized: String {
        code.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    var body: some View {
        Form {
            Section {
                Link("Open Rallytics on the web", destination: URL(string: "https://rallytics.club/app/")!)
                Text("On your computer, choose Connect iPhone. Enter the eight-character code shown in that browser.")
                    .foregroundStyle(.secondary)
            }
            Section("Browser connection code") {
                TextField("ABCD EFGH", text: $code)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.title2.monospaced())
                    .focused($editing)
                    .disabled(busy || approved)
                    .onChange(of: code) { _, value in
                        if value.count > 12 { code = String(value.prefix(12)) }
                    }
                Text("Approving gives this browser access to your cloud matches and analysis credits. Only enter a code from your own browser. Disconnect on the web when you finish on a shared computer.")
                    .font(.footnote).foregroundStyle(.secondary)
                if approved {
                    Label("Browser connected. You can return to your computer.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Club.lime)
                } else {
                    Button(busy ? "Connecting…" : "Approve this browser") {
                        editing = false
                        Task { await approve() }
                    }
                    .disabled(busy || normalized.count != 8)
                }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Connect web")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Club.page)
    }

    @MainActor private func approve() async {
        busy = true; issue = nil
        defer { busy = false }
        do {
            _ = try await cloud.userID()
            guard let user = Auth.auth().currentUser else { throw URLError(.userAuthenticationRequired) }
            let host = RallyticsBuildConfiguration.shareHost
            guard let url = URL(string: "https://" + host + "/api/web-session") else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(try await user.getIDToken(), forHTTPHeaderField: "X-Firebase-ID-Token")
            request.httpBody = try JSONEncoder().encode(["action": "approve", "code": normalized])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                struct Failure: Decodable { let error: String }
                let text = (try? JSONDecoder().decode(Failure.self, from: data).error) ?? String(localized: "Could not connect. Create a new code and try again.")
                throw NSError(domain: "WebConnection", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
            }
            approved = true
        } catch is CancellationError {
            return
        } catch { issue = error.localizedDescription }
    }
}

struct BillingRoot: View {
    @Environment(CloudVideos.self) private var cloud
    @Environment(MatchPlayback.self) private var matchPlayback
    @Environment(\.scenePhase) private var phase
    #if DEBUG
    @State private var selectedTab: Section = ProcessInfo.processInfo.arguments.contains("-showHighlights") ? .highlights : .matches
    #else
    @State private var selectedTab: Section = .matches
    #endif
    @State private var push = PushCenter.shared
    private let billing = AnalysisBilling.shared

    private enum Section: Hashable { case matches, highlights, profile, upload }

    var body: some View {
        if #available(iOS 26.1, *) {
            tabs
                .tabBarMinimizeBehavior(.never)
                .tabViewBottomAccessory(isEnabled: matchPlayback.video != nil && !matchPlayback.isPresented) {
                    if let video = matchPlayback.video {
                        PinnedMatchPlayer(session: matchPlayback, video: video)
                    }
                }
        } else if #available(iOS 26.0, *), let video = matchPlayback.video, !matchPlayback.isPresented {
            tabs
                .tabBarMinimizeBehavior(.never)
                .tabViewBottomAccessory { PinnedMatchPlayer(session: matchPlayback, video: video) }
        } else {
            tabs
        }
    }

    private var matchesTab: some View {
        NavigationStack { CloudLibraryView() }
    }

    private var highlightsTab: some View {
        NavigationStack {
            ScrollView {
                if let uid = Auth.auth().currentUser?.uid {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 8) {
                            highlightHeading("Saved highlights")
                            SavedHighlightsSection(uid: uid, videos: cloud.videos)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            highlightHeading("From matches")
                            MatchHighlightsSection(uid: uid, videos: cloud.videos)
                        }
                    }.padding(.vertical, 12).id(uid)
                } else {
                    galleryPlaceholder("person.crop.circle", label: "Sign in to see your highlights.")
                }
            }
            .background(Club.page.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private func highlightHeading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.headline).padding(.horizontal, 12).accessibilityAddTraits(.isHeader)
    }

    private var profileTab: some View {
        NavigationStack {
            AnalysisPaywall(billing: billing)
                .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var tabs: some View {
        Group {
            if #available(iOS 18.0, *) {
                TabView(selection: $selectedTab) {
                    Tab("Matches", systemImage: "film.stack", value: Section.matches) { matchesTab }
                    Tab("Highlights", systemImage: "star", value: Section.highlights) { highlightsTab }
                    Tab("Profile", systemImage: "person.crop.circle", value: Section.profile) { profileTab }
                    Tab("Add video", systemImage: "plus", value: Section.upload) { CloudUploadView() }
                }
            } else {
                TabView(selection: $selectedTab) {
                    matchesTab.tabItem { Label("Matches", systemImage: "film.stack") }.tag(Section.matches)
                    highlightsTab.tabItem { Label("Highlights", systemImage: "star") }.tag(Section.highlights)
                    profileTab.tabItem { Label("Profile", systemImage: "person.crop.circle") }.tag(Section.profile)
                    CloudUploadView().tabItem { Label("Add video", systemImage: "plus") }.tag(Section.upload)
                }
            }
        }
        .tint(Club.lime)
        .onChange(of: push.pendingMatchID, initial: true) { _, id in
            if id != nil {
                selectedTab = .matches
            }
        }
        .task(id: phase) {
            if phase == .active {
                cloud.becameActive()
                await billing.start(cloud: cloud)
            }
        }
    }
}


/// Upgrade the anonymous Firebase account in place: its UID owns videos and credits.
private struct GoogleAccountLink: View {
    @Environment(CloudVideos.self) private var cloud
    @State private var email: String?
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let email {
                Label(email, systemImage: "checkmark.circle.fill")
                Text("Sign in with the same Google account at rallytics.club/app to use your matches and credits on the web.")
                    .font(.footnote).foregroundStyle(Club.muted)
            } else {
                Button { Task { await linkGoogle() } } label: {
                    HStack {
                        Label("Link Google", systemImage: "person.crop.circle.badge.checkmark")
                        if busy { ProgressView() }
                    }
                }.disabled(busy)
                Text("Keep your matches and credits. Use the same Google account on the web.")
                    .font(.footnote).foregroundStyle(Club.muted)
            }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.red).accessibilityAddTraits(.updatesFrequently) }
        }
        .task { refreshIdentity() }
    }

    private func refreshIdentity() {
        email = Auth.auth().currentUser?.providerData.first { $0.providerID == "google.com" }?.email
    }

    @MainActor private func linkGoogle() async {
        busy = true
        issue = nil
        defer { busy = false }
        do {
            let uid = try await cloud.userID()
            guard let user = Auth.auth().currentUser, user.uid == uid,
                  let clientID = FirebaseApp.app()?.options.clientID else {
                throw NSError(domain: "GoogleAccountLink", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: String(localized: "Google sign-in is not configured. Please update Rallytics.")])
            }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard var presenter = scenes.filter({ $0.activationState == .foregroundActive })
                .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return }
            while let next = presenter.presentedViewController { presenter = next }
            GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)
            let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter)
            guard let token = result.user.idToken?.tokenString else {
                throw NSError(domain: "GoogleAccountLink", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: String(localized: "Google did not return a sign-in token. Please try again.")])
            }
            let credential = GoogleAuthProvider.credential(withIDToken: token, accessToken: result.user.accessToken.tokenString)
            // Never sign in to a different Firebase user here: that would orphan this library.
            _ = try await user.link(with: credential)
            _ = try await user.getIDToken(forcingRefresh: true)
            refreshIdentity()
        } catch {
            let failure = error as NSError
            if failure.domain == kGIDSignInErrorDomain && failure.code == GIDSignInError.canceled.rawValue { return }
            if failure.domain == AuthErrorDomain &&
                [AuthErrorCode.credentialAlreadyInUse.rawValue, AuthErrorCode.emailAlreadyInUse.rawValue].contains(failure.code) {
                issue = String(localized: "This Google account is linked to another Rallytics account. Your matches and credits have not changed. Choose another Google account, or use Connect web to access this account with a code.")
            } else {
                issue = failure.localizedDescription
            }
        }
    }
}
