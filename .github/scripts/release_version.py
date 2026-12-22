"""Resolve and write the next FileBeam release version."""

import re
import subprocess
import sys
from pathlib import Path

PUBSPEC = Path("pubspec.yaml")
VERSION_LINE = re.compile(r"^version:\s*(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?[ \t]*$", re.M)
RELEASE_TAG = re.compile(r"^v(\d+)\.(\d+)\.(\d+)-build\.(\d+)$")


def main():
    command, build = sys.argv[1:]
    if not build.isdigit():
        raise ValueError("Build number must be numeric")

    contents = PUBSPEC.read_text()
    match = VERSION_LINE.search(contents)
    if not match:
        raise ValueError("Could not read the version from pubspec.yaml")

    if command == "resolve":
        versions = [tuple(map(int, match.group(1, 2, 3)))]
        tags = subprocess.check_output(["git", "tag", "--list", "v*-build.*"], text=True)
        for tag in tags.splitlines():
            release = RELEASE_TAG.fullmatch(tag)
            if not release:
                continue
            version = tuple(map(int, release.group(1, 2, 3)))
            if release.group(4) == build:
                # Re-running the same workflow should keep its release version.
                print(".".join(map(str, version)))
                return
            versions.append(version)
        major, minor, _ = max(versions)
        print(f"{major}.{minor + 1}.0")
    else:
        raise ValueError("Unknown command")


def write_version(version, build):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not build.isdigit():
        raise ValueError("Invalid version or build number")
    contents = PUBSPEC.read_text()
    if not VERSION_LINE.search(contents):
        raise ValueError("Could not read the version from pubspec.yaml")
    PUBSPEC.write_text(VERSION_LINE.sub(f"version: {version}+{build}", contents, count=1))


if __name__ == "__main__":
    if sys.argv[1] == "write-version":
        write_version(sys.argv[2], sys.argv[3])
    else:
        main()
