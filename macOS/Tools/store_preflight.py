#!/usr/bin/env python3
"""Offline checks of the actual macOS bundle. Never signs, uploads or edits it."""
from argparse import ArgumentParser
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import sys
from urllib.parse import urlsplit


def inspect(app):
    if app.suffix == ".xcarchive":
        products = list((app / "Products/Applications").glob("*.app"))
        if len(products) != 1:
            raise ValueError("Expected one application in the archive")
        app = products[0]
    contents = app / "Contents"
    resources = contents / "Resources"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    identifier = info["CFBundleIdentifier"]
    print(info["CFBundleDisplayName"], info["CFBundleShortVersionString"], info["CFBundleVersion"], identifier)
    errors, pending = [], []

    def check(ok, problem):
        if not ok:
            errors.append(problem)

    def require(ok, problem):
        if not ok:
            pending.append(problem)

    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    signature = subprocess.run(["codesign", "-dv", "--verbose=4", str(app)], check=True,
                               capture_output=True, text=True).stderr
    signed = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)],
                            capture_output=True, check=True)
    entitlements = plistlib.loads(signed.stdout)
    for key in ("app-sandbox", "network.client", "network.server", "files.user-selected.read-write"):
        check(entitlements.get("com.apple.security." + key) is True, "Missing entitlement " + key)
    for key in ("get-task-allow", "cs.disable-library-validation", "cs.allow-unsigned-executable-memory"):
        check(not entitlements.get("com.apple.security." + key), "Unexpected entitlement " + key)
    check(info.get("LSApplicationCategoryType") == "public.app-category.music", "Missing Music category")
    check(info.get("NSLocalNetworkUsageDescription"), "Missing local network usage description")
    check(not (contents / "PlugIns").exists(), "Inspect unexpected plug-ins or test bundles")
    check(not list(resources.rglob("*fixture*")), "Unexpected test resources")
    privacy = plistlib.loads((resources / "PrivacyInfo.xcprivacy").read_bytes())
    check(privacy.get("NSPrivacyTracking") is False and privacy.get("NSPrivacyCollectedDataTypes") == [],
          "Review tracking or data collection changes")
    check(any(api["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryUserDefaults"
              and "CA92.1" in api["NSPrivacyAccessedAPITypeReasons"]
              for api in privacy["NSPrivacyAccessedAPITypes"]), "Review UserDefaults reason")
    check(any(api["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryFileTimestamp"
              and {"C617.1", "3B52.1"}.issubset(api["NSPrivacyAccessedAPITypeReasons"])
              for api in privacy["NSPrivacyAccessedAPITypes"]), "Review file metadata reasons")
    for file in ("AppIcon.icns", "Assets.car", "LICENSE", "NOTICE", "Notices.txt",
                 "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"):
        check((resources / file).is_file() and (resources / file).stat().st_size, "Missing " + file)
    check(not (resources / "apollo.safetensors").exists(), "Optional Apollo weights are embedded")
    for model in ("mpascnet",):
        manifest = json.loads((resources / (model + "-manifest.json")).read_text())
        digest = hashlib.sha256()
        with (resources / (model + ".safetensors")).open("rb") as weights:
            for chunk in iter(lambda: weights.read(1024 * 1024), b""):
                digest.update(chunk)
        check(digest.hexdigest() == manifest["archive_sha256"], "Incorrect model data for " + model)
    for language in ("de", "en"):
        folder = resources / (language + ".lproj")
        for table, key in (("InfoPlist", "NSLocalNetworkUsageDescription"), ("Settings", "Privacy Policy")):
            values = plistlib.loads(subprocess.check_output(
                ["plutil", "-convert", "xml1", "-o", "-", str(folder / (table + ".strings"))]))
            check(values.get(key), "Missing " + language + " translation for " + key)

    require(identifier and not identifier.startswith("com.example."), "Replace the example bundle ID with a registered ID")
    url = urlsplit(info.get("WellenfinkPrivacyPolicyURL", ""))
    require(url.scheme == "https" and url.hostname and not url.username
            and not url.hostname.endswith((".invalid", ".example", ".test", "example.com", "example.org", "example.net")),
            "Set RADIO_PRIVACY_URL to the published HTTPS policy")
    require("Signature=adhoc" not in signature and "TeamIdentifier=not set" not in signature
            and "Authority=Developer ID" not in signature,
            "Use team signing for the Mac App Store archive")
    for message in errors:
        print("FAIL", message)
    for message in pending:
        print("PENDING", message)
    print("Bundle failures:", len(errors), "Store configuration items:", len(pending))
    print("Still required: review data practices and licenses, validate distribution signing and run Apple validation.")
    return 1 if errors else (2 if pending else 0)


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path, help="Path to a Release .app or .xcarchive")
    try:
        sys.exit(inspect(parser.parse_args().bundle.resolve()))
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        sys.exit(f"Cannot inspect bundle: {error}")
