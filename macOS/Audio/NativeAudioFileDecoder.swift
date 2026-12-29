import AudioToolbox
import Foundation

final class NativeAudioFileDecoder {
    private let file: AudioFileID
    private let converter: AudioConverterRef
    private let inputFormat: AudioStreamBasicDescription
    private let inputChannels: Int
    private let maximumPacketBytes: Int
    // AudioConverter may read the supplied pointer after its input callback
    // returns. Data.withUnsafeBytes has already expired by then (notably inline Data).
    private let packetData = NSMutableData()
    private var validBytes = 0
    private var packetDescriptions: [AudioStreamPacketDescription] = []
    private var packetCount = 0
    private var packetIndex = 0
    private var nextPacket: Int64 = 0
    private var ended = false
    private var inputEnded = false
    private var callbackError: OSStatus = noErr
    private let activeDescription: UnsafeMutablePointer<AudioStreamPacketDescription>

    let totalSourceFrames: Int64
    let sourceSampleRate: Double
    var totalOutputFrames: Int64 {
        Int64(exactly: (Double(totalSourceFrames) * 44_100 / sourceSampleRate).rounded()) ?? Int64.max
    }

    init(url: URL) throws {
        var file: AudioFileID?
        let openStatus = AudioFileOpenURL(url as CFURL, .readPermission, 0, &file)
        guard openStatus == noErr, let file else {
            throw NativeFileError.openFailed(openStatus)
        }
        self.file = file
        var createdConverter: AudioConverterRef?
        do {
            var format = AudioStreamBasicDescription()
            try Self.getProperty(file, kAudioFilePropertyDataFormat, &format)
            guard format.mSampleRate.isFinite, format.mSampleRate > 0,
                  format.mChannelsPerFrame > 0, format.mChannelsPerFrame <= 64,
                  format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 else {
                throw NativeFileError.unsupportedFormat
            }
            inputFormat = format
            inputChannels = Int(format.mChannelsPerFrame)
            sourceSampleRate = format.mSampleRate

            var packetSize = UInt32(format.mBytesPerPacket)
            if (try? Self.getProperty(file, kAudioFilePropertyPacketSizeUpperBound, &packetSize)) == nil {
                packetSize = UInt32(format.mBytesPerPacket)
            }
            if packetSize == 0 {
                _ = try? Self.getProperty(file, kAudioFilePropertyMaximumPacketSize, &packetSize)
            }
            guard packetSize > 0, packetSize <= 1024 * 1024 else {
                throw NativeFileError.unsupportedFormat
            }
            maximumPacketBytes = Int(packetSize)

            var duration = 0.0
            if (try? Self.getProperty(file, kAudioFilePropertyEstimatedDuration, &duration)) != nil,
               duration.isFinite, duration >= 0,
               duration < Double(Int64.max) / max(44100, format.mSampleRate) {
                totalSourceFrames = Int64((duration * format.mSampleRate).rounded())
            } else {
                var packetTotal = UInt64(0)
                try Self.getProperty(file, kAudioFilePropertyAudioDataPacketCount, &packetTotal)
                guard packetTotal > 0, format.mFramesPerPacket > 0,
                      packetTotal <= UInt64(Int64.max) / UInt64(format.mFramesPerPacket) else {
                    throw NativeFileError.unsupportedFormat
                }
                totalSourceFrames = Int64(packetTotal) * Int64(format.mFramesPerPacket)
            }

            var output = AudioStreamBasicDescription(
                mSampleRate: 44_100,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8,
                mFramesPerPacket: 1,
                mBytesPerFrame: 8,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var sourceFormat = inputFormat
            var converter: AudioConverterRef?
            let converterStatus = AudioConverterNew(&sourceFormat, &output, &converter)
            guard converterStatus == noErr, let converter else {
                throw NativeFileError.converterFailed(converterStatus)
            }
            createdConverter = converter
            self.converter = converter
            var cookieSize = UInt32(0)
            if AudioFileGetPropertyInfo(file, kAudioFilePropertyMagicCookieData, &cookieSize, nil) == noErr,
               cookieSize > 0, cookieSize <= 1024 * 1024 {
                var cookie = Data(count: Int(cookieSize))
                let cookieStatus = cookie.withUnsafeMutableBytes { bytes -> OSStatus in
                    guard let address = bytes.baseAddress else { return kAudioFileInvalidFileError }
                    return AudioFileGetProperty(
                        file, kAudioFilePropertyMagicCookieData, &cookieSize, address
                    )
                }
                guard cookieStatus == noErr, Int(cookieSize) == cookie.count else {
                    throw NativeFileError.readFailed(cookieStatus)
                }
                let setStatus = cookie.withUnsafeBytes { bytes -> OSStatus in
                    guard let address = bytes.baseAddress else { return kAudioFileInvalidFileError }
                    return AudioConverterSetProperty(
                        converter, kAudioConverterDecompressionMagicCookie, cookieSize, address
                    )
                }
                guard setStatus == noErr else { throw NativeFileError.converterFailed(setStatus) }
            }
            activeDescription = .allocate(capacity: 1)
            activeDescription.initialize(to: AudioStreamPacketDescription())
        } catch {
            if let createdConverter { AudioConverterDispose(createdConverter) }
            AudioFileClose(file)
            throw error
        }
    }

    deinit {
        AudioConverterDispose(converter)
        activeDescription.deinitialize(count: 1)
        activeDescription.deallocate()
        AudioFileClose(file)
    }

    func read(maximumFrames: Int = 8192) throws -> [Float]? {
        guard !ended else { return nil }
        guard maximumFrames > 0, maximumFrames <= 1_048_576 else {
            throw NativeFileError.conversionFailed
        }
        while true {
            var samples = [Float](repeating: 0, count: maximumFrames * 2)
            var frames = UInt32(maximumFrames)
            var buffers = AudioBufferList()
            buffers.mNumberBuffers = 1
            buffers.mBuffers.mNumberChannels = 2
            buffers.mBuffers.mDataByteSize = UInt32(samples.count * MemoryLayout<Float>.size)
            let status = samples.withUnsafeMutableBufferPointer { output in
                buffers.mBuffers.mData = UnsafeMutableRawPointer(output.baseAddress)
                return AudioConverterFillComplexBuffer(
                    converter, fileConverterInput, Unmanaged.passUnretained(self).toOpaque(),
                    &frames, &buffers, nil
                )
            }
            guard callbackError == noErr else { throw NativeFileError.readFailed(callbackError) }
            guard status == noErr else { throw NativeFileError.converterFailed(status) }
            let byteCount = Int(buffers.mBuffers.mDataByteSize)
            guard byteCount % 8 == 0, byteCount <= samples.count * 4 else {
                throw NativeFileError.conversionFailed
            }
            if byteCount > 0 { return Array(samples.prefix(byteCount / 4)) }
            if inputEnded {
                ended = true
                return nil
            }
        }
    }

    fileprivate func supplyInput(
        packetCount: UnsafeMutablePointer<UInt32>,
        data: UnsafeMutablePointer<AudioBufferList>,
        descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?
    ) -> OSStatus {
        do {
            if packetIndex >= self.packetCount { try readPackets() }
            guard packetIndex < self.packetCount else {
                inputEnded = true
                packetCount.pointee = 0
                data.pointee.mBuffers.mData = nil
                data.pointee.mBuffers.mDataByteSize = 0
                return noErr
            }
            var description = packetDescriptions[packetIndex]
            let offset = Int(description.mStartOffset)
            let cbr = inputFormat.mBytesPerPacket > 0
            let amount = cbr ? min(Int(packetCount.pointee), self.packetCount - packetIndex) : 1
            let count = Int(description.mDataByteSize) * amount
            guard offset >= 0, count > 0, offset <= validBytes - count else {
                throw NativeFileError.conversionFailed
            }
            description.mStartOffset = 0
            activeDescription.pointee = description
            packetIndex += amount
            data.pointee.mNumberBuffers = 1
            data.pointee.mBuffers.mData = packetData.mutableBytes.advanced(by: offset)
            data.pointee.mBuffers.mDataByteSize = UInt32(count)
            data.pointee.mBuffers.mNumberChannels = UInt32(inputChannels)
            packetCount.pointee = UInt32(amount)
            descriptions?.pointee = cbr ? nil : activeDescription
            return noErr
        } catch let error as NativeFileError {
            switch error {
            case .openFailed(let status), .readFailed(let status), .converterFailed(let status):
                callbackError = status
                return status
            default:
                callbackError = kAudioFileInvalidFileError
                return kAudioFileInvalidFileError
            }
        } catch {
            callbackError = kAudioFileInvalidFileError
            return kAudioFileInvalidFileError
        }
    }

    private func readPackets() throws {
        let capacity = min(
            min(inputFormat.mBytesPerPacket > 0 ? 8192 : 64, max(1, 8192 / max(1, Int(inputFormat.mFramesPerPacket)))),
            max(1, (1024 * 1024) / maximumPacketBytes)
        )
        var bytes = UInt32(capacity * maximumPacketBytes)
        var count = UInt32(capacity)
        if packetData.length < Int(bytes) { packetData.length = Int(bytes) }
        if packetDescriptions.count < capacity {
            packetDescriptions = Array(repeating: AudioStreamPacketDescription(), count: capacity)
        }
        let status = packetDescriptions.withUnsafeMutableBufferPointer { descriptions in
            AudioFileReadPacketData(file, false, &bytes, descriptions.baseAddress, nextPacket,
                                    &count, packetData.mutableBytes)
        }
        guard status == noErr || status == kAudioFileEndOfFileError else {
            throw NativeFileError.readFailed(status)
        }
        guard count <= UInt32(capacity), Int(bytes) <= packetData.length else {
            throw NativeFileError.conversionFailed
        }
        packetCount = Int(count)
        packetIndex = 0
        validBytes = Int(bytes)
        guard count > 0 else { return }
        if inputFormat.mBytesPerPacket > 0 {
            let packetBytes = Int(inputFormat.mBytesPerPacket)
            guard Int(bytes) == Int(count) * packetBytes else { throw NativeFileError.conversionFailed }
            for index in 0..<Int(count) {
                packetDescriptions[index] = AudioStreamPacketDescription(
                    mStartOffset: Int64(index * packetBytes),
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(packetBytes)
                )
            }
        } else {
            for description in packetDescriptions.prefix(Int(count)) {
                guard description.mStartOffset >= 0, description.mDataByteSize > 0,
                      description.mStartOffset <= Int64(bytes) - Int64(description.mDataByteSize) else {
                    throw NativeFileError.conversionFailed
                }
            }
        }
        nextPacket += Int64(count)
    }

    private static func getProperty<T>(
        _ file: AudioFileID, _ property: AudioFilePropertyID, _ value: UnsafeMutablePointer<T>
    ) throws {
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioFileGetProperty(file, property, &size, value)
        guard status == noErr, size == MemoryLayout<T>.size else {
            throw NativeFileError.readFailed(status)
        }
    }
}

private func fileConverterInput(
    converter: AudioConverterRef, packetCount: UnsafeMutablePointer<UInt32>,
    data: UnsafeMutablePointer<AudioBufferList>,
    descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    context: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let context else { return -1 }
    return Unmanaged<NativeAudioFileDecoder>.fromOpaque(context).takeUnretainedValue()
        .supplyInput(packetCount: packetCount, data: data, descriptions: descriptions)
}
