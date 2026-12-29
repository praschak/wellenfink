"""Exercise the native loopback station and the real Debug menu panel.

Run from macOS with python3 Tools/profile_panel.py. Requires Xcode UI automation.
The isolated app uses a temporary library and a random loopback port.
"""
import subprocess
from pathlib import Path
from tempfile import mkdtemp


def main():
    root = Path(__file__).resolve().parents[1]
    derived = root / ".derived"
    derived.mkdir(exist_ok=True)
    results = Path(mkdtemp(prefix="panel-", dir=derived))
    print("Saving diagnostics to", results, flush=True)
    bundle = results / "test.xcresult"
    marker = derived / "profile-running"
    marker.touch(exist_ok=False)
    try:
        subprocess.run([
            "xcodebuild", "-project", "ApolloLiveRadio.xcodeproj", "-scheme", "ApolloLiveRadio",
            "-configuration", "Debug", "-destination", "platform=macOS,arch=arm64",
            "-derivedDataPath", str(derived), "-disableAutomaticPackageResolution",
            "RADIO_BUNDLE_ID=com.example.ApolloLiveRadio.DesignTests",
            "test", "-resultBundlePath", str(bundle),
            "-only-testing:ApolloLiveRadioUITests/ApolloLiveRadioUITests/testWarmPanel"
        ], cwd=root, check=True)
    finally:
        marker.unlink(missing_ok=True)
    subprocess.run(["xcrun", "xcresulttool", "export", "diagnostics", "--path", str(bundle),
                    "--output-path", str(results / "diagnostics")], check=True)
    print("Search diagnostics for PANEL_TIMING. Exclude the first open.")


if __name__ == "__main__":
    main()
