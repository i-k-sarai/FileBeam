"""Fail a release unless the APK can update the expected Android installation."""
import hashlib
import os
import re
import subprocess
import sys
from pathlib import Path

PACKAGE = "com.p2ptransfer.p2p_file_transfer"


def expected_certificate():
    expected_cert = re.sub(r"[:\s]", "", os.environ.get("ANDROID_SIGNING_CERT_SHA256", "")).lower()
    if not re.fullmatch(r"[a-f0-9]{64}", expected_cert):
        sys.exit("ANDROID_SIGNING_CERT_SHA256 must be the SHA-256 fingerprint of the permanent Android signing certificate.")
    return expected_cert


def verify_keystore():
    expected_cert = expected_certificate()
    try:
        certificate = subprocess.check_output([
            "keytool", "-exportcert",
            "-keystore", os.environ["ANDROID_KEYSTORE_PATH"],
            "-alias", os.environ["ANDROID_KEY_ALIAS"],
            "-storepass:env", "ANDROID_KEYSTORE_PASSWORD",
        ], stderr=subprocess.PIPE)
    except (KeyError, OSError, subprocess.CalledProcessError):
        sys.exit("Unable to read the signing certificate. Check the uploaded keystore, alias and keystore password.")

    actual_cert = hashlib.sha256(certificate).hexdigest()
    if actual_cert != expected_cert:
        sys.exit(f"Keystore certificate mismatch. Expected {expected_cert}; found {actual_cert}.")
    print(f"Keystore certificate matches the Android signing baseline: {actual_cert}.")


def verify_apk(apk, expected_version):
    expected_cert = expected_certificate()

    sdk = Path(os.environ["ANDROID_HOME"]) / "build-tools"
    versions = [path for path in sdk.iterdir()
                if re.fullmatch(r"\d+\.\d+\.\d+", path.name) and (path / "apksigner").is_file()]
    tools = max(versions, key=lambda path: tuple(map(int, path.name.split("."))))
    signed = subprocess.check_output([str(tools / "apksigner"), "verify", "--print-certs", apk], text=True)
    certificates = re.findall(
        r"^Signer (?:#\d+|\(minSdkVersion=[^\r\n]+\)) certificate SHA-256 digest: ([a-fA-F0-9]{64})$",
        signed,
        re.MULTILINE,
    )
    if not certificates:
        sys.exit(f"APK verified, but no signer fingerprint was recognized in Android build-tools {tools.name} output.")
    if [cert.lower() for cert in certificates] != [expected_cert]:
        sys.exit(f"APK certificate mismatch. Expected {expected_cert}; found {', '.join(certificates)}.")

    manifest = subprocess.check_output([str(tools / "aapt"), "dump", "badging", apk], text=True)
    identity = re.search(r"^package: name='([^']+)' versionCode='(\d+)'", manifest, re.MULTILINE)
    if identity is None or identity.groups() != (PACKAGE, expected_version):
        sys.exit("APK package ID or version code differs from the release configuration.")
    print(f"Verified the FileBeam APK package, build {expected_version}, and signing certificate.")


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--keystore"]:
            verify_keystore()
        elif len(sys.argv) == 3:
            verify_apk(*sys.argv[1:])
        else:
            sys.exit("Usage: verify_android_apk.py --keystore | APK EXPECTED_VERSION_CODE")
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError):
        sys.exit("Could not verify the Android APK with Android SDK build tools.")
