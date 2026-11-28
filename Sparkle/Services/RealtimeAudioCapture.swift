//
//  RealtimeAudioCapture.swift
//  Sparkle
//
//  Real-time audio capture using AVAudioEngine with simultaneous local file saving
//

@preconcurrency import AVFoundation
import os

/// Real-time audio capture that outputs PCM buffer stream while saving to local file
@MainActor
final class RealtimeAudioCapture {
    private let audioEngine = AVAudioEngine()

    // Dedicated serial queue for disk I/O and resampling off the CoreAudio real-time thread
    private let processingQueue = DispatchQueue(label: "com.sparkle.realtime-audio-processing", qos: .userInitiated)

    // Thread-safe state accessed from the audio tap and processing queue
    private nonisolated(unsafe) var _isCapturing = false
    private nonisolated(unsafe) var _audioFile: AVAudioFile?
    private nonisolated(unsafe) var _lastAmplitudeTimestamp: CFAbsoluteTime = 0
    private let lock = OSAllocatedUnfairLock()

    private var isCapturing: Bool {
        get { lock.withLock { _isCapturing } }
        set { lock.withLock { _isCapturing = newValue } }
    }

    // For local file saving
    private(set) var savedFileURL: URL?

    // Audio format parameters
    private let sttSampleRate: Double = 16000     // Aliyun ASR requirement
    private let channels: AVAudioChannelCount = 1

    // Amplitude & duration monitoring
    private(set) var currentAmplitude: Float = 0
    private(set) var recordingDuration: TimeInterval = 0
    var onAmplitudeUpdate: ((Float) -> Void)?

    private var startTime: Date?
    private var durationTimer: Timer?

    // Stream continuation for stopping
    private var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?

    /// Directory for saving recordings
    var recordingsDirectory: URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        let recordingsDir = paths[0].appendingPathComponent("Sparkle/Recordings", isDirectory: true)

        if !FileManager.default.fileExists(atPath: recordingsDir.path) {
            try? FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        }

        return recordingsDir
    }

    /// Start capturing audio, returns PCM data stream (16kHz) for STT
    /// Simultaneously saves high-quality audio to local file
    func startCapturing() throws -> AsyncThrowingStream<Data, Error> {
        guard !isCapturing else {
            throw RealtimeAudioCaptureError.alreadyCapturing
        }

        // Create save file
        let fileName = "recording_\(UUID().uuidString).m4a"
        let fileURL = recordingsDirectory.appendingPathComponent(fileName)
        savedFileURL = fileURL

        let inputNode = audioEngine.inputNode
        let hardwareFormat = inputNode.outputFormat(forBus: 0)

        // Ensure valid hardware format
        guard hardwareFormat.sampleRate > 0 && hardwareFormat.channelCount > 0 else {
            throw RealtimeAudioCaptureError.invalidAudioFormat
        }

        // Create AVAudioFile for saving (AAC format, original sample rate)
        let fileSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: hardwareFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        let file = try AVAudioFile(forWriting: fileURL, settings: fileSettings)
        lock.withLock {
            _audioFile = file
            _lastAmplitudeTimestamp = 0
        }

        // Format for STT (16kHz, mono, 16-bit PCM)
        guard let sttFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sttSampleRate,
            channels: channels,
            interleaved: true
        ) else {
            lock.withLock { _audioFile = nil }
            try? FileManager.default.removeItem(at: fileURL)
            savedFileURL = nil
            throw RealtimeAudioCaptureError.invalidAudioFormat
        }

        // Audio converter for resampling to 16kHz
        guard let converter = AVAudioConverter(from: hardwareFormat, to: sttFormat) else {
            lock.withLock { _audioFile = nil }
            try? FileManager.default.removeItem(at: fileURL)
            savedFileURL = nil
            throw RealtimeAudioCaptureError.converterCreationFailed
        }

        isCapturing = true
        startTime = Date()
        startDurationTimer()

        return AsyncThrowingStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            self.streamContinuation = continuation

            // Install tap to capture audio buffers.
            // Keep the real-time audio callback lock-free and allocation-light:
            // copy the buffer and offload file I/O + resampling to processingQueue.
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: hardwareFormat) { [weak self] buffer, _ in
                guard let self else { return }
                guard self.lock.withLock({ self._isCapturing }) else { return }
                guard let copiedBuffer = Self.copyPCMBuffer(buffer) else { return }

                self.processingQueue.async { [weak self] in
                    guard let self else { return }
                    guard self.lock.withLock({ self._isCapturing }) else { return }

                    // 1. Write to local file on serial processingQueue (off real-time audio thread)
                    do {
                        try self._audioFile?.write(from: copiedBuffer)
                    } catch {
                        print("Warning: Failed to write audio to file: \(error)")
                    }

                    // 2. Compute amplitude and throttle MainActor UI updates (~20 Hz)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self._lastAmplitudeTimestamp >= 0.05 {
                        self._lastAmplitudeTimestamp = now
                        let amplitude = Self.computeAmplitude(buffer: copiedBuffer)
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.currentAmplitude = amplitude
                            self.onAmplitudeUpdate?(amplitude)
                        }
                    }

                    // 3. Convert to 16kHz PCM for STT
                    if let pcmData = Self.convertToSTTFormat(
                        buffer: copiedBuffer,
                        converter: converter,
                        targetFormat: sttFormat
                    ) {
                        continuation.yield(pcmData)
                    }
                }
            }

            do {
                try self.audioEngine.start()
            } catch {
                self.isCapturing = false
                self.cleanup()
                continuation.finish(throwing: RealtimeAudioCaptureError.engineStartFailed(error))
            }

            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.cleanup()
                }
            }
        }
    }

    /// Stop capturing and return the saved file URL (flushed and closed on disk)
    func stopCapturing() -> URL? {
        guard isCapturing else { return nil }

        isCapturing = false
        recordingDuration = Date().timeIntervalSince(startTime ?? Date())
        currentAmplitude = 0
        onAmplitudeUpdate?(0)

        // Finish the stream
        streamContinuation?.finish()
        streamContinuation = nil

        cleanup()

        return savedFileURL
    }

    /// Cancel capturing without saving
    func cancelCapturing() {
        guard isCapturing else { return }

        isCapturing = false
        currentAmplitude = 0
        onAmplitudeUpdate?(0)

        // Finish with cancellation
        streamContinuation?.finish(throwing: CancellationError())
        streamContinuation = nil

        cleanup()

        // Delete partial file
        if let url = savedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        savedFileURL = nil
    }

    private func cleanup() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        // Drain pending writes on processingQueue before releasing AVAudioFile
        processingQueue.sync {
            self._audioFile = nil
        }
        stopDurationTimer()
    }

    private func startDurationTimer() {
        durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, let startTime = self.startTime else { return }
                self.recordingDuration = Date().timeIntervalSince(startTime)
            }
        }
    }

    private func stopDurationTimer() {
        durationTimer?.invalidate()
        durationTimer = nil
    }

    /// Deep-copy an AVAudioPCMBuffer for safe handoff off the real-time audio thread
    private nonisolated static func copyPCMBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength

        let srcBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let dstBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let count = min(srcBuffers.count, dstBuffers.count)

        for i in 0..<count {
            if let srcData = srcBuffers[i].mData, let dstData = dstBuffers[i].mData {
                let byteCount = min(Int(srcBuffers[i].mDataByteSize), Int(dstBuffers[i].mDataByteSize))
                memcpy(dstData, srcData, byteCount)
                dstBuffers[i].mDataByteSize = UInt32(byteCount)
            }
        }

        return copy
    }

    /// Compute amplitude from audio buffer — safe to call from any thread
    private nonisolated static func computeAmplitude(buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData else { return 0 }

        let channelDataValue = channelData.pointee

        var sum: Float = 0
        for i in 0..<frameLength {
            sum += abs(channelDataValue[i])
        }

        let average = sum / Float(frameLength)
        return min(1.0, average * 2)
    }

    /// Convert audio buffer to STT format — called serially on processingQueue
    private nonisolated static func convertToSTTFormat(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) -> Data? {
        guard buffer.frameLength > 0 else { return nil }

        // Calculate output frame capacity with ceiling + headroom to avoid truncating tail frames
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outputFrameCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 1

        guard outputFrameCapacity > 0,
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputFrameCapacity) else {
            return nil
        }

        var error: NSError?
        var inputBufferConsumed = false

        nonisolated(unsafe) let inputBuffer = buffer
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if inputBufferConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputBufferConsumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard error == nil, outputBuffer.frameLength > 0,
              let channelData = outputBuffer.int16ChannelData else {
            return nil
        }

        return Data(bytes: channelData[0], count: Int(outputBuffer.frameLength) * 2)
    }

    /// Delete a recording file
    func deleteRecording(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Errors

enum RealtimeAudioCaptureError: LocalizedError {
    case alreadyCapturing
    case invalidAudioFormat
    case converterCreationFailed
    case engineStartFailed(Error)
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .alreadyCapturing:
            return "Audio capture is already in progress"
        case .invalidAudioFormat:
            return "Invalid audio format configuration"
        case .converterCreationFailed:
            return "Failed to create audio format converter"
        case .engineStartFailed(let error):
            return "Failed to start audio engine: \(error.localizedDescription)"
        case .permissionDenied:
            return "Microphone access was denied"
        }
    }
}
