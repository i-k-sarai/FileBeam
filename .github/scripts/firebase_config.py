"""Write validated Firebase config files without logging their contents."""
import base64
import binascii
import json
import os
import plistlib
import sys
from pathlib import Path


def decode(name, path, valid):
    try:
        encoded = "".join(os.environ.get(name, "").split())
        if not encoded:
            raise ValueError
        data = base64.b64decode(encoded, validate=True)
        if not valid(data):
            raise ValueError
    except (ValueError, TypeError, AttributeError, KeyError, binascii.Error, plistlib.InvalidFileException):
        sys.exit(f"::error::{name} must contain the Base64-encoded {path.name}")
    path.write_bytes(data)


def main(platform):
    dart = Path("lib/firebase_options.dart")
    if platform == "test":
        # Unit tests use mocks and need only a compile-time Firebase config.
        dart.write_text("""import 'package:firebase_core/firebase_core.dart';

class DefaultFirebaseOptions {
  static const currentPlatform = FirebaseOptions(
    apiKey: 'test',
    appId: '1:1234567890:android:0123456789',
    messagingSenderId: '1234567890',
    projectId: 'demo-filebeam',
  );
}
""")
        return
    if platform == "android":
        decode("GOOGLE_SERVICES_JSON", Path("android/app/google-services.json"),
               lambda data: any(
                   item["client_info"]["android_client_info"]["package_name"]
                   == "com.p2ptransfer.p2p_file_transfer"
                   for item in json.loads(data).get("client", [])
               ))
    if platform == "ios":
        decode("GOOGLE_SERVICE_INFO_PLIST", Path("ios/Runner/GoogleService-Info.plist"),
               lambda data: all(plistlib.loads(data).get(key)
                                for key in ("BUNDLE_ID", "GOOGLE_APP_ID", "PROJECT_ID")))
    decode("FIREBASE_OPTIONS_DART", dart,
           lambda data: all(token in data.decode()
                            for token in ("DefaultFirebaseOptions", "currentPlatform", "FirebaseOptions")))


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in {"test", "android", "ios"}:
        sys.exit("Usage: firebase_config.py test|android|ios")
    try:
        main(sys.argv[1])
    except (KeyError, OSError):
        sys.exit("::error::Unable to write Firebase config or invalid Firebase configuration structure")
