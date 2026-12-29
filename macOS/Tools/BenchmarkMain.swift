import Darwin
import Foundation
import MLX

@main
struct ApolloBenchmark {
    static func main() {
        do {
            if CommandLine.arguments.contains("--mpascnet-smoke") {
                let folder = URL(fileURLWithPath: "macOS")
                let spec = ModelCatalog.mpascnet
                let archive = try ModelArchive.load(from: folder.appendingPathComponent("Restoration/mpascnet.safetensors"),
                    expectedSourceSHA256: spec.sourceDigest, expectedArchiveSHA256: spec.archiveDigest)
                let model = try spec.makeEngine(archive)
                let path = CommandLine.arguments.dropFirst(2).first.map { URL(fileURLWithPath: $0) }
                    ?? folder.appendingPathComponent("Tests/mpascnet-reference.bin")
                let data = try Data(contentsOf: path)
                let fixture = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let reference = Array(fixture.suffix(fixture.count / 2))
                let input = Array(fixture.prefix(reference.count))
                let out = try model.restoreWindow(input)
                let energy = reference.reduce(0.0) { $0 + Double($1 * $1) }
                let error = zip(reference, out).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) }
                let ser = 10 * log10(energy / error)
                guard ser > 30 else { throw TimelineHarnessError.failed("MPASCNet SER only \(ser) dB") }
                let live = (0..<(LiveWindowPlan.windowFrames * 2)).map { input[$0 % input.count] }
                var times: [Double] = []
                for _ in 0..<3 {
                    let start = Date()
                    let restored = try model.restoreWindow(live)
                    guard restored.count == live.count, restored.allSatisfy(\.isFinite) else {
                        throw OfflineChunkerError.invalidModelOutput
                    }
                    times.append(Date().timeIntervalSince(start))
                }
                try printJSON(["ser_db": ser, "window_seconds": times, "mlx_peak_bytes": Memory.peakMemory,
                               "physical_peak_bytes": try physicalFootprint().lifetimeMaximum])
                return
            }
            if CommandLine.arguments.contains("--sustained-smoke") {
                try printJSON(try SustainedHarness.run())
                return
            }
            if CommandLine.arguments.contains("--full-model") {
                try runFullModel()
                return
            }
            if CommandLine.arguments.contains("--native-session-smoke") {
                var result = try TimelineHarness.runNativeSession()
                result["reconnections"] = try TimelineHarness.runReconnect()
                try TimelineHarness.runStoppedReconnect()
                result["stale_reconnections"] = 0
                try printJSON(Dictionary(uniqueKeysWithValues: result.map { ($0.key, $0.value as Any) }))
                return
            }
            if CommandLine.arguments.contains("--sharing-live") {
                try printJSON(try SharingHarness.runLive())
                return
            }
            if CommandLine.arguments.contains("--sharing-smoke") {
                let result = try SharingHarness.run()
                try printJSON(Dictionary(uniqueKeysWithValues: result.map { ($0.key, $0.value as Any) }))
                return
            }
            if CommandLine.arguments.contains("--file-reader-smoke") {
                guard CommandLine.arguments.count > 2 else { throw BenchmarkError.invalidArguments }
                let reader = try NativeFileReader(url: URL(fileURLWithPath: CommandLine.arguments[2]))
                var frames = 0
                while let samples = try reader.read() { frames += samples.count / 2 }
                try printJSON([
                    "decoded_frames": frames,
                    "source_frames": reader.totalSourceFrames,
                    "source_rate": reader.sourceSampleRate,
                ])
                return
            }
            if CommandLine.arguments.contains("--file-metadata-smoke") {
                guard CommandLine.arguments.count > 2 else { throw BenchmarkError.invalidArguments }
                let result = try FileConversionHarness.runMetadata(
                    source: URL(fileURLWithPath: CommandLine.arguments[2])
                )
                try printJSON(Dictionary(uniqueKeysWithValues: result.map { ($0.key, $0.value as Any) }))
                return
            }
            if CommandLine.arguments.contains("--file-identity-smoke") {
                let result = try FileConversionHarness.runIdentity()
                try FileConversionHarness.writeMetadataProbe()
                try printJSON(Dictionary(uniqueKeysWithValues: result.map { ($0.key, $0.value as Any) }))
                return
            }
            if CommandLine.arguments.contains("--bundled-model-smoke") {
                let result = try FileConversionHarness.runBundledModel()
                try printJSON(Dictionary(uniqueKeysWithValues: result.map { ($0.key, $0.value as Any) }))
                return
            }
            if CommandLine.arguments.contains("--file-conversion-smoke") {
                var result = try FileConversionHarness.runIdentity()
                result.merge(try FileConversionHarness.runRealModel()) { _, new in new }
                try FileConversionHarness.writeMetadataProbe()
                try printJSON(Dictionary(uniqueKeysWithValues: result.map { ($0.key, $0.value as Any) }))
                return
            }
            if CommandLine.arguments.contains("--timeline-smoke") {
                try TimelineHarness.runIdentity()
                try TimelineHarness.runDeadlineRecovery()
                try TimelineHarness.runMonitoringSwitch()
                let streamFrames = try TimelineHarness.runStreamDecoding()
                try printJSON([
                    "identity_timeline": "passed",
                    "deadline_recovery": "passed",
                    "monitoring_switch": "passed",
                    "stream_decoding": "passed",
                    "stream_frames": streamFrames,
                ])
                return
            }
            if CommandLine.arguments.contains("--memory-probe") {
                let memory = try residentMemory()
                let footprint = try physicalFootprint()
                try printJSON([
                    "process_resident_bytes": memory.current,
                    "process_peak_resident_bytes": memory.peak,
                    "process_physical_footprint_bytes": footprint.current,
                    "process_lifetime_max_physical_footprint_bytes": footprint.lifetimeMaximum,
                ])
                return
            }

            let input = (0..<282240).map { index in
                Float(0.4 * sin(Double(index) * 0.017) + 0.2 * cos(Double(index) * 0.071))
            }
            let started = Date()
            let spectralError = try STFTRoundTrip.validate(input)
            let spectralMilliseconds = Date().timeIntervalSince(started) * 1000

            var pcm = Data()
            for index in 0..<8820 {
                let value = (index % 257 - 128) * 64 + (index % 11)
                var sample = Int32(value)
                withUnsafeBytes(of: &sample) { raw in
                    pcm.append(contentsOf: raw.prefix(3))
                }
            }
            let encoded = try FlacEncoder().encode(pcm: pcm, frameCount: 4410)
            let mlxResult = MLXRuntime().probe()
            let result: [String: Any] = [
                "spectral_max_absolute_error": spectralError,
                "spectral_elapsed_ms": spectralMilliseconds,
                "flac_packet_count": encoded.packets.count,
                "flac_packet_bytes": encoded.packetData.count,
                "flac_native_header_valid": encoded.nativeFLACData.starts(with: Data("fLaC".utf8)),
                "mlx_probe_result": mlxResult,
            ]
            try printJSON(result)
        } catch {
            FileHandle.standardError.write(Data("Benchmark failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func runFullModel() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let reference = try ModelArchive.load(
            from: root.appendingPathComponent("macOS/.derived/full-reference.safetensors"),
            expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
        )
        let official = try ModelArchive.load(
            from: root.appendingPathComponent("macOS/Restoration/apollo.safetensors"),
            expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
        )
        let mixed = CommandLine.arguments.contains("--float16")
        let precision = mixed ? "float16" : "float32"
        let loadStarted = Date()
        let model = try ApolloModel(archive: official, blockDType: mixed ? .float16 : .float32)
        let loadMilliseconds = Date().timeIntervalSince(loadStarted) * 1000
        var report: [String: Any] = [
            "model_load_ms": loadMilliseconds,
            "block_precision": precision,
        ]
        if let cacheLimit = try requestedCacheLimit() {
            Memory.cacheLimit = cacheLimit
            report["cache_limit_bytes"] = cacheLimit
        }
        let overlapOnly = CommandLine.arguments.contains("--overlap-only")

        if !overlapOnly {
        var chain = MLXArray(
            try ModelArchive.load(
                from: root.appendingPathComponent("macOS/Tests/inference-fixtures.safetensors"),
                expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
            ).float32Values(named: "features", shape: [2, 7, 80, 256]),
            [2, 7, 80, 256]
        )
        for index in 0..<6 {
            chain = try model.blockStep(chain, block: index)
            chain.eval()
            try record(
                &report, label: "\(precision)_chain_block\(index)",
                actual: chain.asArray(Float.self),
                expected: reference.float32Values(
                    named: mixed ? "mixed_chain_block\(index)" : "chain_block\(index)",
                    shape: [2, 7, 80, 256]
                ),
                channels: 2
            )
        }

        let fullInput = try reference.float32Values(named: "full_input", shape: [2, 282_240])
        Memory.peakMemory = 0
        let coldStarted = Date()
        let coldOutput = try model.restore(fullInput, channels: 2)
        let coldMilliseconds = Date().timeIntervalSince(coldStarted) * 1000
        report["cold_inference_ms"] = coldMilliseconds
        let mlxReference = mixed ? "mixed_output" : "mlx_output"
        try record(
            &report, label: "\(precision)_full_torch", actual: coldOutput,
            expected: reference.float32Values(named: "torch_output", shape: [2, 282_240]), channels: 2
        )
        try record(
            &report, label: "\(precision)_full_mlx", actual: coldOutput,
            expected: reference.float32Values(named: mlxReference, shape: [2, 282_240]), channels: 2
        )

        let iterations = try requestedIterations()
        var warmTimes: [Double] = []
        for index in 0..<iterations {
            let started = Date()
            let output = try model.restore(fullInput, channels: 2)
            warmTimes.append(Date().timeIntervalSince(started) * 1000)
            try record(
                &report, label: "\(precision)_warm_\(index)", actual: output,
                expected: reference.float32Values(named: mlxReference, shape: [2, 282_240]), channels: 2
            )
        }
        report["warm_iterations"] = iterations
        report["warm_inference_ms"] = warmTimes
        report["warm_p50_ms"] = percentile(warmTimes, 0.50)
        report["warm_p95_ms"] = percentile(warmTimes, 0.95)
        report["warm_p99_ms"] = percentile(warmTimes, 0.99)
        report["warm_max_ms"] = warmTimes.max() ?? 0
        }

        let overlapSource = try reference.float32Values(named: "overlap_input", shape: [2, 696_780])
        let overlap = LiveOverlap(channels: 2)
        var chunks: [[Float]] = []
        for window in 0..<3 {
            let start = LiveWindowPlan.inputStart(window: window)
            var input = [Float](repeating: 0, count: 2 * LiveWindowPlan.windowFrames)
            for channel in 0..<2 {
                let sourceStart = channel * 696_780 + start
                input.replaceSubrange(
                    channel * LiveWindowPlan.windowFrames..<(channel + 1) * LiveWindowPlan.windowFrames,
                    with: overlapSource[sourceStart..<(sourceStart + LiveWindowPlan.windowFrames)]
                )
            }
            let output = try model.restore(input, channels: 2)
            try? writeFloats(
                output,
                to: root.appendingPathComponent("macOS/.derived/native-window-\(window).f32")
            )
            chunks.append(try overlap.join(output))
        }
        chunks.append(overlap.flush())
        let joined = try combineChannelPlanarChunks(chunks, channels: 2)
        try? writeFloats(
            joined, to: root.appendingPathComponent("macOS/.derived/native-overlap.f32")
        )
        try record(
            &report, label: "\(precision)_overlap", actual: joined,
            expected: reference.float32Values(
                named: mixed ? "mixed_overlap_output" : "overlap_output",
                shape: [2, 670_320]
            ), channels: 2
        )

        let processMemory = try residentMemory()
        report["process_resident_bytes"] = processMemory.current
        report["process_peak_resident_bytes"] = processMemory.peak
        let footprint = try physicalFootprint()
        report["process_physical_footprint_bytes"] = footprint.current
        report["process_lifetime_max_physical_footprint_bytes"] = footprint.lifetimeMaximum
        report["process_interval_max_physical_footprint_bytes"] = footprint.intervalMaximum
        report["mlx_active_bytes"] = Memory.activeMemory
        report["mlx_cache_bytes"] = Memory.cacheMemory
        report["mlx_peak_bytes"] = Memory.peakMemory
        try printJSON(report)
    }

    private static func combineChannelPlanarChunks(_ chunks: [[Float]], channels: Int) throws -> [Float] {
        var frameCount = 0
        for chunk in chunks {
            guard chunk.count % channels == 0 else { throw BenchmarkError.invalidShape("chunk") }
            frameCount += chunk.count / channels
        }
        var output = [Float](repeating: 0, count: frameCount * channels)
        var frameOffset = 0
        for chunk in chunks {
            let chunkFrames = chunk.count / channels
            for channel in 0..<channels {
                let destination = channel * frameCount + frameOffset
                output.replaceSubrange(
                    destination..<(destination + chunkFrames),
                    with: chunk[(channel * chunkFrames)..<((channel + 1) * chunkFrames)]
                )
            }
            frameOffset += chunkFrames
        }
        return output
    }

    private static func requestedCacheLimit() throws -> Int? {
        guard let flag = CommandLine.arguments.firstIndex(of: "--cache-limit-mib") else { return nil }
        let index = flag + 1
        guard CommandLine.arguments.indices.contains(index), let value = Int(CommandLine.arguments[index]), value >= 0 else {
            throw BenchmarkError.invalidArguments
        }
        let result = value.multipliedReportingOverflow(by: 1024 * 1024)
        guard !result.overflow else { throw BenchmarkError.invalidArguments }
        return result.partialValue
    }

    private static func requestedIterations() throws -> Int {
        guard let flag = CommandLine.arguments.firstIndex(of: "--iterations") else { return 3 }
        let index = flag + 1
        guard CommandLine.arguments.indices.contains(index), let value = Int(CommandLine.arguments[index]), value > 0 else {
            throw BenchmarkError.invalidArguments
        }
        return value
    }

    private static func record(
        _ report: inout [String: Any], label: String,
        actual: [Float], expected: [Float], channels: Int
    ) throws {
        guard actual.count == expected.count, actual.count % channels == 0 else {
            throw BenchmarkError.invalidShape(label)
        }
        let channelSize = actual.count / channels
        var channelSERs: [Double] = []
        for channel in 0..<channels {
            let metrics = measure(
                Array(actual[(channel * channelSize)..<((channel + 1) * channelSize)]),
                expected: Array(expected[(channel * channelSize)..<((channel + 1) * channelSize)])
            )
            channelSERs.append(metrics.ser)
            report["\(label)_channel\(channel)_ser_db"] = jsonValue(metrics.ser)
            report["\(label)_channel\(channel)_correlation"] = jsonValue(metrics.correlation)
            guard metrics.correlation >= 0.999, metrics.ser >= 40 else {
                throw BenchmarkError.parityFailed(label, channel, metrics)
            }
        }
        let metrics = measure(actual, expected: expected)
        report["\(label)_max_error"] = jsonValue(metrics.maximumError)
        report["\(label)_rms_error"] = jsonValue(metrics.rmsError)
        report["\(label)_ser_db"] = jsonValue(metrics.ser)
        report["\(label)_correlation"] = jsonValue(metrics.correlation)
        FileHandle.standardError.write(Data("\(label): max=\(metrics.maximumError), rms=\(metrics.rmsError), ser=\(metrics.ser) dB, channels=\(channelSERs)\n".utf8))
    }

    private static func measure(_ actual: [Float], expected: [Float]) -> ParityMetrics {
        var maximumError = 0.0
        var errorEnergy = 0.0
        var referenceEnergy = 0.0
        var actualEnergy = 0.0
        var crossEnergy = 0.0
        for (value, reference) in zip(actual, expected) {
            let error = Double(value - reference)
            maximumError = max(maximumError, abs(error))
            errorEnergy += error * error
            referenceEnergy += Double(reference) * Double(reference)
            actualEnergy += Double(value) * Double(value)
            crossEnergy += Double(value) * Double(reference)
        }
        let ser = errorEnergy == 0
            ? Double.infinity
            : 10 * log10(referenceEnergy / errorEnergy)
        let correlation = crossEnergy / sqrt(max(actualEnergy * referenceEnergy, Double.leastNonzeroMagnitude))
        return ParityMetrics(
            maximumError: maximumError,
            rmsError: sqrt(errorEnergy / Double(actual.count)),
            ser: ser,
            correlation: correlation
        )
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let index = max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1))
        return sorted[index]
    }

    private static func residentMemory() throws -> (current: UInt64, peak: UInt64) {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw BenchmarkError.memoryUnavailable(status) }
        return (UInt64(info.resident_size), UInt64(info.resident_size_max))
    }

    private static func jsonValue(_ value: Double) -> Any {
        if value.isFinite { return value }
        if value.isNaN { return "NaN" }
        return value.sign == .minus ? "-Infinity" : "Infinity"
    }

    private static func physicalFootprint() throws -> (current: UInt64, lifetimeMaximum: UInt64, intervalMaximum: UInt64) {
        var current: UInt64 = 0
        var lifetimeMaximum: UInt64 = 0
        var intervalMaximum: UInt64 = 0
        let status = apollo_benchmark_physical_footprint(&current, &lifetimeMaximum, &intervalMaximum)
        guard status == 0 else { throw BenchmarkError.memoryUnavailable(status) }
        return (current, lifetimeMaximum, intervalMaximum)
    }

    private static func writeFloats(_ values: [Float], to url: URL) throws {
        try values.withUnsafeBytes { Data($0) }.write(to: url)
    }

    private static func printJSON(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }
}

private struct ParityMetrics {
    let maximumError: Double
    let rmsError: Double
    let ser: Double
    let correlation: Double
}

private enum BenchmarkError: LocalizedError {
    case invalidArguments
    case invalidShape(String)
    case parityFailed(String, Int, ParityMetrics)
    case memoryUnavailable(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            return "Use --iterations with a positive integer."
        case .invalidShape(let label):
            return "Reference shape mismatch at \(label)."
        case .parityFailed(let label, let channel, let metrics):
            return "\(label) channel \(channel) failed parity: SER \(metrics.ser) dB, correlation \(metrics.correlation), max error \(metrics.maximumError)."
        case .memoryUnavailable(let status):
            return "Unable to read process memory, status \(status)."
        }
    }
}
