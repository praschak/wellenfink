# Wellenfink

Native audio restoration for Apple silicon Macs. Listen to a direct radio stream, send restored Ogg FLAC to a player on the local network or convert audio files to FLAC. Wellenfink runs the models on your Mac with Swift, MLX and Metal.

**Development preview · 0.7.0** · macOS 15 or newer · English and German

## Radio

1. Add a station with a name and a direct MP3 or AAC stream URL that you have permission to use. You can add a description and an image. The library starts empty.
2. Choose **Preview** to compare the original and restored signal. This affects local monitoring only.
3. Use **Copy Stream URL** to add the station to a compatible player on your network. Each station has its own persistent URL. Preview and remote listeners share one restoration session per station. The server starts processing when a player connects.
4. Close the main window to leave the server available in the menu bar. Quit Wellenfink to stop it.

Output is 24-bit, 44.1 kHz stereo FLAC in an Ogg container. The models estimate missing detail. They cannot recover the exact original recording. Live playback can pass through original audio when processing misses a deadline.

## Files and models

Drop local audio files on **Files**, choose an installed model and export to FLAC. The optional peak protection applies a single gain across the track and both channels. Files are processed in order.

MPASCNet is included and works offline. In **Settings → Models**, download Apollo if you want the second engine. You can also open **Manage Models…** from a model picker. Downloads are optional. Wellenfink verifies each archive against the compiled catalog before installation. A model in use cannot be removed. If a saved station references an unavailable model it uses MPASCNet until that model is installed. Each active session keeps its original engine.

See [model sources and licenses](MODELS.md) and the [model data release](https://github.com/praschak/wellenfink/releases/tag/models-v1).

## Build from source

Use an Apple silicon Mac with Xcode and the Metal toolchain. Development builds were tested with Xcode 27.3. Xcode resolves the Swift packages pinned in Package.resolved. The application needs no Python environment or external audio service.

~~~sh
git clone https://github.com/praschak/wellenfink.git
cd wellenfink/macOS
./Tools/fetch-models.sh --app
./Tools/release.sh --local
~~~

The final command prints the path to the packaged local build. It is signed ad hoc for development. Alternatively open ApolloLiveRadio.xcodeproj and run the ApolloLiveRadio scheme. Use a separate RADIO_BUNDLE_ID when developing alongside an existing installation to isolate preferences and saved stations.

For tests, fetch both verified archives. The app target still only embeds MPASCNet. Run these commands from the macOS directory.

~~~sh
./Tools/fetch-models.sh --all
xcodebuild -project ApolloLiveRadio.xcodeproj -scheme ApolloLiveRadio \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .derived -onlyUsePackageVersionsFromResolvedFile \
  RADIO_BUNDLE_ID=com.example.ApolloLiveRadio.DesignTests \
  test -only-testing:ApolloLiveRadioTests
~~~

By default the suite skips real LAN hosting and internet downloads. Create .derived/test-lan or .derived/test-model-download to opt in locally and remove each marker afterwards. The latter downloads the full Apollo model. The UI tests use a temporary library. See [development notes](macOS/Docs/Development.md) and [localization](macOS/Docs/Localization.md).

## Network and privacy

The app requests audio directly from the source you enter. Station URLs with their parameters, artwork and descriptions are stored locally. Network playback uses unencrypted HTTP on a private interface. Anyone with the link and network access can play that station. Keep links private, use a trusted LAN and avoid port forwarding.

The default IPv4 hostname includes your local address in DNS lookups to nip.io. Select a private IP address in **Settings → Network** to avoid that lookup. An optional model download sends the request and your IP address to GitHub. Conversion uses temporary files. Diagnostics are off by default and reports are exported manually.

## Licensing

Independent Wellenfink application code is available under the [MIT license](macOS/Resources/ThirdParty/Wellenfink-MIT.txt). The [Apollo adaptation](macOS/Restoration/ApolloModel.swift) and other Apollo-derived material retain [CC BY-SA 4.0](LICENSE). The [MPASCNet implementation](macOS/Restoration/MPASCNet.swift) retains [Apache 2.0](macOS/Resources/ThirdParty/metal-cpp-Apache-2.0.txt). The pretrained weights have separate [model licenses](MODELS.md).

See [NOTICE](NOTICE) and [third-party acknowledgements](macOS/Resources/ThirdParty/Notices.txt). The software license excludes the Wellenfink name and artwork. No endorsement by the model authors is implied.
