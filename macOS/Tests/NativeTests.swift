import AppKit
import SwiftUI
import AudioToolbox
import XCTest
import MLX
@testable import ApolloLiveRadio

final class ModelArchiveTests: XCTestCase {
    private func fixtureURL() -> URL {
        Bundle(for: BundleToken.self).url(
            forResource: "tiny-weights", withExtension: "safetensors"
        )!
    }

    func testLoadsVerifiedTensor() throws {
        let archive = try ModelArchive.load(
            from: fixtureURL(), expectedSourceSHA256: "test-source-digest"
        )
        let values = try archive.float32Values(named: "projection.weight", shape: [2, 2])
        XCTAssertEqual(values, [1.5, -2, 4.25, 0])
        XCTAssertEqual(archive.tensors.count, 1)
    }

    func testRejectsWrongDigest() {
        XCTAssertThrowsError(
            try ModelArchive.load(from: fixtureURL(), expectedSourceSHA256: "wrong")
        )
    }

    func testRejectsWrongShape() throws {
        let archive = try ModelArchive.load(from: fixtureURL())
        XCTAssertThrowsError(try archive.float32Values(named: "projection.weight", shape: [4]))
    }

    func testOfficialArchiveLoadsWhenBundled() throws {
        guard let url = Bundle(for: BundleToken.self).url(
            forResource: "apollo", withExtension: "safetensors"
        ) else {
            throw XCTSkip("Full Apollo archive is not bundled")
        }
        let archive = try ModelArchive.load(
            from: url,
            expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
        )
        XCTAssertEqual(archive.tensors.count, 654)
        let weight = try archive.float32Values(
            named: "net.0.band_net.input_norm.weight", shape: [256]
        )
        XCTAssertEqual(weight.count, 256)
    }
}

final class MLXRuntimeTests: XCTestCase {
    func testMetalEvaluation() {
        XCTAssertEqual(MLXRuntime().probe(), 9)
    }
}

final class SpectralTests: XCTestCase {
    func testRoundTripFullLiveWindow() throws {
        let input = (0..<282240).map { index in
            Float(0.4 * sin(Double(index) * 0.017) + 0.2 * cos(Double(index) * 0.071))
        }
        let error = try STFTRoundTrip.validate(input)
        XCTAssertLessThanOrEqual(error, 0.0001)
    }

    func testImpulseRoundTrip() throws {
        var input = [Float](repeating: 0, count: 1764)
        input[441] = 1
        input[882] = -0.5
        let error = try STFTRoundTrip.validate(input)
        XCTAssertLessThanOrEqual(error, 0.0001)
    }
}

final class SpectralInferenceTests: XCTestCase {
    private func fixture() throws -> ModelArchive {
        let url = Bundle(for: BundleToken.self).url(
            forResource: "inference-fixtures", withExtension: "safetensors"
        )!
        return try ModelArchive.load(
            from: url,
            expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
        )
    }

    private func assertClose(_ actual: [Float], _ expected: [Float], tolerance: Float) {
        XCTAssertEqual(actual.count, expected.count)
        let error = zip(actual, expected).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThanOrEqual(error, tolerance, "Maximum absolute error: \(error)")
    }

    func testAnalysisMatchesTorch() throws {
        let archive = try fixture()
        let input = try archive.float32Values(named: "input", shape: [2, 2646])
        let spectrum = try SpectralTransformer().analyze(input, channels: 2)
        XCTAssertEqual(spectrum.timeFrames, 7)
        assertClose(
            spectrum.real,
            try archive.float32Values(named: "spectrum_real", shape: [2, 7, 442]),
            tolerance: 0.0001
        )
        assertClose(
            spectrum.imaginary,
            try archive.float32Values(named: "spectrum_imag", shape: [2, 7, 442]),
            tolerance: 0.0001
        )
    }

    func testSynthesisMatchesTorch() throws {
        let archive = try fixture()
        let spectrum = Spectrum(
            channels: 2, timeFrames: 7, sampleCount: 2646,
            real: try archive.float32Values(named: "estimated_real", shape: [2, 7, 442]),
            imaginary: try archive.float32Values(named: "estimated_imag", shape: [2, 7, 442])
        )
        let output = try SpectralTransformer().synthesize(spectrum)
        assertClose(
            output,
            try archive.float32Values(named: "waveform", shape: [2, 2646]),
            tolerance: 0.00001
        )
    }
}

final class ApolloModelParityTests: XCTestCase {
    private func archive(named name: String) throws -> ModelArchive {
        let url = Bundle(for: BundleToken.self).url(forResource: name, withExtension: "safetensors")!
        return try ModelArchive.load(
            from: url,
            expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
        )
    }

    private func assertParity(_ actual: MLXArray, _ expected: [Float], tolerance: Float, label: String) {
        let values = actual.asArray(Float.self)
        XCTAssertEqual(values.count, expected.count)
        guard values.count == expected.count else { return }
        var maximumError: Float = 0
        var errorEnergy = 0.0
        var referenceEnergy = 0.0
        for (actual, reference) in zip(values, expected) {
            let error = actual - reference
            maximumError = max(maximumError, abs(error))
            errorEnergy += Double(error) * Double(error)
            referenceEnergy += Double(reference) * Double(reference)
        }
        let ser = 10 * log10(referenceEnergy / max(errorEnergy, Double.leastNonzeroMagnitude))
        print("\(label): max_error=\(maximumError), ser_db=\(ser)")
        XCTAssertLessThanOrEqual(maximumError, tolerance, "\(label): maximum absolute error \(maximumError)")
        XCTAssertGreaterThanOrEqual(ser, 40, "\(label): signal-to-error ratio \(ser) dB")
    }

    func testFeatureAndFirstBlockParity() throws {
        let fixture = try archive(named: "inference-fixtures")
        let model = try ApolloModel(archive: archive(named: "apollo"), blockDType: .float32)
        let spectrum = Spectrum(
            channels: 2, timeFrames: 7, sampleCount: 2646,
            real: try fixture.float32Values(named: "spectrum_real", shape: [2, 7, 442]),
            imaginary: try fixture.float32Values(named: "spectrum_imag", shape: [2, 7, 442])
        )
        let analysis = try model.extractFeatures(spectrum)
        XCTAssertEqual(analysis.features.shape, [2, 7, 80, 256])
        assertParity(
            analysis.power,
            try fixture.float32Values(named: "band_power", shape: [2, 7, 80]),
            tolerance: 0.0001, label: "power"
        )
        assertParity(
            analysis.features,
            try fixture.float32Values(named: "features", shape: [2, 7, 80, 256]),
            tolerance: 0.0001, label: "features"
        )
        let features = MLXArray(
            try fixture.float32Values(named: "features", shape: [2, 7, 80, 256]),
            [2, 7, 80, 256]
        )
        assertParity(
            try model.bandStep(features, block: 0),
            try fixture.float32Values(named: "block0_band", shape: [2, 7, 80, 256]),
            tolerance: 0.0002, label: "block0_band"
        )
        let blockOutput = try model.blockStep(features, block: 0)
        XCTAssertEqual(blockOutput.shape, [2, 7, 80, 256])
        assertParity(
            blockOutput,
            try fixture.float32Values(named: "block0", shape: [2, 7, 80, 256]),
            tolerance: 0.0002, label: "block0"
        )
        for index in 1..<6 {
            assertParity(
                try model.blockStep(features, block: index),
                try fixture.float32Values(named: "block\(index)", shape: [2, 7, 80, 256]),
                tolerance: 0.0005, label: "block\(index)"
            )
        }
        let estimated = try model.estimateSpectrum(blockOutput, spectrum: spectrum)
        assertParity(
            MLXArray(estimated.real, [2, 7, 442]),
            try fixture.float32Values(named: "estimated_real", shape: [2, 7, 442]),
            tolerance: 0.0002, label: "estimated_real"
        )
        assertParity(
            MLXArray(estimated.imaginary, [2, 7, 442]),
            try fixture.float32Values(named: "estimated_imag", shape: [2, 7, 442]),
            tolerance: 0.0002, label: "estimated_imag"
        )
        let waveform = try model.restore(
            try fixture.float32Values(named: "input", shape: [2, 2646]),
            channels: 2, blockCount: 1
        )
        assertParity(
            MLXArray(waveform, [2, 2646]),
            try fixture.float32Values(named: "waveform", shape: [2, 2646]),
            tolerance: 0.0001, label: "waveform_block0"
        )
    }

    func testMixedPrecisionFirstBlock() throws {
        let fixture = try archive(named: "inference-fixtures")
        let model = try ApolloModel(archive: archive(named: "apollo"), blockDType: .float16)
        let features = MLXArray(
            try fixture.float32Values(named: "features", shape: [2, 7, 80, 256]),
            [2, 7, 80, 256]
        )
        assertParity(
            try model.blockStep(features, block: 0),
            try fixture.float32Values(named: "mixed_block0", shape: [2, 7, 80, 256]),
            tolerance: 0.001, label: "mixed_block0"
        )
    }
}

final class LiveOverlapTests: XCTestCase {
    func testWindowStarts() {
        XCTAssertEqual(LiveWindowPlan.inputStart(window: 0), 0)
        XCTAssertEqual(LiveWindowPlan.inputStart(window: 1), 194_040)
        XCTAssertEqual(LiveWindowPlan.inputStart(window: 2), 414_540)
        for window in 1...100 {
            XCTAssertEqual(LiveWindowPlan.inputStart(window: window), window * 220_500 - 26_460)
        }
    }

    func testIdentityAcross100Joins() throws {
        let overlap = LiveOverlap(channels: 2)
        var emitted = 0
        for window in 0...100 {
            let start = LiveWindowPlan.inputStart(window: window)
            var input = [Float](repeating: 0, count: 2 * LiveWindowPlan.windowFrames)
            for channel in 0..<2 {
                for index in 0..<LiveWindowPlan.windowFrames {
                    let value = Float((start + index) % 2001 - 1000) * 0.0005
                    input[channel * LiveWindowPlan.windowFrames + index] = channel == 0 ? value : -value
                }
            }
            let ready = try overlap.join(input)
            XCTAssertEqual(ready.count, 2 * LiveWindowPlan.hopFrames)
            for channel in 0..<2 {
                var maximumError: Float = 0
                for index in 0..<LiveWindowPlan.hopFrames {
                    let value = Float((emitted + index) % 2001 - 1000) * 0.0005
                    let expected = channel == 0 ? value : -value
                    let actual = ready[channel * LiveWindowPlan.hopFrames + index]
                    maximumError = max(maximumError, abs(actual - expected))
                }
                XCTAssertLessThanOrEqual(maximumError, 0.000001)
            }
            emitted += LiveWindowPlan.hopFrames
        }
        let tail = overlap.flush()
        XCTAssertEqual(tail.count, 2 * LiveWindowPlan.overlapFrames)
        for channel in 0..<2 {
            var maximumError: Float = 0
            for index in 0..<LiveWindowPlan.overlapFrames {
                let value = Float((emitted + index) % 2001 - 1000) * 0.0005
                let expected = channel == 0 ? value : -value
                maximumError = max(
                    maximumError,
                    abs(tail[channel * LiveWindowPlan.overlapFrames + index] - expected)
                )
            }
            XCTAssertLessThanOrEqual(maximumError, 0.000001)
        }
        XCTAssertTrue(overlap.flush().isEmpty)
    }
}

final class ICYStreamSplitterTests: XCTestCase {
    private func fixture() -> (stream: Data, audio: Data) {
        var stream = Data()
        var audio = Data()
        for block in 0..<4 {
            let bytes = Data((0..<7).map { UInt8(block * 7 + $0) })
            stream.append(bytes)
            audio.append(bytes)
            if block == 1 {
                stream.append(0)
            } else if block == 0 || block == 2 {
                var metadata = Data("StreamTitle='\(block == 0 ? "One" : "Two")';".utf8)
                metadata.append(Data(repeating: 0, count: (16 - metadata.count % 16) % 16))
                stream.append(UInt8(metadata.count / 16))
                stream.append(metadata)
            }
        }
        return (stream, audio)
    }

    func testEveryFragmentBoundary() {
        let fixture = fixture()
        for split in 0...fixture.stream.count {
            let splitter = ICYStreamSplitter(metadataInterval: 7)
            let first = splitter.process(fixture.stream.prefix(split))
            let second = splitter.process(fixture.stream.suffix(from: split))
            XCTAssertEqual(first.audio + second.audio, fixture.audio)
            XCTAssertEqual(first.titles + second.titles, ["One", "Two"])
        }
    }

    func testEveryByteAndEmptyMetadata() {
        let fixture = fixture()
        let splitter = ICYStreamSplitter(metadataInterval: 7)
        var audio = Data()
        var titles: [String] = []
        for byte in fixture.stream {
            let result = splitter.process(Data([byte]))
            audio.append(result.audio)
            titles.append(contentsOf: result.titles)
        }
        XCTAssertEqual(audio, fixture.audio)
        XCTAssertEqual(titles, ["One", "Two"])
    }

    func testNoMetadataAndInvalidUTF8() {
        let plain = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(ICYStreamSplitter(metadataInterval: nil).process(plain).audio, plain)

        var metadata = Data("StreamTitle='".utf8)
        metadata.append(contentsOf: [0xff, 0x0a])
        metadata.append(Data("';".utf8))
        metadata.append(Data(repeating: 0, count: (16 - metadata.count % 16) % 16))
        var stream = Data([1, 2, 3, 4])
        stream.append(UInt8(metadata.count / 16))
        stream.append(metadata)
        stream.append(contentsOf: [5, 6, 7])
        let result = ICYStreamSplitter(metadataInterval: 4).process(stream)
        XCTAssertEqual(result.audio, Data([1, 2, 3, 4, 5, 6, 7]))
        XCTAssertEqual(result.titles.count, 1)
        XCTAssertFalse(result.titles[0].contains("\n"))
        XCTAssertFalse(result.titles[0].isEmpty)
    }
}

final class SourceRingTests: XCTestCase {
    func testPlanarSamplesAcrossMultiFrameWraps() throws {
        for channels in [1, 2, 3, 6] {
            let ring = SourceRing(channels: channels, capacityFrames: 31)
            var end = 0
            for count in [0, 19, 21, 2, 31, 29, 27] {
                let input = (end * channels..<(end + count) * channels).map { Float($0) }
                try ring.write(interleaved: input)
                end += count
                if end == 0 { continue }
                let start = max(0, end - 31)
                var expected = [Float]()
                for channel in 0..<channels {
                    for i in start..<end { expected.append(Float(i * channels + channel)) }
                }
                XCTAssertEqual(try ring.readWindow(start: Int64(start), frameCount: end - start), expected)
                XCTAssertEqual(ring.droppedFrames, Int64(start))
            }
        }
    }

    func testFragmentedWritesAndWraparound() throws {
        let ring = SourceRing(channels: 2, capacityFrames: 16)
        for frame in 0..<20 {
            let value = Float(frame) * 0.01
            try ring.write(interleaved: [value, -value])
        }
        XCTAssertEqual(ring.availableFrames, 16)
        XCTAssertEqual(ring.droppedFrames, 4)
        let output = try ring.readWindow(start: 8, frameCount: 12)!
        for channel in 0..<2 {
            for index in 0..<12 {
                let expected = Float(index + 8) * 0.01
                XCTAssertEqual(
                    output[channel * 12 + index], channel == 0 ? expected : -expected
                )
            }
        }
        XCTAssertThrowsError(try ring.readWindow(start: 0, frameCount: 1)) { error in
            XCTAssertEqual(error as? SourceRingError, .overrun)
        }
        XCTAssertThrowsError(try ring.write(interleaved: [1, 2, 3]))
    }

    func testConsumedHistoryIsReleasedWithoutDrops() throws {
        let ring = SourceRing(channels: 2, capacityFrames: 16)
        for frame in 0..<16 {
            try ring.write(interleaved: [Float(frame), -Float(frame)])
        }
        XCTAssertNotNil(try ring.readWindow(start: 0, frameCount: 8))
        ring.discard(before: 8)
        XCTAssertEqual(ring.availableFrames, 8)
        XCTAssertEqual(ring.droppedFrames, 0)
        for frame in 16..<24 {
            try ring.write(interleaved: [Float(frame), -Float(frame)])
        }
        XCTAssertEqual(ring.droppedFrames, 0)
        let output = try ring.readWindow(start: 8, frameCount: 16)!
        XCTAssertEqual(output[0], 8)
        XCTAssertEqual(output[16], -8)
        XCTAssertThrowsError(try ring.readWindow(start: 0, frameCount: 1))
    }
}

final class NativeStreamDecoderTests: XCTestCase {
    func testMP3AndAACDecodeAcrossFragmentSizes() throws {
        for name in ["stream-fixture.mp3", "stream-fixture.aac"] {
            let url = Bundle(for: BundleToken.self).url(forResource: name, withExtension: nil)!
            let data = try Data(contentsOf: url)
            for chunkSize in [1, 7, 4096] {
                var samples: [Float] = []
                let hint = name.hasSuffix(".mp3") ? kAudioFileMP3Type : kAudioFileAAC_ADTSType
                let decoder = try NativeStreamDecoder(fileTypeHint: hint) { samples.append(contentsOf: $0) }
                for offset in stride(from: 0, to: data.count, by: chunkSize) {
                    try decoder.append(data.subdata(in: offset..<min(offset + chunkSize, data.count)))
                }
                try decoder.finish()
                XCTAssertEqual(samples.count % 2, 0, name)
                XCTAssertGreaterThan(samples.count / 2, 15_000, "\(name), chunk \(chunkSize)")
                XCTAssertTrue(samples.allSatisfy(\.isFinite), name)
                let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
                XCTAssertGreaterThan(energy, 1.0, name)
                XCTAssertNotEqual(samples[0], samples[1], name)
                decoder.close()
            }
        }
    }
}

final class NativeHTTPStreamTests: XCTestCase {
    func testFragmentedResponseAndICYHeaders() throws {
        let fixture = Data((0..<513).map { UInt8($0 % 251) })
        FixtureURLProtocolState.shared.configure(data: fixture, metadataInterval: "16")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let connection = NativeHTTPConnection(
            url: URL(string: "http://fixture.invalid/live.mp3")!, configuration: configuration
        )
        connection.start()
        var received = Data()
        while let data = try connection.read() { received.append(data) }
        XCTAssertEqual(received, fixture)
        XCTAssertEqual(connection.response?.metadataInterval, 16)
        XCTAssertEqual(connection.response?.stationName, "Fixture")
        XCTAssertEqual(connection.response?.fileTypeHint, kAudioFileMP3Type)
        XCTAssertTrue(FixtureURLProtocolState.shared.requestedICY())
        connection.close()
    }

    func testInvalidMetadataIntervalFails() {
        FixtureURLProtocolState.shared.configure(data: Data([1, 2, 3]), metadataInterval: "invalid")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let connection = NativeHTTPConnection(
            url: URL(string: "http://fixture.invalid/live.mp3")!, configuration: configuration
        )
        connection.start()
        XCTAssertThrowsError(try connection.read())
        connection.close()
    }
}

final class TimelineHarnessTests: XCTestCase {
    func testIdentityTimelineAndMetadata() throws {
        try TimelineHarness.runIdentity()
    }

    func testLateWorkerFallsBackAndRecovers() throws {
        try TimelineHarness.runDeadlineRecovery()
    }

    func testPreviewFadeAndNetworkStereoAcrossChunkBoundaries() throws {
        for channels in [1, 2, 3] {
            let timeline = PlaybackTimeline(channels: channels)
            var position = 0
            for frames in [51, 130, 199] {
                var planes = [Float]()
                for channel in 0..<channels {
                    for frame in position..<(position + frames) {
                        planes.append(Float(channel * 512 + frame))
                    }
                }
                try timeline.publish(restored: planes, original: planes.map { -$0 },
                                     start: Int64(position), metadata: nil)
                position += frames
            }
            let warmup = try XCTUnwrap(timeline.read(maximumFrames: 12, mode: .original))
            XCTAssertEqual(warmup.samples[channels], -1)
            var preview = [Float]()
            for size in [34, 103, 231] {
                let read = try XCTUnwrap(timeline.read(maximumFrames: size, mode: .restored))
                preview.append(contentsOf: read.samples)
            }
            let remote = try XCTUnwrap(timeline.readShared(start: 12, maximumFrames: 368))
            XCTAssertEqual(remote.samples.count, 368 * channels)
            XCTAssertEqual(preview.count, remote.samples.count)
            for i in 0..<368 {
                let fade = min(Float(i + 1) / 256, 1)
                for channel in 0..<channels {
                    let sample = Float(channel * 512 + 12 + i)
                    XCTAssertEqual(preview[i * channels + channel], -sample * (1 - fade) + sample * fade)
                    XCTAssertEqual(remote.samples[i * channels + channel], sample)
                }
            }
        }
    }

    func testMonitoringSwitch() throws {
        try TimelineHarness.runMonitoringSwitch()
    }

    func testStreamDecoding() throws {
        XCTAssertGreaterThan(try TimelineHarness.runStreamDecoding(), 15_000)
    }

    func testStoppedSessionDoesNotReconnect() throws {
        try TimelineHarness.runStoppedReconnect()
    }
}

final class OggFLACTests: XCTestCase {
    func testStartupKeepsAnInferenceReserveAndBoundsTheWait() {
        let start = DispatchTime.now()
        var cold = StreamPriming()
        XCTAssertEqual(cold.begin(available: 0, now: start), 0)
        XCTAssertEqual(cold.begin(available: 220_500, now: start + .seconds(7)), 0)
        XCTAssertFalse(cold.started)
        XCTAssertEqual(cold.begin(available: 441_000, now: start + .seconds(8)), 88_200)
        XCTAssertTrue(cold.started)
        XCTAssertEqual(cold.begin(available: 661_500, now: start + .seconds(12)), 0)
        var slow = StreamPriming()
        XCTAssertEqual(slow.begin(available: 220_500, now: start), 0)
        XCTAssertEqual(slow.begin(available: 220_500, now: start + .seconds(4)), 88_200)
        var warm = StreamPriming()
        XCTAssertEqual(warm.begin(available: 661_500, now: start), 220_500)
    }

    func testFixedBlocksAndContinuousGranules() throws {
        let stream = OggFLACStream()
        let frames = OggFLACStream.framesPerPage
        XCTAssertEqual(frames, 4410)
        XCTAssertEqual(Array(stream.headers[45..<49]), [0x11, 0x3a, 0x11, 0x3a])
        XCTAssertEqual(FlacEncoder().blockSize, 4096)
        let pcm = Data(count: frames * 6)
        XCTAssertThrowsError(try stream.append(pcm: pcm + Data(count: 6), frameCount: frames + 1))
        for index in 0..<4 {
            let page = try stream.append(pcm: pcm, frameCount: frames)
            XCTAssertEqual(page[18], UInt8(index + 2))
            let granule = page[6..<14].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            XCTAssertEqual(granule, UInt64((index + 1) * frames))
            let packet = 27 + Int(page[26])
            XCTAssertEqual(Array(page[packet..<(packet + 7)]),
                           [0xff, 0xf8, 0x79, 0x1c, UInt8(index), 0x11, 0x39])
            XCTAssertEqual(page.count - packet, 8 + pcm.count + 2 + 2)
        }
        _ = try stream.append(pcm: Data(count: 314 * 6), frameCount: 314)
        XCTAssertThrowsError(try stream.append(pcm: pcm, frameCount: frames))
    }

    func testStationPictureAndDescriptionPackets() throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let art = try XCTUnwrap(StationInfo.jpeg(png))
        XCTAssertNil(StationInfo.jpeg(Data([0])))
        let stream = OggFLACStream(stationName: "Station", info: StationInfo(summary: "Radio", artwork: art))
        let bytes = stream.headers
        XCTAssertEqual(bytes[36], 2)
        XCTAssertNotNil(bytes.range(of: Data("DESCRIPTION=Radio".utf8)))
        XCTAssertNotNil(bytes.range(of: Data("COMMENT=Radio".utf8)))
        XCTAssertNotNil(bytes.range(of: Data("METADATA_BLOCK_PICTURE=".utf8)))
        var offset = 0
        var packets = [Data]()
        for _ in 0..<3 {
            let count = Int(bytes[offset + 26])
            let payload = offset + 27 + count
            let length = bytes[(offset + 27)..<payload].reduce(0) { $0 + Int($1) }
            packets.append(bytes.subdata(in: payload..<(payload + length)))
            offset = payload + length
        }
        XCTAssertEqual(offset, bytes.count)
        XCTAssertEqual(packets[1].first, 4)
        XCTAssertEqual(packets[2].first, 0x86)
        XCTAssertEqual(packets[2].suffix(art.count), art)
        let next = try stream.append(pcm: Data(count: 6), frameCount: 1)
        XCTAssertEqual(next[18], 3)
    }

    func testBOSPageAndExactLacingMultiples() throws {
        let stream = OggFLACStream(serial: 0x12345678)
        let headers = stream.headers
        let segmentCount = Int(headers[26])
        let packetBytes = headers[27..<(27 + segmentCount)].reduce(0) { $0 + Int($1) }
        XCTAssertEqual(27 + segmentCount + packetBytes, 79)
        XCTAssertEqual(headers[41] & 0x80, 0)
        XCTAssertEqual(headers.prefix(4), Data("OggS".utf8))
        XCTAssertEqual(headers[5] & 2, 2)
        XCTAssertEqual(headers[79..<83], Data("OggS".utf8))
        XCTAssertEqual(OggFLACStream.lacing(for: 254), [254])
        XCTAssertEqual(OggFLACStream.lacing(for: 255), [255, 0])
        XCTAssertEqual(OggFLACStream.lacing(for: 256), [255, 1])
        XCTAssertEqual(OggFLACStream.lacing(for: 510), [255, 255, 0])
        let audio = try stream.append(pcm: Data(count: 6), frameCount: 1)
        XCTAssertEqual(audio.prefix(4), Data("OggS".utf8))
        XCTAssertEqual(audio[6] & 2, 0)
    }
}

final class FlacTests: XCTestCase {
    func testNative24BitPacketOutput() throws {
        var pcm = Data()
        for index in 0..<8820 {
            let value = (index % 257 - 128) * 64 + (index % 11)
            var sample = Int32(value)
            withUnsafeBytes(of: &sample) { raw in
                pcm.append(contentsOf: raw.prefix(3))
            }
        }
        let encoded = try FlacEncoder().encode(pcm: pcm, frameCount: 4410)
        XCTAssertEqual(encoded.pcmFrameCount, 4410)
        XCTAssertGreaterThan(encoded.packetData.count, 100)
        XCTAssertFalse(encoded.packets.isEmpty)
        XCTAssertEqual(encoded.magicCookie.count, 38)
        XCTAssertTrue(encoded.nativeFLACData.starts(with: Data("fLaC".utf8)))
        XCTAssertTrue(encoded.packetData.starts(with: Data([0xff, 0xf9])))
    }
}

@MainActor
final class LanguageTests: XCTestCase {
    func testSystemLanguageFallbackAndPreference() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = AppLanguage(defaults: prefs)
        XCTAssertEqual(language.selection, AppLanguage.system)
        XCTAssertTrue(language.languages.contains("en"))
        XCTAssertTrue(language.languages.contains("de"))
        for (system, expected) in [("de-AT", "de"), ("de-CH", "de"), ("en-GB", "en"), ("fr-FR", "en")] {
            XCTAssertEqual(AppLanguage.resolve("system", systemLanguage: system, available: ["de","en"]), expected)
        }
        XCTAssertEqual(AppLanguage.resolve("system", systemLanguage: nil, available: ["de","en"]), "en")
        language.select("de")
        let reopened = AppLanguage(defaults: prefs)
        XCTAssertEqual(reopened.code, "de")
        XCTAssertEqual(reopened.text("Queue", table: "Files"), "Warteschlange")
        XCTAssertEqual(reopened.text("Settings", table: "Common"), "Einstellungen")
        XCTAssertEqual(reopened.text("Save as %@", table: "Files", arguments: ["100% Mix.flac"]), "Sichern als 100% Mix.flac")
        XCTAssertEqual(reopened.text("A missing translation", table: "Radio"), "A missing translation")
        reopened.select("en")
        XCTAssertEqual(reopened.text("Queue", table: "Files"), "Queue")
        reopened.select(AppLanguage.system)
        XCTAssertNil(prefs.string(forKey: AppLanguage.preferenceKey))
    }

    func testGermanStreamNamesAndMenuRoundTrip() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = AppLanguage(defaults: prefs)
        language.select("de")
        XCTAssertEqual(language.text("1 listener", table: "Radio"), "1 Stream")
        let count = language.text("%@ listeners", table: "Radio", arguments: ["2"])
        XCTAssertEqual(language.text("Streaming · %@", table: "Radio", arguments: [count]), "2 Streams")
        XCTAssertEqual(language.text("Disconnect Listeners…", table: "Radio"), "Streams trennen …")
        let german = MainMenuLocalizer.replacements(for: "de")
        let english = MainMenuLocalizer.replacements(for: "en")
        XCTAssertEqual(german["File"], "Ablage")
        XCTAssertEqual(german["Settings…"], "Einstellungen …")
        XCTAssertEqual(german["About " + Product.name], "Über „" + Product.name + "“")
        for (source, title) in german where source != title {
            XCTAssertEqual(english[title], source)
        }
    }

    func testCatalogsHaveMatchingSubstitutions() throws {
        for name in ["Common", "Files", "Settings", "Radio", "Errors", "InfoPlist", "Menus"] {
            func strings(_ code: String) throws -> [String:String] {
                let url = try XCTUnwrap(Bundle.main.resourceURL?.appendingPathComponent(code + ".lproj/" + name + ".strings"))
                return try PropertyListDecoder().decode([String:String].self, from: Data(contentsOf: url))
            }
            let en = try strings("en")
            let de = try strings("de")
            XCTAssertEqual(Set(en.keys), Set(de.keys))
            for (key, value) in en {
                let translation = try XCTUnwrap(de[key])
                XCTAssertFalse(translation.isEmpty)
                XCTAssertEqual(value.components(separatedBy: "%@").count, translation.components(separatedBy: "%@").count, key)
            }
        }
    }
}

@MainActor
final class FileQueueTests: XCTestCase {
    private func waitForQueue(_ files: FileQueue) async throws {
        for _ in 0..<1200 {
            if !files.isRunning { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("File queue did not finish")
        throw CancellationError()
    }

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: BundleToken.self).url(forResource: "stream-fixture." + name, withExtension: nil))
    }

    func testBatchModelCollisionsAndRetry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StationStore(storageURL: folder.appendingPathComponent("stations.json"),
                                 preferences: nil, loopbackOnly: true)
        defer { store.stopAll() }
        let files = store.files
        let original = store.selectedModel.id
        let mp3 = try fixture("mp3")
        let aac = try fixture("aac")
        let bad = folder.appendingPathComponent("broken.mp3")
        try Data("invalid".utf8).write(to: bad)
        let existing = folder.appendingPathComponent("stream-fixture-mpascnet.flac")
        try Data("keep".utf8).write(to: existing)
        XCTAssertFalse(files.add([folder, folder.appendingPathComponent("notes.txt")]))
        XCTAssertTrue(files.add([mp3, bad, aac, mp3]))
        XCTAssertEqual(files.entries.map(\.source), [mp3, bad, aac])
        files.selectModel("mpascnet")
        files.headroom = true
        XCTAssertEqual(store.fileModel.id, "mpascnet")
        XCTAssertEqual(store.selectedModel.id, original)
        files.start(at: folder, model: store.fileModel)
        files.selectModel("apollo")
        files.clear()
        XCTAssertFalse(files.add([mp3]))
        XCTAssertEqual(store.fileModel.id, "mpascnet")
        try await waitForQueue(files)
        XCTAssertEqual(files.entries.map(\.state.phase), [.succeeded, .failed, .succeeded],
                       files.entries.compactMap { $0.state.failure?.localizedDescription }.joined(separator: ", "))
        let outputs = files.entries.compactMap(\.state.output)
        XCTAssertEqual(outputs.map(\.lastPathComponent), ["stream-fixture-mpascnet 2.flac", "stream-fixture-mpascnet 3.flac"])
        XCTAssertEqual(try outputs.map { try NativeFileReader(url: $0).totalSourceFrames }, [24192, 23552])
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        try Data(contentsOf: mp3).write(to: bad)
        files.start(at: folder, model: store.fileModel)
        try await waitForQueue(files)
        XCTAssertTrue(files.complete)
        XCTAssertEqual(files.entries.compactMap(\.state.output).filter { $0 != folder.appendingPathComponent("broken-mpascnet.flac") }, outputs)
    }

    func testCancelStopsQueueAndProtectsSingleDestination() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executor = ApolloLiveRadio.ModelExecutor(factory: { StationIdentityEngine() })
        let files = FileQueue(executor: executor, log: SupportLog(directory: folder, defaults: nil))
        XCTAssertTrue(files.add([try fixture("mp3"), try fixture("aac")]))
        files.start(at: folder, model: ApolloLiveRadio.ModelCatalog.apollo)
        files.cancel()
        try await waitForQueue(files)
        XCTAssertEqual(files.entries.map(\.state.phase), [.cancelled, .idle])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        files.remove(try XCTUnwrap(files.entries.last))
        let existing = folder.appendingPathComponent("original.flac")
        try Data("keep".utf8).write(to: existing)
        files.start(at: existing, model: ApolloLiveRadio.ModelCatalog.apollo)
        try await waitForQueue(files)
        XCTAssertEqual(files.entries.first?.state.phase, .failed)
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        let output = folder.appendingPathComponent("custom.flac")
        files.start(at: output, model: ApolloLiveRadio.ModelCatalog.apollo)
        try await waitForQueue(files)
        XCTAssertEqual(files.entries.first?.state.output, output)
        XCTAssertTrue(files.add([try fixture("aac")]))
        XCTAssertEqual(files.entries.map(\.state.phase), [.idle])
    }
}

final class NativeFileTests: XCTestCase {
    func testLinkedHeadroomProtectsLatePeaksAndLeavesQuietGainFixed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.wav")
        for (name, peak, gain) in [("quiet", Float(0.5), Float(0.7079458)), ("loud", 2.5, 0.9885531 / 2.5)] {
            let output = folder.appendingPathComponent(name + ".flac")
            let writer = try NativeFLACFileWriter(source: source, destination: output, metadata: nil, protectPeaks: true)
            let first = [Float](repeating: 0.25, count: 160_000)
            let last: [Float] = [-peak, 0.125, peak, -0.25]
            try writer.append(first)
            try writer.append(last)
            try writer.finish()
            XCTAssertEqual(writer.clippedSamples, 0)
            XCTAssertEqual(writer.appliedGain, gain, accuracy: 0.000001)
            let samples = try readAll(output)
            XCTAssertEqual(samples.count, first.count + last.count)
            XCTAssertEqual(samples[0], 0.25 * gain, accuracy: 0.000001)
            for (value, original) in zip(samples.suffix(4), last) {
                XCTAssertEqual(value, original * gain, accuracy: 0.000001)
            }
            XCTAssertTrue(samples.allSatisfy { abs($0) < 1 })
        }
        let cancelled = folder.appendingPathComponent("cancelled.flac")
        let writer = try NativeFLACFileWriter(source: source, destination: cancelled, metadata: nil, protectPeaks: true)
        try writer.append([Float](repeating: 2, count: 160_000))
        var cancel = false
        XCTAssertThrowsError(try writer.finish(shouldCancel: { cancel }, encodingProgress: { _ in cancel = true })) {
            XCTAssertTrue($0 is CancellationError)
        }
        writer.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelled.path))
    }

    func testMP3AndAACFileDecoding() throws {
        for (name, expectedFrames) in [("stream-fixture.mp3", 24_192), ("stream-fixture.aac", 23_552)] {
            let url = Bundle(for: BundleToken.self).url(forResource: name, withExtension: nil)!
            let samples = try readAll(url)
            XCTAssertEqual(samples.count, expectedFrames * 2, name)
            XCTAssertTrue(samples.allSatisfy(\.isFinite), name)
            XCTAssertGreaterThan(samples.reduce(0.0) { $0 + Double($1) * Double($1) }, 1, name)
        }
    }

    func testFLACFileRoundTripMetadataAndCollisions() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApolloFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        let destination = directory.appendingPathComponent("restored.flac")
        try Data("RIFF".utf8).write(to: source)
        let samples: [Float] = (0..<18_000).map { index in
            if index == 0 { return -1 }
            if index == 1 { return 1 }
            return sin(Float(index) * 0.013) * 0.25
        }
        let metadata = FLACMetadata(
            title: "Native Title", artist: "Native Artist", album: "Native Album", track: "7"
        )
        let writer = try NativeFLACFileWriter(source: source, destination: destination, metadata: metadata)
        try writer.append(Array(samples.prefix(2)))
        try writer.append(Array(samples[2..<8192]))
        try writer.append(Array(samples[8192...]))
        try writer.finish()
        let restored = try readAll(destination)
        XCTAssertEqual(restored.count, samples.count)
        let reader = try NativeFileReader(url: destination)
        XCTAssertEqual(reader.totalSourceFrames, 9_000)
        let quantized = PCM24Encoder.encode(interleaved: samples).data
        for index in samples.indices {
            var value = Int32(quantized[index * 3])
                | (Int32(quantized[index * 3 + 1]) << 8)
                | (Int32(quantized[index * 3 + 2]) << 16)
            if value & 0x800000 != 0 { value -= 0x1000000 }
            XCTAssertEqual(Double(restored[index]), Double(value) / 8_388_608, accuracy: 0.000000001)
        }
        let restoredMetadata = NativeFileReader.metadata(for: destination)
        XCTAssertEqual(restoredMetadata.title, "Native Title")
        XCTAssertEqual(restoredMetadata.artist, "Native Artist")
        XCTAssertEqual(restoredMetadata.album, "Native Album")
        XCTAssertEqual(restoredMetadata.track, "7")
        XCTAssertThrowsError(try NativeFLACFileWriter(source: source, destination: source, metadata: nil))
        XCTAssertThrowsError(try NativeFLACFileWriter(source: source, destination: destination, metadata: nil))
    }

    func testMalformedInputFailsWithoutCreatingOutput() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApolloMalformedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("invalid.wav")
        try Data([0, 1, 2, 3]).write(to: source)
        XCTAssertThrowsError(try NativeFileReader(url: source))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("invalid-restored.flac").path
        ))
    }

    private func readAll(_ url: URL) throws -> [Float] {
        let reader = try NativeFileReader(url: url)
        var output: [Float] = []
        while let samples = try reader.read() { output.append(contentsOf: samples) }
        return output
    }
}

private final class BundleToken {}

final class RestorationReleaseTests: XCTestCase {
    func testCatalogAndPinnedArchiveBytes() throws {
        XCTAssertEqual(ModelCatalog.resolve("unknown").id, "mpascnet")
        XCTAssertEqual(Set(ModelCatalog.all.map(\.id)).count, ModelCatalog.all.count)
        let bundle = Bundle(for: BundleToken.self)
        for spec in ModelCatalog.all {
            XCTAssertEqual(try spec.archive(in: bundle).tensors.count, spec.tensorCount)
        }
        let fixture = try XCTUnwrap(bundle.url(forResource: "tiny-weights", withExtension: "safetensors"))
        XCTAssertThrowsError(try ModelArchive.load(from: fixture, expectedSourceSHA256: "test-source-digest",
                                                   expectedArchiveSHA256: String(repeating: "0", count: 64)))
    }

    func testMalformedArchiveBoundsDoNotTrap() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 255, count: 16).write(to: file)
        XCTAssertThrowsError(try ModelArchive.load(from: file))
        for shape in [[Int.max, 2], [-1], [0], [2]] {
            let header = try JSONSerialization.data(withJSONObject:
                ["x": ["dtype": "F32", "shape": shape, "data_offsets": [0, 4]]])
            var count = UInt64(header.count).littleEndian
            var data = withUnsafeBytes(of: &count) { Data($0) }
            data.append(header)
            data.append(Data(count: 4))
            try data.write(to: file)
            XCTAssertThrowsError(try ModelArchive.load(from: file))
        }
    }

    func testMPASCNetStereoReferenceAndSilence() throws {
        let bundle = Bundle(for: BundleToken.self)
        let model = try ModelCatalog.mpascnet.load(in: bundle)
        XCTAssertEqual(try model.restoreWindow([0, 0]), [0, 0])
        XCTAssertThrowsError(try model.restoreWindow([.nan, 1]))
        for (name, threshold) in [("mpascnet-reference", 27.0), ("mpascnet-double-fft", 55.0)] {
            let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "bin"))
            let data = try Data(contentsOf: url)
            let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let frames = values.count / 4
            let input = Array(values.prefix(frames * 2))
            let predicted = try model.restoreWindow(input)
            XCTAssertEqual(predicted.count, input.count)
            XCTAssertTrue(predicted.allSatisfy(\.isFinite))
            XCTAssertNotEqual(predicted, input)
            for channel in 0..<2 {
                let offset = frames * channel
                var energy = 0.0, residual = 0.0
                for i in offset..<(offset + frames) {
                    let reference = Double(values[i + 2 * frames])
                    let error = reference - Double(predicted[i])
                    energy += reference * reference
                    residual += error * error
                }
                let ser = 10 * log10(energy / residual)
                print("\(name), channel \(channel) SER \(ser) dB")
                XCTAssertGreaterThan(ser, threshold)
            }
        }
    }

    func testLivePriorityAndLazyModelSwitch() {
        let probe = SchedulerProbe()
        let executor = ModelExecutor(loader: { spec in
            probe.record(spec.id)
            return probe
        })
        let done = expectation(description: "All requests complete")
        done.expectedFulfillmentCount = 4
        func submit(_ value: Float, _ priority: ModelPriority, _ spec: RestorationModel) {
            executor.run([value, value], priority: priority, model: spec) { result in
                if case .failure(let error) = result { XCTFail(error.localizedDescription) }
                done.fulfill()
            }
        }
        submit(1, .offline, ModelCatalog.apollo)
        XCTAssertEqual(probe.started.wait(timeout: .now() + 3), .success)
        submit(2, .offline, ModelCatalog.apollo)
        submit(3, .live, ModelCatalog.mpascnet)
        submit(4, .live, ModelCatalog.mpascnet)
        probe.resume.signal()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(probe.events, ["apollo", "1", "mpascnet", "3", "4", "apollo", "2"])
    }

    func testInvalidSamplesNeverReachPlayback() {
        let executor = ModelExecutor(factory: { BrokenEngine() })
        let done = expectation(description: "Invalid data rejected")
        done.expectedFulfillmentCount = 4
        for input: [Float] in [[], [1], [.infinity, 1], [0, 1]] {
            executor.run(input) { result in
                if case .success = result { XCTFail("Accepted invalid audio") }
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 3)
    }

    func testBlockedModelContinuesOriginalTimeline() throws {
        let probe = SchedulerProbe()
        defer { probe.resume.signal() }
        let source = SourceRing()
        let output = PlaybackTimeline()
        try source.write(interleaved: [Float](repeating: 1, count: 476_280 * 2))
        let twoWindows = expectation(description: "Two consecutive bypass windows")
        let coordinator = RestorationCoordinator(source: source, output: output,
            modelExecutor: ModelExecutor(factory: { probe }), metadata: MetadataTimeline(),
            timeout: .milliseconds(100)) { state in
                if state.status == .usingOriginal && state.bypassedFrames == 441_000 { twoWindows.fulfill() }
            }
        coordinator.start()
        defer { coordinator.stop() }
        wait(for: [twoWindows], timeout: 4)
        XCTAssertEqual(output.publishedFrames, 441_000)
        XCTAssertEqual(probe.events, ["1"])
    }

    func testNetworkHistorySurvivesLocalConsumptionAndExpires() throws {
        let timeline = PlaybackTimeline(capacityFrames: 4)
        for index in 0..<3 {
            let audio = [Float](repeating: Float(index), count: 4)
            try timeline.publish(restored: audio, original: audio, start: Int64(index * 2), metadata: nil)
            XCTAssertEqual(timeline.read(maximumFrames: 2, mode: .restored)?.samples, audio)
            XCTAssertEqual(try timeline.readShared(start: Int64(index * 2), maximumFrames: 2)?.samples, audio)
        }
        XCTAssertEqual(timeline.droppedFrames, 0)
        XCTAssertThrowsError(try timeline.availableSharedFrames(from: 0))
        XCTAssertThrowsError(try timeline.readShared(start: 0, maximumFrames: 2))
        timeline.finish()
        XCTAssertThrowsError(try timeline.availableSharedFrames(from: 6))
        XCTAssertThrowsError(try timeline.readShared(start: 6, maximumFrames: 2))
    }

    func testLosslessFLACAndFinalPacketAcrossRepeatedReads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for frames in [1, 4097, 8193] {
            let samples = (0..<(frames * 2)).map { i in
                Float((i * 1_048_583) % 16_777_216 - 8_388_608) / 8_388_608
            }
            let output = dir.appendingPathComponent("\(frames).flac")
            let writer = try NativeFLACFileWriter(source: dir.appendingPathComponent("in.wav"),
                                                  destination: output, metadata: nil)
            try writer.append(samples)
            try writer.finish()
            let reader = try NativeFileReader(url: output)
            var decoded: [Float] = []
            while let pcm = try reader.read(maximumFrames: 257) { decoded += pcm }
            XCTAssertEqual(decoded.count, samples.count)
            XCTAssertTrue(decoded.elementsEqual(samples), "24-bit PCM changed at \(frames) frames")
        }
    }

    func testPCM24ExactIntegerRoundTrip() {
        let numbers: [Int32] = [-8388608, 8388607, -7654321, 1234567, -1, 1, 0, 4095]
        let packet = PCM24Encoder.encode(interleaved: numbers.map { Float($0) / 8388608 })
        let expected = numbers.flatMap { sample in
            (0..<3).map { UInt8(truncatingIfNeeded: sample >> (8 * $0)) }
        }
        XCTAssertEqual(packet.data, Data(expected))
        XCTAssertEqual(packet.clippedSamples, 0)
        XCTAssertEqual(PCM24Encoder.encode(interleaved: [.nan, -.infinity, 1.2, 0]).clippedSamples, 3)
    }

    @MainActor
    func testStationPersistenceAndSelection() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        let store = StationStore(storageURL: file, preferences: prefs, loopbackOnly: true)
        defer { store.stopAll() }
        store.selectModel("mpascnet")
        XCTAssertThrowsError(try store.addStation(name: "Test", source: "https://user:password@example.invalid"))
        try store.addStation(name: "Test", source: "https://a.invalid")
        let original = try XCTUnwrap(store.stations.first)
        try store.saveStation(original, name: "Renamed", source: "https://b.invalid")
        let saved = StationStore(storageURL: file, preferences: prefs, loopbackOnly: true)
        defer { saved.stopAll() }
        XCTAssertEqual(saved.selectedModel.id, "mpascnet")
        XCTAssertEqual(saved.stations.first?.id, original.id)
        XCTAssertEqual(saved.stations.first?.name, "Renamed")
        saved.radioState.phase = .buffering
        saved.selectModel("apollo")
        defer { saved.stopAll() }
        XCTAssertEqual(saved.selectedModel.id, "mpascnet")
        try Data([0xff]).write(to: file)
        let broken = StationStore(storageURL: file, preferences: prefs, loopbackOnly: true)
        XCTAssertNotNil(broken.libraryError)
        XCTAssertThrowsError(try broken.addStation(name: "Test", source: "https://c.invalid"))
        XCTAssertTrue(broken.stations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data([0xff]))
    }
}

private final class SchedulerProbe: WindowRestoring, @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var log: [String] = []
    var events: [String] { lock.withLock { log } }
    func record(_ entry: String) { lock.withLock { log.append(entry) } }

    func restoreWindow(_ input: [Float]) throws -> [Float] {
        record(String(Int(input[0])))
        if input[0] == 1 {
            started.signal()
            _ = resume.wait(timeout: .now() + 6)
        }
        return input
    }
}

private struct BrokenEngine: WindowRestoring {
    func restoreWindow(_ input: [Float]) throws -> [Float] { [.nan, .infinity] }
}

@MainActor
final class StationSharingTests: XCTestCase {
    private func waitFor(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<300 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(description)")
        throw CancellationError()
    }

    func testLegacyStationMigrationAndLinkLifetime() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        let legacy = #"[{"name":"Old","url":"https://a.invalid","id":"DB7FCF77-D4BD-485C-A5EC-82B7B71A8A22","isFavorite":true}]"#
        try Data(legacy.utf8).write(to: file)
        let store = StationStore(storageURL: file, preferences: prefs, loopbackOnly: true)
        defer { store.stopAll() }
        let station = try XCTUnwrap(store.stations.first)
        XCTAssertNotNil(station.shareToken)
        XCTAssertEqual(store.sharingHost, .nip)
        XCTAssertTrue(store.sharingState.enabled)
        try await waitFor("first server") { store.sharingURL(for: station) != nil }
        let route = try XCTUnwrap(store.stations.first?.route)
        store.setModel("mpascnet", for: station)
        try store.saveStation(station, name: "Renamed", source: "https://b.invalid")
        try store.addStation(name: "Second", source: "https://c.invalid")
        let second = try XCTUnwrap(store.stations.last)
        XCTAssertNotEqual(route.streamPath, second.route?.streamPath)
        XCTAssertEqual(store.model(for: second).id, "mpascnet")
        store.sharingHost = .bonjour
        store.stopAll()

        let reopened = StationStore(storageURL: file, preferences: prefs, loopbackOnly: true)
        defer { reopened.stopAll() }
        try await waitFor("automatic station restore") { reopened.sharingURL(for: station) != nil }
        XCTAssertTrue(reopened.sharingState.enabled)
        XCTAssertEqual(reopened.sharingHost, .bonjour)
        let saved = try XCTUnwrap(reopened.stations.first)
        XCTAssertEqual(saved.name, "Renamed")
        XCTAssertEqual(reopened.model(for: saved).id, "mpascnet")
        XCTAssertEqual(saved.route?.streamPath, route.streamPath)
        let otherURL = try XCTUnwrap(reopened.sharingURL(for: second))
        reopened.resetSharingURL(for: station)
        XCTAssertNotEqual(reopened.stations.first?.shareToken, route.token)
        XCTAssertEqual(otherURL, reopened.sharingURL(for: second))
        reopened.remove(saved)
        XCTAssertNil(reopened.sharingURL(for: saved))
        reopened.remove(second)
        XCTAssertFalse(reopened.sharingState.enabled)
        XCTAssertEqual(reopened.monitor.face.phase, .empty)
        XCTAssertNil(reopened.sharingURL(for: second))
    }

    func testRemoteOnlyRestorationReusesCaptureAndStopsWhenIdle() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let mp3 = try Data(contentsOf: XCTUnwrap(Bundle(for: BundleToken.self).url(forResource: "stream-fixture.mp3", withExtension: nil)))
        var input = Data()
        for _ in 0..<16 { input.append(mp3) }
        FixtureURLProtocolState.shared.configure(data: input, metadataInterval: "1000000", holdOpen: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureURLProtocol.self]
        // Model parity has its own tests. Keep this lifecycle check independent
        // of cold Metal compilation and machine-specific inference times.
        let executor = ApolloLiveRadio.ModelExecutor(loader: { spec in
            XCTAssertEqual(spec.id, "mpascnet")
            return StationIdentityEngine()
        })
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true,
                                 sourceConfiguration: config, modelExecutor: executor)
        store.setDiagnosticLogging(true)
        defer {
            store.stopAll()
            try? FileManager.default.removeItem(at: file.appendingPathExtension("diagnostics"))
        }
        try store.addStation(name: "Fixture", source: "https://fixture.invalid/test.mp3")
        let station = try XCTUnwrap(store.stations.first)
        store.setModel("mpascnet", for: station)
        try await waitFor("loopback server") { store.sharingURL(for: station) != nil }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let face = store.monitor.face
        let playlist = try XCTUnwrap(face.playlist)
        XCTAssertTrue(StreamClipboard.copy(playlist, to: clipboard))
        XCTAssertTrue(playlist.hasSuffix("/station.m3u"))
        XCTAssertEqual(clipboard.string(forType: .string), playlist)
        XCTAssertFalse(StreamClipboard.copy(station.url.absoluteString, to: clipboard))
        XCTAssertEqual(clipboard.string(forType: .string), playlist)
        XCTAssertTrue(StreamClipboard.copy(try XCTUnwrap(face.endpoint), to: clipboard))
        let url = try XCTUnwrap(URL(string: XCTUnwrap(clipboard.string(forType: .string))))
        XCTAssertEqual(url.absoluteString, store.sharingURL(for: station))
        let clientConfig = URLSessionConfiguration.ephemeral
        clientConfig.connectionProxyDictionary = [:]
        clientConfig.timeoutIntervalForRequest = 12
        let client = URLSession(configuration: clientConfig)
        defer { client.invalidateAndCancel() }
        var probe = URLRequest(url: url)
        probe.httpMethod = "HEAD"
        let (_, probeResponse) = try await client.data(for: probe)
        XCTAssertEqual((probeResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 0)
        XCTAssertTrue(url.path.hasSuffix("/stream.flac"))
        let alias = url.deletingLastPathComponent().appendingPathComponent("stream.ogg")
        var old = URLRequest(url: alias)
        old.httpMethod = "HEAD"
        let (_, aliasResponse) = try await client.data(for: old)
        XCTAssertEqual((aliasResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 0)
        let (playlistBody, _) = try await client.data(from: XCTUnwrap(URL(string: playlist)))
        XCTAssertTrue(String(decoding: playlistBody, as: UTF8.self).contains(url.absoluteString))
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 0)
        let (first, _) = try await client.bytes(from: url)
        let (second, _) = try await client.bytes(from: alias)
        var audio = Data()
        for try await byte in first.prefix(1024) { audio.append(byte) }
        XCTAssertEqual(audio.prefix(4), Data("OggS".utf8))
        XCTAssertEqual(audio.count, 1024)
        XCTAssertEqual(store.sharingState.listenerCounts[station.id], 2)
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 1)
        XCTAssertNil(store.playingStationID)
        XCTAssertEqual(store.remoteStates[station.id]?.localMonitoring, false)
        XCTAssertGreaterThan(store.remoteStates[station.id]?.restoredFrames ?? 0, 0)
        XCTAssertFalse(store.canEditModel(station.id))
        store.volume = 0
        store.togglePlayback(station)
        try await waitFor("preview joined") { store.radioState.localMonitoring }
        XCTAssertEqual(store.audibleStations.map(\.id), [station.id])
        XCTAssertEqual(store.sharingState.connections.count, 2)
        store.stopPlayback()
        XCTAssertNil(store.previewStation)
        XCTAssertEqual(store.sharingState.listeners, 2)
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 1)
        first.task.cancel()
        try await waitFor("one active listener") { store.sharingState.listeners == 1 }
        second.task.cancel()
        try await waitFor("idle cleanup") { store.sharingState.listeners == 0 && store.remoteStates.isEmpty }
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 1)
        store.setDiagnosticLogging(false)
        let report = try await store.supportLog.report()
        XCTAssertTrue(report.contains("model=mpascnet"))
        XCTAssertTrue(report.contains("listeners=2"))
        XCTAssertTrue(report.contains("preview=true"))
        XCTAssertTrue(report.contains("stream=1 ended"))
        XCTAssertFalse(report.contains("fixture.invalid"))
        let token = try XCTUnwrap(station.shareToken)
        XCTAssertFalse(report.contains(token.uuidString.lowercased()))
    }

    // This test briefly advertises an unguessable fixture route on the private network.
    // Ordinary test runs use loopback. Opt in from the repository's macOS directory.
    func testAutomaticLANHosting() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        try XCTSkipUnless(FileManager.default.fileExists(atPath: root.appendingPathComponent(".derived/test-lan").path),
                          "Requires a private network and an explicit LAN test run")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: file)
            prefs.removePersistentDomain(forName: suite)
        }
        prefs.set(Int.random(in: 49152...65535), forKey: "stationPort")
        prefs.set(SharingHost.address.rawValue, forKey: "sharingHost")
        prefs.set(false, forKey: "shareOnLAN")
        prefs.set(false, forKey: "stationSharingEnabled")
        let store = StationStore(storageURL: file, preferences: prefs)
        defer { store.stopAll() }
        try store.addStation(name: "LAN fixture", source: "https://fixture.invalid/one")
        try await waitFor("LAN interface") { store.monitor.face.endpoint != nil || store.sharingState.error != nil }
        XCTAssertNil(store.sharingState.error)
        let address = try XCTUnwrap(store.sharingState.address)
        XCTAssertFalse(["127.0.0.1", "::1", "0.0.0.0", "::"].contains(address))
        let endpoint = try XCTUnwrap(store.monitor.face.endpoint)
        let url = try XCTUnwrap(URL(string: endpoint))
        XCTAssertEqual(url.port, Int(store.streamPort))
        XCTAssertTrue(url.path.hasSuffix("/stream.flac"))
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sharingState.listeners, 0)
        XCTAssertTrue(store.remoteStates.isEmpty)
        store.remove(try XCTUnwrap(store.currentStation))
        XCTAssertFalse(store.sharingState.enabled)
    }

    func testStopAndApplyModelsAndPort() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        FixtureURLProtocolState.shared.configure(data: Data(), metadataInterval: "0", holdOpen: true)
        let source = URLSessionConfiguration.ephemeral
        source.protocolClasses = [FixtureURLProtocol.self]
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true, sourceConfiguration: source)
        defer { store.stopAll() }
        store.models.simulateInstalled(ApolloLiveRadio.ModelCatalog.apollo)
        store.selectModel("apollo")
        try store.addStation(name: "One", source: "https://fixture.invalid/one")
        try store.addStation(name: "Two", source: "https://fixture.invalid/two")
        let first = store.stations[0], second = store.stations[1]
        store.setModel("mpascnet", for: second)
        try await waitFor("server ready") { store.sharingURL(for: first) != nil }
        let one = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: first))))
        let two = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: second))))
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (a, _) = try await client.bytes(from: one)
        let (b, _) = try await client.bytes(from: two)
        defer { a.task.cancel(); b.task.cancel() }
        XCTAssertEqual(store.impact(of: .defaultModel("mpascnet")).listeners, 1)
        store.selectModel("mpascnet")
        XCTAssertEqual(store.selectedModel.id, "apollo")
        store.selectModel("mpascnet", disconnect: true)
        try await waitFor("only the station override remains") { store.sharingState.listenerCounts == [second.id: 1] }
        XCTAssertEqual(store.selectedModel.id, "mpascnet")
        XCTAssertEqual(store.sharingURL(for: first), one.absoluteString)
        let (c, _) = try await client.bytes(from: one)
        defer { c.task.cancel() }
        store.setModel("apollo", for: second)
        XCTAssertEqual(store.stations[1].modelID, "mpascnet")
        store.setModel("apollo", for: second, disconnect: true)
        try await waitFor("only first station remains") { store.sharingState.listenerCounts == [first.id: 1] }
        XCTAssertEqual(store.stations[1].modelID, "apollo")
        store.volume = 0
        store.togglePlayback(first)
        try await waitFor("preview joined") { store.radioState.localMonitoring }
        store.disconnectListeners(for: first.id)
        try await waitFor("force disconnect") { store.sharingState.listeners == 0 }
        XCTAssertTrue(store.monitor.face.reconnectPaused || store.reconnectHolds[first.id] != nil)
        XCTAssertEqual(store.previewStation?.id, first.id)
        let (_, retry) = try await client.data(from: one)
        XCTAssertEqual((retry as? HTTPURLResponse)?.statusCode, 503)
        store.allowConnections(for: first.id)
        let (d, _) = try await client.bytes(from: one)
        defer { d.task.cancel() }
        let originalPort = store.streamPort
        let newPort = UInt16.random(in: 49152...65535)
        store.changePort(newPort)
        XCTAssertNil(store.pendingPort)
        XCTAssertEqual(store.streamPort, originalPort)
        store.changePort(newPort, disconnect: true)
        try await waitFor("switch server") { store.pendingPort == nil }
        XCTAssertNil(store.portError)
        XCTAssertEqual(store.sharingState.listeners, 0)
        XCTAssertEqual(store.previewStation?.id, first.id)
        let updated = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: first))))
        XCTAssertEqual(updated.port, Int(newPort))
        XCTAssertEqual(updated.path, one.path)
        var request = URLRequest(url: updated)
        request.httpMethod = "HEAD"
        let (_, response) = try await client.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        store.setModel("apollo", for: first, disconnect: true)
        XCTAssertNil(store.previewStation)
    }

    func testListenerStatusShowsPlayersAndUnknownAddress() {
        let id = UUID()
        func listener(_ player: String?) -> ApolloLiveRadio.StreamListener {
            .init(id: UUID(), stationID: id, address: "192.168.1.4", player: player)
        }
        var face = StreamFace(phase: .streaming, listeners: 1, clients: [listener("Roon")])
        XCTAssertEqual(face.listenerStatus, "Streaming · 1 listener · Roon")
        face.clients += [listener("Sonos"), listener("Roon"), listener(nil)]
        face.listeners = 4
        XCTAssertEqual(face.listenerStatus, "Streaming · 4 listeners · Roon ×2, Sonos, 192.168.1.4")
        face.clients.removeAll()
        face.phase = .ready
        XCTAssertEqual(face.listenerStatus, "Ready · Waiting for a listener")
    }

    func testOccupiedPortPreservesActiveListener() async throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw POSIXError(.EBADF) }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ip in
                Darwin.bind(socket, ip, length) == 0 && Darwin.listen(socket, 1) == 0 &&
                    Darwin.getsockname(socket, ip, &length) == 0
            }
        }
        guard result else { throw POSIXError(.EADDRINUSE) }
        let busy = UInt16(bigEndian: address.sin_port)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        FixtureURLProtocolState.shared.configure(data: Data(), metadataInterval: "0", holdOpen: true)
        let source = URLSessionConfiguration.ephemeral
        source.protocolClasses = [FixtureURLProtocol.self]
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true, sourceConfiguration: source)
        defer { store.stopAll() }
        try store.addStation(name: "Fixture", source: "https://fixture.invalid/live")
        let station = try XCTUnwrap(store.currentStation)
        try await waitFor("server ready") { store.sharingURL(for: station) != nil }
        let url = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: station))))
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (stream, _) = try await client.bytes(from: url)
        defer { stream.task.cancel() }
        let original = store.streamPort
        store.changePort(busy, disconnect: true)
        try await waitFor("port rejected") { store.pendingPort == nil }
        XCTAssertNotNil(store.portError)
        XCTAssertEqual(store.streamPort, original)
        XCTAssertEqual(store.sharingState.listeners, 1)
        XCTAssertEqual(store.sharingURL(for: station), url.absoluteString)
    }

    func testDockVisibleUntilExplicitlyDisabled() {
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertTrue(DockVisibility.preference(in: prefs))
        prefs.set(false, forKey: DockVisibility.key)
        XCTAssertFalse(DockVisibility.preference(in: prefs))
    }

    func testIndependentStationsAndRevocationDuringBuffering() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        FixtureURLProtocolState.shared.configure(data: Data(), metadataInterval: "0", holdOpen: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureURLProtocol.self]
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true, sourceConfiguration: config)
        defer { store.stopAll() }
        try store.addStation(name: "One", source: "https://fixture.invalid/one")
        try store.addStation(name: "Two", source: "https://fixture.invalid/two")
        let first = store.stations[0], second = store.stations[1]
        try await waitFor("server ready") { store.sharingURL(for: first) != nil }
        let one = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: first))))
        let two = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: second))))
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (a, _) = try await client.bytes(from: one)
        let (b, _) = try await client.bytes(from: two)
        try await waitFor("both captures") { FixtureURLProtocolState.shared.requests == 2 }
        XCTAssertEqual(store.sharingState.listenerCounts, [first.id: 1, second.id: 1])
        store.resetSharingURL(for: first)
        try await waitFor("only second listener") { store.sharingState.listenerCounts == [second.id: 1] }
        var probe = URLRequest(url: one)
        probe.httpMethod = "HEAD"
        let (_, response) = try await client.data(for: probe)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        XCTAssertEqual(store.sharingURL(for: second), two.absoluteString)
        b.task.cancel()
        try await waitFor("disconnect before first audio") { store.sharingState.listeners == 0 }
        store.stopAll()
        XCTAssertTrue(store.remoteStates.isEmpty)
        a.task.cancel()
    }

    func testStationMetadataEndToEndAndRemoval() async throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let art = try XCTUnwrap(StationInfo.jpeg(png))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var station = Station(name: "North", url: URL(string: "https://fixture.invalid/one")!)
        station.discovered = .init(summary: "Old", artwork: art)
        station.overrides = .init(summary: "Studio North")
        try JSONEncoder().encode([station]).write(to: file)
        FixtureURLProtocolState.shared.configure(data: Data(), metadataInterval: "0", holdOpen: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureURLProtocol.self]
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true, sourceConfiguration: config)
        defer { store.stopAll() }
        try await waitFor("station") { store.sharingURL(for: station) != nil }
        let url = try XCTUnwrap(URL(string: XCTUnwrap(store.sharingURL(for: station))))
        let image = url.deletingLastPathComponent().appendingPathComponent("artwork.jpg")
        let playlist = url.deletingLastPathComponent().appendingPathComponent("station.m3u")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        XCTAssertTrue(StreamClipboard.copy(image.absoluteString, to: clipboard))
        XCTAssertEqual(clipboard.string(forType: .string), image.absoluteString)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        var probe = URLRequest(url: url)
        probe.httpMethod = "HEAD"
        let (_, head) = try await client.data(for: probe)
        let headers = try XCTUnwrap(head as? HTTPURLResponse)
        XCTAssertEqual(headers.value(forHTTPHeaderField: "icy-description"), "Studio North")
        XCTAssertEqual(headers.value(forHTTPHeaderField: "icy-logo"), image.absoluteString)
        XCTAssertEqual(headers.value(forHTTPHeaderField: "icy-logo-url"), image.absoluteString)
        let (jpeg, _) = try await client.data(from: image)
        XCTAssertEqual(jpeg, art)
        let (m3u, _) = try await client.data(from: playlist)
        XCTAssertTrue(String(decoding: m3u, as: UTF8.self).contains(image.absoluteString))
        XCTAssertTrue(String(decoding: m3u, as: UTF8.self).contains("meta-description=Studio North"))
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 0)
        let (stream, response) = try await client.bytes(from: url)
        defer { stream.task.cancel() }
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "icy-description"), "Studio North")
        let size = ApolloLiveRadio.OggFLACStream(stationName: station.name, info: station.info).headers.count
        var data = Data()
        for try await byte in stream.prefix(size) { data.append(byte) }
        XCTAssertEqual(data.suffix(art.count), art)
        XCTAssertNotNil(data.range(of: Data("DESCRIPTION=Studio North".utf8)))
        XCTAssertNotNil(data.range(of: Data("COMMENT=Studio North".utf8)))
        try store.saveStation(station, name: station.name, source: station.url.absoluteString,
                              overrides: .init(summary: "Updated"))
        let (_, updated) = try await client.data(for: probe)
        XCTAssertNil((updated as? HTTPURLResponse)?.value(forHTTPHeaderField: "icy-logo"))
        XCTAssertEqual((updated as? HTTPURLResponse)?.value(forHTTPHeaderField: "icy-description"), "Updated")
        let (_, removed) = try await client.data(from: image)
        XCTAssertEqual((removed as? HTTPURLResponse)?.statusCode, 404)
        let saved = try XCTUnwrap(JSONDecoder().decode([Station].self, from: Data(contentsOf: file)).first)
        XCTAssertNil(saved.info.artwork)
        XCTAssertEqual(station.shareToken, saved.shareToken)
    }

    func testSavedArtworkAndManualMetadata() throws {
        var station = Station(name: "Sample", url: URL(string: "https://test.invalid")!)
        station.discovered = .init(summary: "Auto", artwork: Data([1,2,3]))
        station.overrides = .init(summary: "My description\r\nX-Extra: value")
        let route = try XCTUnwrap(station.route)
        let headers = route.headers(icy: true, base: "http://localhost")
        XCTAssertTrue(headers.contains("icy-description: My description"))
        XCTAssertTrue(headers.contains("icy-logo-url: http://localhost" + route.artworkPath))
        XCTAssertFalse(headers.contains("\r\nX-Extra:"))
        XCTAssertEqual(route.info.artwork, Data([1,2,3]))
        XCTAssertEqual(try JSONDecoder().decode(Station.self, from: JSONEncoder().encode(station)), station)
        station.overrides = nil
        XCTAssertEqual(station.info.summary, "Auto")
        XCTAssertEqual(StreamListener.playerName("Roon/2.0"), "Roon")
        XCTAssertNil(StreamListener.playerName("unknown client"))
    }

    func testRemoteHistoryAndAddressOptions() throws {
        let timeline = PlaybackTimeline(capacityFrames: 12)
        timeline.setLocalMonitoring(false)
        for index in 0..<8 {
            let samples = Array(repeating: Float(index), count: 8)
            try timeline.publish(restored: samples, original: samples, start: Int64(index * 4), metadata: nil)
        }
        XCTAssertEqual(timeline.availableFrames, 4)
        XCTAssertEqual(timeline.droppedFrames, 0)
        XCTAssertEqual(try timeline.readShared(start: 20, maximumFrames: 1)?.samples, [5, 5])
        timeline.setLocalMonitoring(true)
        XCTAssertEqual(timeline.read(maximumFrames: 1, mode: .original)?.samples, [7, 7])
        let state = ApolloLiveRadio.NativeSharingState(enabled: true, address: "192.168.1.20",
                                                       hostname: "studio.local", port: 8091)
        XCTAssertEqual(state.baseURL(.bonjour), "http://studio.local:8091")
        XCTAssertEqual(state.baseURL(.address), "http://192.168.1.20:8091")
        XCTAssertEqual(state.baseURL(.nip), "http://stream.192.168.1.20.nip.io:8091")
        var local = state
        local.address = "127.0.0.1"
        XCTAssertEqual(local.baseURL(.nip), "http://127.0.0.1:8091")
        local.address = "fd00::1"
        XCTAssertEqual(local.baseURL(.nip), "http://[fd00::1]:8091")
        let route = ApolloLiveRadio.StationRoute(id: UUID(), token: UUID(), name: "Name\r\nX-Header: test")
        XCTAssertFalse(route.headers(icy: false).contains("\r\nX-Header"))
    }
}

private struct StationIdentityEngine: ApolloLiveRadio.WindowRestoring {
    func restoreWindow(_ input: [Float]) throws -> [Float] { input }
}

@MainActor
final class StreamerTests: XCTestCase {
    func testSavedLibraryIgnoresObsoleteControls() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        prefs.set(false, forKey: "stationSharingEnabled")
        prefs.set(false, forKey: "shareOnLAN")
        prefs.set(true, forKey: "useStreamServer")
        prefs.set("example.invalid", forKey: "streamServerHost")
        prefs.set("8090", forKey: "streamServerPort")
        let saved = Station(name: "Studio", url: URL(string: "https://fixture.invalid/stream")!)
        try JSONEncoder().encode([saved]).write(to: file)
        let store = StationStore(storageURL: file, preferences: prefs, loopbackOnly: true)
        defer { store.stopAll() }
        for _ in 0..<100 where store.monitor.face.endpoint == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.monitor.face.phase, .ready)
        XCTAssertEqual(store.monitor.face.name, "Studio")
        XCTAssertTrue(store.monitor.face.endpoint?.hasSuffix(try XCTUnwrap(saved.route).streamPath) == true)
        XCTAssertEqual(store.sharingState.listeners, 0)
        XCTAssertTrue(store.remoteStates.isEmpty)
    }

    func testEmptyLibraryWaitsForFirstStation() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true)
        defer { store.stopAll() }
        XCTAssertFalse(store.sharingState.enabled)
        try store.addStation(name: "One", source: "https://fixture.invalid/a")
        XCTAssertTrue(store.sharingState.enabled)
        store.remove(try XCTUnwrap(store.currentStation))
        XCTAssertFalse(store.sharingState.enabled)
        try store.addStation(name: "Two", source: "https://fixture.invalid/b")
        XCTAssertTrue(store.sharingState.enabled)
        XCTAssertEqual(store.monitor.face.name, "Two")
    }

    func testTitleAndPlaylist() {
        XCTAssertNil(StreamFace(name: "Studio", title: " studio ", phase: .streaming).track)
        XCTAssertEqual(StreamFace(name: "Studio", title: "One — Two – Three", phase: .streaming).track, "One — Two – Three")
        let face = StreamFace(endpoint: "http://studio.local:8091/radio/fixture/stream.flac")
        XCTAssertEqual(face.playlist, "http://studio.local:8091/radio/fixture/station.m3u")
    }

    func testIntervalEvidenceAndBoundaries() {
        let start = Date()
        var tracker = ProductionTracker()
        func observe(_ time: Double, _ output: Double, _ passed: Double, _ listeners: Int = 2, key: String = "a") -> RadioPhase {
            tracker.observe(Production(output: output, restored: output - passed, passed: passed),
                            identity: key, listeners: listeners, at: start.addingTimeInterval(time))
        }
        XCTAssertEqual(observe(0, 90, 20, 0), .ready)
        XCTAssertEqual(observe(1, 90, 20), .preparing)
        XCTAssertEqual(observe(2, 90, 20), .preparing)
        XCTAssertEqual(observe(6, 95, 22), .streaming)
        XCTAssertTrue(tracker.history.warning)
        XCTAssertEqual(tracker.history.passed, 2)
        XCTAssertEqual(observe(7, 95, 22), .streaming)
        XCTAssertTrue(tracker.history.warning)
        XCTAssertEqual(observe(11, 100, 22), .streaming)
        XCTAssertFalse(tracker.history.warning)
        XCTAssertEqual(tracker.history.observed, 10)
        XCTAssertEqual(observe(27, 100, 22), .stalled)
        XCTAssertEqual(observe(28, 0, 0), .preparing)
        XCTAssertTrue(tracker.history.intervals.isEmpty)
        XCTAssertEqual(observe(31, 5, 0), .streaming)
        XCTAssertEqual(observe(55, 30, 0), .preparing)
        XCTAssertEqual(observe(56, 32, 0, key: "b"), .preparing)
        XCTAssertEqual(observe(57, 32, 0, 0), .ready)
        XCTAssertTrue(tracker.history.intervals.isEmpty)
        XCTAssertEqual(tracker.observe(Production(output: 10, restored: 20, passed: 4),
                                       identity: "c", listeners: 1, at: start), .stalled)
        XCTAssertFalse(tracker.history.warning)
    }

    func testRollingHistory() {
        var history = SignalHistory()
        for i in 0..<13 { history.append(seconds: 5, passed: i == 0 ? 3 : 0) }
        XCTAssertEqual(history.observed, 60)
        XCTAssertEqual(history.passed, 0)
    }

    func testThirtyPanelOpensDoNotStartCapture() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        FixtureURLProtocolState.shared.configure(data: Data(), metadataInterval: "0", holdOpen: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureURLProtocol.self]
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true, sourceConfiguration: config)
        defer { store.stopAll() }
        try store.addStation(name: "Studio", source: "https://fixture.invalid/stream.mp3")
        for _ in 0..<100 where store.monitor.face.endpoint == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(store.monitor.face.phase, .ready)
        XCTAssertTrue(store.monitor.face.endpoint?.hasPrefix("http://127.0.0.1:") == true)
        for _ in 1...30 {
            store.monitor.visible("panel", true)
            XCTAssertTrue(store.monitor.face.endpoint?.hasSuffix("/stream.flac") == true)
            store.monitor.visible("panel", false)
        }
        XCTAssertEqual(store.sharingState.listeners, 0)
        XCTAssertTrue(store.remoteStates.isEmpty)
        XCTAssertEqual(FixtureURLProtocolState.shared.requests, 0)
    }
}

@MainActor
final class SupportLogTests: XCTestCase {
    func testOptInPersistencePauseAndClear() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let log = SupportLog(directory: directory, defaults: prefs)
        XCTAssertFalse(log.enabled)
        log.record(.issueMarked)
        let empty = try await log.report()
        XCTAssertEqual(empty, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        log.setEnabled(true)
        log.record(.issueMarked)
        let first = try await log.report()
        XCTAssertTrue(first.contains("issueMarked"))
        let stamp = try XCTUnwrap(first.split(separator: " ").first)
        XCTAssertNoThrow(try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(String(stamp)))
        let export = LogReport(text: first)
        let destination = directory.appendingPathComponent("report.txt")
        try export.file.write(to: destination, options: .atomic, originalContentsURL: nil)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), first)
        let next = SupportLog(directory: directory, defaults: prefs)
        XCTAssertTrue(next.enabled)
        XCTAssertTrue(next.hasLog)
        next.setEnabled(false)
        next.record(.sleep)
        let paused = try await next.report()
        XCTAssertTrue(paused.hasPrefix(first))
        XCTAssertFalse(paused.contains("sleep"))
        let stopped = SupportLog(directory: directory, defaults: prefs)
        XCTAssertFalse(stopped.enabled)
        try await stopped.clear()
        let cleared = try await stopped.report()
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertFalse(stopped.hasLog)
    }

    func testReportIncludesCountersAndCodesWithoutSourceOrClientData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = SupportLog(directory: directory, defaults: nil)
        log.setEnabled(true)
        let secret = "https://SECRET:password@192.168.1.8/token"
        let stationID = UUID()
        var radio = ApolloLiveRadio.NativeRadioState(phase: .sharingOnly, title: secret, sourceFormat: secret,
                                                   sourceDescription: secret, restoredFrames: 100)
        let model = ApolloLiveRadio.ModelCatalog.mpascnet
        for _ in 0..<100 { log.stream(stationID, model: model, state: radio) }
        radio.renderUnderruns = 2
        radio.sourceDroppedFrames = 512
        log.stream(stationID, model: model, state: radio)
        radio.phase = .reconnecting
        radio.error = secret
        radio.captureIssue = .init(ApolloLiveRadio.NativeHTTPError.badStatus(503))
        log.stream(stationID, model: model, state: radio)
        let client = ApolloLiveRadio.StreamListener(id: UUID(), stationID: stationID,
                                                   address: secret, player: secret, title: secret)
        let network = ApolloLiveRadio.NativeSharingState(connections: [client], enabled: true,
                                                      address: secret, hostname: secret, error: secret,
                                                      listenerCounts: [stationID: 1], droppedClients: 2)
        log.sharing(network)
        log.sharing(network)
        log.conversion(.init(phase: .failed, sourceName: secret, output: URL(fileURLWithPath: secret),
                             metadataWarning: secret, failure: NSError(domain: secret, code: 1)), model: model)
        let report = try await log.report()
        XCTAssertEqual(report.split(separator: "\n").count, 5)
        for field in ["model=mpascnet", "underruns=2", "sourceDrops=512", "cause=http(503)",
                      "listeners=1", "droppedClients=2", "conversion=failed"] {
            XCTAssertTrue(report.contains(field), field)
        }
        for value in ["SECRET", "password", "192.168", "token", stationID.uuidString, client.id.uuidString] {
            XCTAssertFalse(report.lowercased().contains(value.lowercased()))
        }
    }

    func testRotationAndQueuedDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = SupportLog(directory: directory, defaults: nil, limit: 180)
        log.setEnabled(true)
        log.record(.sleep)
        for _ in 0..<50 { log.record(.wake) }
        log.record(.issueMarked)
        let report = try await log.report()
        XCTAssertLessThanOrEqual(report.utf8.count, 360)
        XCTAssertFalse(report.contains("sleep"))
        XCTAssertTrue(report.hasSuffix("issueMarked\n"))
        log.record(.sleep)
        try await log.clear()
        let cleared = try await log.report()
        XCTAssertTrue(cleared.isEmpty)
        log.record(.issueMarked)
        let fresh = try await log.report()
        XCTAssertEqual(fresh.split(separator: "\n").count, 1)
    }
}

@MainActor
final class LoginLaunchTests: XCTestCase {
    func testOnlyLoginOpenEventsCountAsLogin() async {
        func event(_ id: AEEventID) -> NSAppleEventDescriptor {
            NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: id,
                                   targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
        }
        XCTAssertFalse(LaunchPolicy.isLoginEvent(nil))
        let open = event(kAEOpenApplication)
        XCTAssertFalse(LaunchPolicy.isLoginEvent(open))
        let login = NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem)
        open.setParam(login, forKeyword: keyAEPropData)
        XCTAssertTrue(LaunchPolicy.isLoginEvent(open))
        let reopen = event(kAEReopenApplication)
        reopen.setParam(login, forKeyword: keyAEPropData)
        XCTAssertFalse(LaunchPolicy.isLoginEvent(reopen))
    }
}

final class CoverTests: XCTestCase {
    @MainActor
    func testFirstFrameOnReturnToRadioAndStationSwitch() throws {
        func solid(_ color: NSColor) throws -> Data {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 384, pixelsHigh: 384,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            color.setFill()
            NSRect(x: 0, y: 0, width: 384, height: 384).fill()
            NSGraphicsContext.restoreGraphicsState()
            return try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        }
        let red = try solid(.red), green = try solid(.green)
        let cache = SleeveCache()
        let first = try XCTUnwrap(cache.artwork(red))
        XCTAssertTrue(first === cache.artwork(red))
        XCTAssertFalse(first === cache.artwork(green))
        XCTAssertNil(cache.artwork(Data([0, 1, 2])))
        // A new renderer observes exactly the initial frame, before any SwiftUI task runs.
        for (id, data, isRed) in [("a", red, true), ("a", red, true), ("b", green, false),
                                  ("a", red, true), ("a", green, false)] {
            let view = StationPrint(seed: id, artwork: data, size: 112)
            let frame = try XCTUnwrap(ImageRenderer(content: view).cgImage)
            let sample = try XCTUnwrap(NSBitmapImageRep(cgImage: frame).colorAt(x: 56, y: 56)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(isRed ? sample.redComponent : sample.greenComponent, 0.9)
            // Device RGB to sRGB conversion adds some green to saturated red.
            XCTAssertLessThan(isRed ? sample.greenComponent : sample.redComponent, 0.20)
            XCTAssertLessThan(sample.blueComponent, 0.1)
        }
    }
}

@MainActor
final class ModelLibraryTests: XCTestCase {
    private let apollo = ApolloLiveRadio.ModelCatalog.apollo
    private let mpascnet = ApolloLiveRadio.ModelCatalog.mpascnet

    func testFreshInstallAndLegacyOverride() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(Bundle.main.url(forResource: "apollo", withExtension: "safetensors"))
        XCTAssertNotNil(Bundle.main.url(forResource: "mpascnet", withExtension: "safetensors"))
        let file = directory.appendingPathComponent("stations.json")
        var station = Station(name: "Saved", url: URL(string: "https://fixture.invalid/test")!)
        station.modelID = "apollo"
        try JSONEncoder().encode([station]).write(to: file)
        let store = StationStore(storageURL: file, preferences: nil, loopbackOnly: true, modelDirectory: directory)
        defer { store.stopAll() }
        XCTAssertEqual(store.model(for: station).id, "mpascnet")
        XCTAssertEqual(store.stations.first?.modelID, "apollo")
        store.selectModel("apollo")
        XCTAssertEqual(store.selectedModel.id, "mpascnet")
        try store.removeModel(mpascnet)
        XCTAssertEqual(store.models.installed.map(\.id), ["mpascnet"])
        try Data([1, 2, 3]).write(to: apollo.file(in: directory))
        XCTAssertEqual(ModelLibrary(directory: directory).status(apollo), .failed)
    }

    func testOfflineReopenAndRemoval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try XCTUnwrap(Bundle(for: BundleToken.self).url(forResource: "apollo", withExtension: "safetensors"))
        try FileManager.default.copyItem(at: source, to: apollo.file(in: directory))
        let store = StationStore(storageURL: directory.appendingPathComponent("stations.json"), preferences: nil,
                                 loopbackOnly: true, modelDirectory: directory)
        defer { store.stopAll() }
        XCTAssertEqual(store.models.status(apollo), .installed)
        store.selectModel("apollo")
        store.files.selectModel("apollo")
        XCTAssertEqual(store.selectedModel.id, "apollo")
        try store.addStation(name: "Fixture", source: "https://fixture.invalid/test")
        store.sharingState.listenerCounts = [try XCTUnwrap(store.stations.first?.id): 1]
        try store.removeModel(apollo)
        XCTAssertEqual(store.models.status(apollo), .installed)
        store.sharingState.listenerCounts = [:]
        try store.removeModel(apollo)
        XCTAssertEqual(store.selectedModel.id, "mpascnet")
        XCTAssertEqual(store.fileModel.id, "mpascnet")
        XCTAssertFalse(FileManager.default.fileExists(atPath: apollo.file(in: directory).path))
    }

    func testPublicDownload() async throws {
        let marker = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".derived/test-model-download")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: marker.path), "Opt in to downloading the published archive")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = ModelLibrary(directory: directory)
        library.download(apollo)
        library.cancel(apollo)
        XCTAssertEqual(library.status(apollo), .available)
        // A damaged installation can be repaired without deleting user data.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: apollo.file(in: directory))
        library.download(apollo)
        for _ in 0..<1800 {
            if library.status(apollo) == .installed || library.status(apollo) == .failed { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(library.status(apollo), .installed)
        XCTAssertEqual(try apollo.verifiedArchive(at: apollo.file(in: directory)).tensors.count, 654)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
        try library.remove(apollo)
        XCTAssertEqual(library.status(apollo), .available)
    }
}
