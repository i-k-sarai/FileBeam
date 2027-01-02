#!/usr/bin/env python3
"""Run from the Flutter project root: python3 update_iphone.py"""
import json, os, re, subprocess, sys, tempfile

PBX = "ios/Runner.xcodeproj/project.pbxproj"


def devicectl(*args):
    with tempfile.TemporaryDirectory() as d:
        out = os.path.join(d, "out.json")
        subprocess.run(["xcrun", "devicectl", *args, "--json-output", out],
                       check=True, stdout=subprocess.DEVNULL)
        with open(out) as f:
            return json.load(f)["result"]


def choose(title, labels):
    print("\n" + title)
    for i, label in enumerate(labels, 1):
        print(f"  {i}) {label}")
    while True:
        answer = input("Number: ").strip()
        if answer.isdigit() and 1 <= int(answer) <= len(labels):
            return int(answer) - 1


def main():
    if not os.path.exists(PBX):
        sys.exit("Run this from your Flutter project folder.")

    devices = [d for d in devicectl("list", "devices")["devices"]
               if d.get("hardwareProperties", {}).get("platform") == "iOS"]
    if not devices:
        sys.exit("No iPhone found. Plug it in, unlock it and tap Trust.")
    device = devices[choose("Select your device:",
                            [d["deviceProperties"]["name"] for d in devices])]["identifier"]

    with open(PBX) as f:
        original = f.read()
    ids = [i for i in re.findall(r'PRODUCT_BUNDLE_IDENTIFIER = "?([^";]+)', original)
           if not i.endswith("Tests")]
    if not ids:
        sys.exit("Couldn't find the bundle ID in the Xcode project.")
    base = min(ids, key=len)

    apps = devicectl("device", "info", "apps", "--device", device)["apps"]
    if not apps:
        sys.exit("No developer-installed apps found on this iPhone.")
    same = re.compile(re.escape(base) + r"(\.[A-Z0-9]{10})?$")
    matches = [a for a in apps if same.match(a["bundleIdentifier"])]
    if len(matches) == 1:
        target = matches[0]["bundleIdentifier"]
    else:
        options = matches or apps
        target = options[choose(
            "Which app should be updated? (pick the AltStore one)",
            [f'{a.get("name", "?")}  [{a["bundleIdentifier"]}]' for a in options]
        )]["bundleIdentifier"]
    print(f"\nUpdating {target}")

    pattern = r'(PRODUCT_BUNDLE_IDENTIFIER = "?)' + re.escape(base) + r'(?=[.";])'
    try:
        with open(PBX, "w") as f:
            f.write(re.sub(pattern, lambda m: m.group(1) + target, original))
        subprocess.run(["flutter", "build", "ios", "--release"], check=True)
        subprocess.run(["xcrun", "devicectl", "device", "install", "app",
                        "--device", device, "build/ios/iphoneos/Runner.app"], check=True)
    finally:
        with open(PBX, "w") as f:
            f.write(original)  # leave the project as it was

    print("\nDone. You can unplug the iPhone and open the app.")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError:
        sys.exit("\nA step failed. The error is shown above.")
    except KeyboardInterrupt:
        sys.exit("\nCancelled.")