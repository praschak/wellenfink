# Development notes

The application lives in the macOS directory. The repository tracks the Xcode project and its generator. After changing source membership, resource phases, language catalogs or build settings, update Tools/generate_xcodeproj.py and run it with Python 3.

## Engines

Each engine implements WindowRestoring for planar stereo Float32 samples at 44.1 kHz. Register a compiled factory, byte count, tensor count and pinned digests in Restoration/ModelCatalog.swift. The worker in Restoration/ModelExecutor.swift prioritizes live audio and keeps one engine resident at a time. Use the same catalog for streaming and export.

Set downloadURL only for an optional asset. Use a versioned HTTPS GitHub release and data-only SafeTensors. Add the model to SHA256SUMS, Tools/fetch-models.sh, the metadata manifests and the offline tests. Update the license files, notices, store checks and UI translations. Before release, review the license and verify numerical output, timing, memory pressure, silent and malformed inputs, and behavior under overlapping live requests. New executable code ships with an application update.

The app stores verified downloads under Application Support/ApolloLiveRadio/Models in the sandbox. Cache filenames include the archive digest. Imported paths and remote executable plug-ins are unsupported.

## Tests

The native tests include numerical reference arrays, synthetic audio, a loopback HTTP server, failure injection and cancellation. The two optional network tests are described in the main README. UI tests use the ApolloLiveRadioUITests target. Real mouse and keyboard events are synthesized during UI tests. Run Tools/profile_panel.py separately to measure the status panel.

Use the ApolloBenchmark scheme for timing and model validation. Run the executable from the repository root. After a Release build of the application and benchmark, the --bundled-model-smoke probe loads MPASCNet from the app and Apollo from the local developer archive. --timeline-smoke and --sharing-smoke exercise synthetic playback and loopback serving. --file-conversion-smoke tests local exports with generated audio. Add --mpascnet to select the included model for conversion.

## Distribution

Tools/release.sh defaults to local packaging. Its explicit --distribute mode is for Developer ID distribution and submits to Apple for notarization. For the Mac App Store use a team-signed Xcode archive with a registered identifier, RADIO_PRODUCT_NAME=Wellenfink and a published HTTPS privacy policy set via RADIO_PRIVACY_URL. Tools/store_preflight.py performs offline checks on a Release app or archive. A local build is expected to report outstanding publisher configuration.
