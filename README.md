# FileBeam

Peer-to-peer encrypted file transfer for Android and iOS. Send files directly between devices over WebRTC — no cloud storage, no file size limits, no third-party servers touching your data.

## Why FileBeam?

Most file-sharing services upload your files to a server before the other person can download them. That means a company stores your data, enforces size limits, and can read what you send.

FileBeam works differently. It establishes a direct connection between the sender and receiver using WebRTC. Files travel straight from one device to the other. The server is only used for the initial handshake — it never sees or stores your files.

## How It Works

### Sending files

1. Pick one or more files from your device.
2. FileBeam creates a session and generates a share link with a QR code.
3. Share the link (or let the recipient scan the QR code).
4. Once the recipient connects, a direct peer-to-peer connection is established.
5. Both sides see a 6-digit verification code to confirm the connection is authentic.
6. Files transfer directly between the two devices.
7. The recipient's device verifies every file's SHA-256 hash against the sender's manifest.

### Sending to friends

You can add friends by username. Once added, send files directly to a friend — they receive a push notification and can accept or decline the transfer from the app.

### Receiving files

- Tap a share link or scan the QR code.
- Review the file list and accept or reject the transfer.
- Files are saved to your device once the integrity check passes.

## Security

Security is not an afterthought — it is the core design constraint. Every layer is built to ensure that no one other than the sender and receiver can read the transferred files.

### End-to-end encryption

All file data is encrypted with **AES-256-GCM** before it leaves the sender's device. The encryption keys are derived using **ECDH (P-256)** key exchange combined with **HKDF-SHA256**, so even the signaling server cannot decrypt the data. The key derivation uses:

- An ECDH shared secret (computed from ephemeral key pairs generated per session)
- A random 256-bit session secret (embedded in the share link fragment, never sent to the server)
- A session-specific salt and info string

This produces separate sender and receiver encryption keys plus a 6-digit verification code that both parties can compare to confirm no man-in-the-middle attack occurred.

### Authenticated handshake

Before file transfer begins, both sides exchange **HMAC-SHA256** authenticated handshake messages. The HMAC is computed over each party's public key, their role, and the session ID, keyed with the shared secret. This prevents an attacker from injecting their own public key into the handshake.

### Integrity verification

Every file in the transfer manifest includes a **SHA-256 hash** computed by the sender. After receiving all chunks, the receiver independently computes the hash of the reassembled file and compares it to the manifest. If any byte was corrupted or tampered with, the transfer fails and the user is notified.

### Replay protection

A monotonic counter is embedded in every encrypted frame. The counter is included in the AES-GCM nonce and authenticated as Additional Authenticated Data (AAD), so replayed or reordered frames are rejected by decryption itself. A secondary counter manager provides defense-in-depth by tracking seen counters and rejecting duplicates.

### Frame format

Each encrypted frame has the structure:

```
[type: 1 byte][fileIndex: 4 bytes][chunkIndex: 4 bytes][counter: 8 bytes][ciphertext + 16-byte GCM tag]
```

The 17-byte header is used as AAD, binding the frame metadata to the ciphertext cryptographically.

### What the server sees

| Component | What it knows |
|---|---|
| **Firebase (signaling)** | Session ID, WebRTC offer/answer, ICE candidates, user accounts. It never sees file contents, encryption keys, or the session secret. |
| **TURN relay** (fallback) | Encrypted WebRTC packets. Cannot decrypt them. |
| **No one else** | The session secret is in the URL fragment (`#secret`), which browsers and HTTP servers do not transmit. |

### Additional protections

- **Biometric / PIN lock** — optional app lock using device biometrics (Face ID, fingerprint) via `local_auth`.
- **Foreground service** — transfers continue reliably when the app is in the background (Android).
- **Wakelock** — prevents the device from sleeping mid-transfer.
- **No persistent storage on servers** — sessions expire automatically. No file data ever touches Firebase.

## Features

- Direct peer-to-peer file transfer over WebRTC data channels
- End-to-end AES-256-GCM encryption with ECDH key exchange
- QR code and share link for easy connection
- Send to friends via username with push notifications
- File preview before sending (images display inline, other types show metadata)
- Real-time transfer progress with speed and ETA
- SHA-256 integrity verification on every file
- Transfer history stored locally on device
- Pull-to-refresh for incoming transfer requests
- Deep link and app link support (tapping a share link opens the app directly)
- Light and dark theme
- Biometric app lock
- Background transfer support with foreground service

## Tech Stack

| Layer | Technology |
|---|---|
| Framework | Flutter (Dart) |
| Networking | WebRTC via `flutter_webrtc` |
| Signaling | Cloud Firestore (realtime listeners) |
| Encryption | `pointycastle` (ECDH P-256), `cryptography` (AES-256-GCM, HKDF, HMAC, SHA-256) |
| Auth | Firebase Auth (anonymous + email) |
| Push notifications | Firebase Cloud Messaging |
| Local security | `local_auth` (biometrics), `shared_preferences` |

## Project Structure

```
lib/
  main.dart                  App entry point, theme, FCM + deep link setup
  crypto.dart                ECDH, AES-256-GCM, HKDF, HMAC, SHA-256, frame codec
  transfer.dart              Chunked file sender/receiver with backpressure
  peer.dart                  WebRTC peer connection + data channel management
  signaling.dart             Firestore-based session signaling
  firebase_service.dart      Firebase initialization
  ice_config.dart            STUN/TURN server configuration
  firebase_options.dart      Firebase project config (gitignored)
  screens/
    home_screen.dart         Bottom navigation (Transfer, Friends, History, Settings)
    sender_screen.dart       File picker, share link, QR, sending UI
    receiver_screen.dart     QR scanner, accept/reject, receiving UI
    send_to_friend_screen.dart  Send files to an added friend
    friends_screen.dart      Friend list, search, friend requests
    history_screen.dart      Local transfer history
    settings_screen.dart     Theme, app lock, account settings
    auth_screen.dart         Sign in / sign up
    lock_screen.dart         Biometric unlock
  services/
    user_service.dart        User profiles, friends, transfer requests, notifications
    history_service.dart     Local transfer history persistence
    auth_service.dart        Firebase Auth wrapper
    local_notification_service.dart  Local push notifications
    foreground_service.dart  Android foreground service for background transfers
    app_feedback.dart        Haptic feedback
```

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

## License

This project is proprietary. All rights reserved.
