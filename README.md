# Rallytics for iOS

Native SwiftUI client for badminton match review and on-device movement analysis.

This source-only repository contains the iOS client and its build inputs/instructions. It does not contain a production Firebase configuration, Apple signing credentials, private build infrastructure, server source, user data or the original repository history. The included source is licensed under the [GNU AGPL v3.0](LICENSE).

## Set up a build

1. Install Xcode 26 or newer with iOS support, and Python 3.12. The checked-in Xcode project is authoritative; no project generator is needed.
2. Copy `ios/Config/Local.xcconfig.example` to `ios/Config/Local.xcconfig`. Set your bundle identifier and Apple team. For backend features, use your own HTTPS endpoints, RevenueCat public SDK key, associated domain and Google reversed client ID.
3. For a runnable app, download your iOS `GoogleService-Info.plist` from your own Firebase project to `ios/BetterOnCourt/GoogleService-Info.plist`. The committed example plist is a placeholder for compilation only. For an unsigned compile only, if you do not have a real plist yet, run `cp -n ios/BetterOnCourt/GoogleService-Info.plist.example ios/BetterOnCourt/GoogleService-Info.plist` from the repo root. The local copy is ignored by Git; a valid developer-owned plist is required to run the app. Sign-in, storage, billing, cloud analysis and push are not provided by this repo. Do not point a development build at the production services.
4. From the repo root, run `bash ios/scripts/prepare-movement-model.sh`. It checks the original YOLO11x-pose weights against a pinned hash, exports to Core ML, validates the 768×448 model contract, and puts the generated package in `models/`. See [third-party notices](THIRD_PARTY_NOTICES.md).
5. Open `ios/BetterOnCourt.xcodeproj` and select the shared `BetterOnCourt` scheme. For an unsigned Simulator compile: `xcodebuild -project ios/BetterOnCourt.xcodeproj -scheme BetterOnCourt -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`.

Authentication and cloud features require compatible services set up separately. This repository alone is not a complete server deployment. Before distributing an Apple build from this source, confirm the source offered matches the exact binary and verify the applicable third-party licenses and distribution terms.
