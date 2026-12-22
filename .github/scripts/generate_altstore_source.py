"""Generate the AltStore Classic source for the IPA built by the release job."""

import json
import plistlib
import sys
import zipfile
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote


def main():
    ipa_path, repository, tag, output_path = sys.argv[1:]
    ipa = Path(ipa_path)
    with zipfile.ZipFile(ipa) as archive:
        info_path = next(
            name for name in archive.namelist()
            if name.startswith("Payload/") and name.endswith(".app/Info.plist")
            and name.count("/") == 2
        )
        info = plistlib.loads(archive.read(info_path))

    privacy = {
        key: value for key, value in info.items()
        if key.endswith("UsageDescription") and isinstance(value, str)
    }
    icon = f"https://raw.githubusercontent.com/{repository}/main/assets/app_icon.png"
    download = f"https://github.com/{repository}/releases/download/{quote(tag)}/{quote(ipa.name)}"
    source = {
        "name": "FileBeam",
        "identifier": "com.filebeam.altstore.source",
        "website": f"https://github.com/{repository}",
        "iconURL": icon,
        "apps": [{
            "name": "FileBeam",
            "bundleIdentifier": info["CFBundleIdentifier"],
            "developerName": "FileBeam",
            "localizedDescription": "Transfer files between devices with FileBeam.",
            "iconURL": icon,
            "category": "utilities",
            "versions": [{
                "version": info["CFBundleShortVersionString"],
                "buildVersion": str(info["CFBundleVersion"]),
                "date": datetime.now(timezone.utc).isoformat(),
                "downloadURL": download,
                "size": ipa.stat().st_size,
                "minOSVersion": info.get("MinimumOSVersion", "15.0"),
            }],
            "appPermissions": {"entitlements": [], "privacy": privacy},
        }],
    }
    Path(output_path).write_text(json.dumps(source, indent=2) + "\n")


if __name__ == "__main__":
    main()
