"""Fail a release unless the APK can update the expected Android installation."""
import os
import re
import subprocess
import sys
from pathlib import Path

PACKAGE = "com.p2ptransfer.p2p_file_transfer"


def main(apk, expected_version):
    expected_cert = re.sub(r"[:\s]", "", os.environ.get("ANDROID_SIGNING_CERT_SHA256", "")).lower()
    if not re.fullmatch(r"[a-f0-9]{64}", expected_cert):
        sys.exit("ANDROID_SIGNING_CERT_SHA256 must be the SHA-256 fingerprint of the permanent Android signing certificate.")

    sdk = Path(os.environ["ANDROID_HOME"]) / "build-tools"
    versions = [path for path in sdk.iterdir()
                if re.fullmatch(r"\d+\.\d+\.\d+", path.name) and (path / "apksigner").is_file()]
    tools = max(versions, key=lambda path: tuple(map(int, path.name.split("."))))
    signed = subprocess.check_output([str(tools / "apksigner"), "verify", "--print-certs", apk], text=True)
    certificates = re.findall(r"Signer #\d+ certificate SHA-256 digest: ([a-fA-F0-9]{64})", signed)
    if [cert.lower() for cert in certificates] != [expected_cert]:
        sys.exit("APK certificate differs from the update baseline. This release cannot be published.")

    manifest = subprocess.check_output([str(tools / "aapt"), "dump", "badging", apk], text=True)
    identity = re.search(r"^package: name='([^']+)' versionCode='(\d+)'", manifest, re.MULTILINE)
    if identity is None or identity.groups() != (PACKAGE, expected_version):
        sys.exit("APK package ID or version code differs from the release configuration.")
    print(f"Verified the FileBeam APK package, build {expected_version}, and signing certificate.")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: verify_android_apk.py APK EXPECTED_VERSION_CODE")
    try:
        main(*sys.argv[1:])
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError):
        sys.exit("Could not verify the Android APK with Android SDK build tools.")
