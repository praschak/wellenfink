import AudioToolbox
import Foundation

private struct CompressedPacket {
    let data: NSData
    let description: AudioStreamPacketDescription
}

final class NativeStreamDecoder {
    private var stream: AudioFileStreamID?
    private var converter: AudioConverterRef?
    private var inputFormat = AudioStreamBasicDescription()
    private var packets: [CompressedPacket] = []
    private var packetIndex = 0
    private var pendingInput = Data()
    private var failure: Error?
    private var closed = false
    private var activePacket: CompressedPacket?
    fileprivate let activeDescription: UnsafeMutablePointer<AudioStreamPacketDescription>
    fileprivate var ending = false
    private(set) var receivedPackets = 0
    private(set) var conversionAttempts = 0
    private(set) var parsedBytes = 0
    private(set) var propertyEvents = 0
    private(set) var lastProperty: AudioFileStreamPropertyID = 0
    private(set) var inputSampleRate = 0.0
    private(set) var inputChannels = 0
    private let outputHandler: ([Float]) -> Void

    var isReady: Bool { converter != nil }

    init(fileTypeHint: AudioFileTypeID = 0, outputHandler: @escaping ([Float]) -> Void) throws {
        activeDescription = .allocate(capacity: 1)
        activeDescription.initialize(to: AudioStreamPacketDescription())
        self.outputHandler = outputHandler
        var stream: AudioFileStreamID?
        let status = AudioFileStreamOpen(
            Unmanaged.passUnretained(self).toOpaque(), streamPropertyChanged, streamPacketsReceived,
            fileTypeHint, &stream
        )
        guard status == noErr, let stream else { throw StreamDecoderError.openFailed(status) }
        self.stream = stream
    }

    deinit {
        close()
        activeDescription.deinitialize(count: 1)
        activeDescription.deallocate()
    }

    func append(_ data: Data, discontinuity: Bool = false) throws {
        guard !closed, !ending else { throw StreamDecoderError.closed }
        guard !data.isEmpty else { return }
        if discontinuity { pendingInput.removeAll() }
        pendingInput.append(data)
        guard pendingInput.count >= 4096 else { return }
        let pending = pendingInput
        pendingInput.removeAll(keepingCapacity: true)
        // A live capture can occupy a single dispatch work item for days.
        // Drain temporary AudioToolbox and Foundation objects on every batch.
        try autoreleasepool {
            try parse(pending, discontinuity: discontinuity)
        }
    }

    func finish() throws {
        guard !closed, let stream else { return }
        if !pendingInput.isEmpty {
            let pending = pendingInput
            pendingInput.removeAll(keepingCapacity: true)
            try parse(pending, discontinuity: false)
        }
        let status = AudioFileStreamParseBytes(stream, 0, nil, [])
        guard status == noErr else { throw StreamDecoderError.parseFailed(status) }
        if let failure { throw failure }
        ending = true
        try drainConverter(endOfStream: true)
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let stream { AudioFileStreamClose(stream) }
        if let converter { AudioConverterDispose(converter) }
        stream = nil
        converter = nil
        packets.removeAll()
        pendingInput.removeAll()
        activePacket = nil
    }

    fileprivate func propertyChanged(_ property: AudioFileStreamPropertyID) {
        propertyEvents += 1
        lastProperty = property
        guard property == kAudioFileStreamProperty_ReadyToProducePackets,
              converter == nil, let stream else { return }
        do {
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = AudioFileStreamGetProperty(
                stream, kAudioFileStreamProperty_DataFormat, &size, &format
            )
            guard status == noErr, format.mChannelsPerFrame > 0, format.mSampleRate > 0 else {
                throw StreamDecoderError.formatUnavailable(status)
            }
            inputFormat = format
            inputSampleRate = format.mSampleRate
            inputChannels = Int(format.mChannelsPerFrame)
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
            var converter: AudioConverterRef?
            let converterStatus = AudioConverterNew(&format, &output, &converter)
            guard converterStatus == noErr, let converter else {
                throw StreamDecoderError.converterFailed(converterStatus)
            }
            self.converter = converter
        } catch {
            failure = error
        }
    }

    fileprivate func receivePackets(
        bytes: UnsafeRawPointer, byteCount: Int, packetCount: Int,
        descriptions: UnsafePointer<AudioStreamPacketDescription>?
    ) {
        receivedPackets += packetCount
        guard converter != nil, packetCount > 0 else { return }
        var runningOffset = 0
        for index in 0..<packetCount {
            let offset = descriptions.map { Int($0[index].mStartOffset) } ?? runningOffset
            let count = descriptions.map { Int($0[index].mDataByteSize) } ?? byteCount / packetCount
            guard offset >= 0, count > 0, offset <= byteCount - count else {
                failure = StreamDecoderError.invalidPacket
                return
            }
            var description = descriptions?[index] ?? AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(count)
            )
            description.mStartOffset = 0
            packets.append(CompressedPacket(
                data: NSData(bytes: bytes.advanced(by: offset), length: count),
                description: description
            ))
            runningOffset = offset + count
        }
        do {
            try drainConverter()
        } catch {
            failure = error
        }
    }

    fileprivate func nextPacket() -> CompressedPacket? {
        guard packetIndex < packets.count else { return nil }
        defer { packetIndex += 1 }
        return packets[packetIndex]
    }

    fileprivate func activate(_ packet: CompressedPacket) {
        activePacket = packet
        activeDescription.pointee = packet.description
    }

    private func parse(_ data: Data, discontinuity: Bool) throws {
        guard let stream else { throw StreamDecoderError.closed }
        parsedBytes += data.count
        failure = nil
        let status = data.withUnsafeBytes { bytes in
            AudioFileStreamParseBytes(
                stream, UInt32(bytes.count), bytes.baseAddress,
                discontinuity ? .discontinuity : []
            )
        }
        if let failure { throw failure }
        guard status == noErr else { throw StreamDecoderError.parseFailed(status) }
    }

    private func drainConverter(endOfStream: Bool = false) throws {
        guard let converter else { return }
        while endOfStream || packetIndex < packets.count {
            conversionAttempts += 1
            var samples = [Float](repeating: 0, count: 8192)
            var frames: UInt32 = 4096
            var buffers = AudioBufferList()
            buffers.mNumberBuffers = 1
            buffers.mBuffers.mNumberChannels = 2
            buffers.mBuffers.mDataByteSize = UInt32(samples.count * 4)
            let status = samples.withUnsafeMutableBufferPointer { output in
                buffers.mBuffers.mData = UnsafeMutableRawPointer(output.baseAddress)
                return AudioConverterFillComplexBuffer(
                    converter, converterInputData, Unmanaged.passUnretained(self).toOpaque(),
                    &frames, &buffers, nil
                )
            }
            let inputUnavailable = status == streamInputUnavailable
            guard status == noErr || inputUnavailable else {
                throw StreamDecoderError.converterFailed(status)
            }
            let producedBytes = Int(buffers.mBuffers.mDataByteSize)
            if producedBytes > 0 {
                let producedFrames = producedBytes / 8
                outputHandler(Array(samples.prefix(producedFrames * 2)))
            }
            if inputUnavailable || producedBytes == 0 { break }
        }
        if packetIndex == packets.count {
            packets.removeAll(keepingCapacity: true)
            packetIndex = 0
        } else if packetIndex > 64 {
            packets.removeFirst(packetIndex)
            packetIndex = 0
        }
    }
}

private func streamPropertyChanged(
    clientData: UnsafeMutableRawPointer, stream: AudioFileStreamID,
    property: AudioFileStreamPropertyID, flags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>
) {
    Unmanaged<NativeStreamDecoder>.fromOpaque(clientData).takeUnretainedValue()
        .propertyChanged(property)
}

private func streamPacketsReceived(
    clientData: UnsafeMutableRawPointer, byteCount: UInt32, packetCount: UInt32,
    bytes: UnsafeRawPointer, descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
) {
    Unmanaged<NativeStreamDecoder>.fromOpaque(clientData).takeUnretainedValue()
        .receivePackets(
            bytes: bytes, byteCount: Int(byteCount), packetCount: Int(packetCount),
            descriptions: descriptions
        )
}

private let streamInputUnavailable: OSStatus = 0x49435641

private func converterInputData(
    converter: AudioConverterRef, packetCount: UnsafeMutablePointer<UInt32>,
    data: UnsafeMutablePointer<AudioBufferList>,
    descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    context: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let context else { return -1 }
    let decoder = Unmanaged<NativeStreamDecoder>.fromOpaque(context).takeUnretainedValue()
    guard let packet = decoder.nextPacket() else {
        packetCount.pointee = 0
        data.pointee.mBuffers.mData = nil
        data.pointee.mBuffers.mDataByteSize = 0
        return decoder.ending ? noErr : streamInputUnavailable
    }
    decoder.activate(packet)
    data.pointee.mNumberBuffers = 1
    data.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: packet.data.bytes)
    data.pointee.mBuffers.mDataByteSize = UInt32(packet.data.length)
    data.pointee.mBuffers.mNumberChannels = UInt32(decoder.inputChannels)
    packetCount.pointee = 1
    descriptions?.pointee = decoder.activeDescription
    return noErr
}

enum StreamDecoderError: LocalizedError {
    case openFailed(OSStatus)
    case formatUnavailable(OSStatus)
    case converterFailed(OSStatus)
    case parseFailed(OSStatus)
    case invalidPacket
    case closed

    var errorDescription: String? {
        switch self {
        case .openFailed(let status): return "Unable to open the native stream parser (\(status))."
        case .formatUnavailable(let status): return "The stream audio format is unavailable or unsupported (\(status))."
        case .converterFailed(let status): return "The native audio converter failed (\(status))."
        case .parseFailed(let status): return "The compressed audio stream is malformed (\(status))."
        case .invalidPacket: return "The stream contains an invalid packet boundary."
        case .closed: return "The audio decoder is closed."
        }
    }
}
