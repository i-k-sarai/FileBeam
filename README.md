# FileBeam

Peer-to-peer encrypted file transfer app built with Flutter and WebRTC.

## Getting Started

### Prerequisites

- Flutter 3.50.1+
- Java 17 (for Android builds)
- Xcode 15+ (for iOS builds)

### Local setup

1. Clone the repo and install dependencies:
   ```bash
   flutter pub get
   ```

2. Add the Firebase config files (not checked into git):
   - `android/app/google-services.json`
   - `ios/Runner/GoogleService-Info.plist`
   - `lib/firebase_options.dart`

3. Run the app:
   ```bash
   flutter run
   ```

## CI/CD

GitHub Actions builds a release APK and iOS archive on every push/merge to `main`. The workflow lives at `.github/workflows/build.yml`.

### Required GitHub Secrets

Before the workflow can run, add these secrets in **Settings > Secrets and variables > Actions**:

| Secret | How to generate |
|---|---|
| `GOOGLE_SERVICES_JSON` | `base64 -i android/app/google-services.json` |
| `GOOGLE_SERVICE_INFO_PLIST` | `base64 -i ios/Runner/GoogleService-Info.plist` |
| `FIREBASE_OPTIONS_DART` | `base64 -i lib/firebase_options.dart` |

### Optional: iOS code signing

Without signing secrets the workflow produces an unsigned `.xcarchive`. To build a distributable `.ipa`, add these additional secrets:

| Secret | Description |
|---|---|
| `IOS_P12_BASE64` | Base64 of your `.p12` distribution certificate |
| `IOS_P12_PASSWORD` | Password for the `.p12` file |
| `IOS_PROVISION_PROFILE` | Base64 of your `.mobileprovision` file |
| `IOS_KEYCHAIN_PASSWORD` | Any random password (used for the temp CI keychain) |
| `IOS_EXPORT_OPTIONS` | Base64 of your `ExportOptions.plist` |

### Build artifacts

After a successful run, download the APK or IPA from the workflow's **Artifacts** section on GitHub.
