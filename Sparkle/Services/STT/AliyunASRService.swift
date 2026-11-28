//
//  AliyunASRService.swift
//  Sparkle
//
//  Aliyun DashScope Paraformer ASR integration using WebSocket API
//

import Foundation
import AVFoundation
import os

final class AliyunASRService: STTServiceProtocol, RealtimeSTTServiceProtocol {
    private let apiKey: String
    private let model: String

    // WebSocket endpoint
    private let wsEndpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/inference"

    // Timeout configuration
    private let transcriptionTimeout: TimeInterval = 120

    init(apiKey: String, model: String = "paraformer-realtime-v2") {
        self.apiKey = apiKey
        self.model = model
    }

    // MARK: - STTServiceProtocol (File-based)

    func transcribe(audioURL: URL) async throws -> String {
        guard !apiKey.isEmpty else {
            throw STTError.invalidAPIKey
        }

        // Convert audio to PCM format
        let pcmData = try await convertToPCM(audioURL: audioURL)

        // Transcribe using WebSocket
        return try await transcribeWithWebSocket(audioData: pcmData)
    }

    // MARK: - RealtimeSTTServiceProtocol (Stream-based)

    /// Real-time streaming transcription
    func transcribeRealtime(
        audioStream: AsyncThrowingStream<Data, Error>
    ) -> AsyncThrowingStream<STTPartialResult, Error> {
        AsyncThrowingStream { continuation in
            guard !self.apiKey.isEmpty else {
                continuation.finish(throwing: STTError.invalidAPIKey)
                return
            }

            let session = RealtimeWebSocketSession(
                endpoint: self.wsEndpoint,
                apiKey: self.apiKey,
                model: self.model,
                timeout: self.transcriptionTimeout,
                onPartialResult: { result in
                    continuation.yield(result)
                },
                onComplete: {
                    continuation.finish()
                },
                onError: { error in
                    continuation.finish(throwing: error)
                }
            )

            let forwardTask = Task {
                do {
                    session.start()
                    try await session.waitForReady()

                    for try await audioChunk in audioStream {
                        try Task.checkCancellation()
                        session.sendAudio(audioChunk)
                    }

                    session.finishAudio()
                } catch is CancellationError {
                    session.cancel()
                    continuation.finish()
                } catch {
                    session.cancel()
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                forwardTask.cancel()
                session.cancel()
            }
        }
    }

    // MARK: - Audio Conversion

    private func convertToPCM(audioURL: URL) async throws -> Data {
        let asset = AVURLAsset(url: audioURL)

        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            guard let data = try? Data(contentsOf: audioURL) else {
                throw STTError.fileReadError
            }
            return data
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw STTError.transcriptionFailed("Cannot read audio file: \(error.localizedDescription)")
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)

        guard reader.startReading() else {
            throw STTError.transcriptionFailed("Failed to start reading audio")
        }

        var pcmData = Data()
        while let sampleBuffer = output.copyNextSampleBuffer() {
            if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var length = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: nil,
                    totalLengthOut: &length,
                    dataPointerOut: &dataPointer
                )
                if let dataPointer = dataPointer, length > 0 {
                    pcmData.append(Data(bytes: dataPointer, count: length))
                }
            }
        }

        return pcmData
    }

    // MARK: - WebSocket Transcription

    private func transcribeWithWebSocket(audioData: Data) async throws -> String {
        return try await withCheckedThrowingContinuation { continuation in
            let session = WebSocketTranscriptionSession(
                endpoint: wsEndpoint,
                apiKey: apiKey,
                model: model,
                audioData: audioData,
                timeout: transcriptionTimeout
            ) { result in
                switch result {
                case .success(let text):
                    continuation.resume(returning: text)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            session.start()
        }
    }
}

// MARK: - Shared Helpers

private func extractDashScopeErrorMessage(from json: [String: Any]) -> String {
    if let header = json["header"] as? [String: Any],
       let message = header["error_message"] as? String,
       !message.isEmpty {
        return message
    }
    if let payload = json["payload"] as? [String: Any],
       let message = payload["message"] as? String,
       !message.isEmpty {
        return message
    }
    return "Unknown ASR error"
}

// MARK: - File-based WebSocket Session

private final class WebSocketTranscriptionSession: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private struct State {
        var isCompleted = false
        var transcribedText = ""
        var timeoutTask: Task<Void, Never>?
        var webSocket: URLSessionWebSocketTask?
        var session: URLSession?
    }

    private let endpoint: String
    private let apiKey: String
    private let model: String
    private let audioData: Data
    private let timeout: TimeInterval
    private let completion: (Result<String, Error>) -> Void

    private let taskId: String = UUID().uuidString
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let chunkQueue = DispatchQueue(label: "com.sparkle.audio-chunks")

    init(
        endpoint: String,
        apiKey: String,
        model: String,
        audioData: Data,
        timeout: TimeInterval,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.model = model
        self.audioData = audioData
        self.timeout = timeout
        self.completion = completion
        super.init()
    }

    func start() {
        guard let url = URL(string: endpoint) else {
            complete(with: .failure(STTError.invalidURL))
            return
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        let urlSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let ws = urlSession.webSocketTask(with: request)

        let timeoutDuration = timeout
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutDuration))
            guard !Task.isCancelled else { return }
            self?.complete(with: .failure(STTError.transcriptionFailed("Transcription timeout")))
        }

        lock.withLock { state in
            state.session = urlSession
            state.webSocket = ws
            state.timeoutTask = timeoutTask
        }

        ws.resume()
        receiveMessage()
        sendRunTask()
    }

    private func sendRunTask() {
        let runTask: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": taskId,
                "streaming": "duplex"
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": model,
                "parameters": [
                    "format": "pcm",
                    "sample_rate": 16000,
                    "disfluency_removal_enabled": true
                ],
                "input": [:]
            ]
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: runTask),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            complete(with: .failure(STTError.invalidResponse))
            return
        }

        let ws = lock.withLock { $0.webSocket }
        ws?.send(.string(jsonString)) { [weak self] error in
            if let error = error {
                self?.complete(with: .failure(STTError.networkError(error)))
            }
        }
    }

    private func sendAudioData() {
        // Send audio in chunks (100ms of 16kHz mono 16-bit = 3200 bytes)
        let chunkSize = 3200
        var offset = 0

        func sendNextChunk() {
            let (completed, ws) = lock.withLock { ($0.isCompleted, $0.webSocket) }
            guard !completed else { return }

            guard offset < audioData.count else {
                sendFinishTask()
                return
            }

            let end = min(offset + chunkSize, audioData.count)
            let chunk = audioData.subdata(in: offset..<end)
            offset = end

            ws?.send(.data(chunk)) { [weak self] error in
                guard let self else { return }
                if let error = error {
                    self.complete(with: .failure(STTError.networkError(error)))
                    return
                }

                self.chunkQueue.asyncAfter(deadline: .now() + 0.05) {
                    sendNextChunk()
                }
            }
        }

        chunkQueue.async {
            sendNextChunk()
        }
    }

    private func sendFinishTask() {
        let finishTask: [String: Any] = [
            "header": [
                "action": "finish-task",
                "task_id": taskId,
                "streaming": "duplex"
            ],
            "payload": [
                "input": [:]
            ]
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: finishTask),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            return
        }

        let ws = lock.withLock { $0.webSocket }
        ws?.send(.string(jsonString)) { _ in }
    }

    private func receiveMessage() {
        let (completed, ws) = lock.withLock { ($0.isCompleted, $0.webSocket) }
        guard !completed, let ws else { return }

        ws.receive { [weak self] result in
            guard let self else { return }
            guard !self.lock.withLock({ $0.isCompleted }) else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleMessage(text)
                    }
                @unknown default:
                    break
                }
                self.receiveMessage()

            case .failure(let error):
                self.complete(with: .failure(STTError.networkError(error)))
            }
        }
    }

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = json["header"] as? [String: Any],
              let event = header["event"] as? String else {
            return
        }

        switch event {
        case "task-started":
            sendAudioData()

        case "result-generated":
            if let payload = json["payload"] as? [String: Any],
               let output = payload["output"] as? [String: Any],
               let sentence = output["sentence"] as? [String: Any],
               let sentenceText = sentence["text"] as? String,
               let sentenceEnd = sentence["sentence_end"] as? Bool,
               sentenceEnd,
               !sentenceText.isEmpty {
                lock.withLock { state in
                    if !state.transcribedText.isEmpty {
                        state.transcribedText += " "
                    }
                    state.transcribedText += sentenceText
                }
            }

        case "task-finished":
            let finalText = lock.withLock { $0.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines) }
            complete(with: .success(finalText))

        case "task-failed":
            complete(with: .failure(STTError.transcriptionFailed(extractDashScopeErrorMessage(from: json))))

        default:
            break
        }
    }

    private func complete(with result: Result<String, Error>) {
        let resources: (Task<Void, Never>?, URLSessionWebSocketTask?, URLSession?)? = lock.withLock { state in
            guard !state.isCompleted else { return nil }
            state.isCompleted = true
            let timeoutTask = state.timeoutTask
            let ws = state.webSocket
            let session = state.session
            state.timeoutTask = nil
            state.webSocket = nil
            state.session = nil
            return (timeoutTask, ws, session)
        }

        guard let (timeoutTask, ws, session) = resources else { return }

        timeoutTask?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()

        completion(result)
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let shouldFail = lock.withLock { !$0.isCompleted && $0.transcribedText.isEmpty }
        if shouldFail {
            let reasonString = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "Connection closed"
            complete(with: .failure(STTError.transcriptionFailed(reasonString)))
        }
    }
}

// MARK: - Realtime WebSocket Session (Thread-safe streaming)

private final class RealtimeWebSocketSession: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private struct State {
        var isCompleted = false
        var isReady = false
        var terminalError: Error?
        var readyContinuation: CheckedContinuation<Void, Error>?
        var pendingAudioChunks: [Data] = []
        var sentenceIndex = 0
        var timeoutTask: Task<Void, Never>?
        var webSocket: URLSessionWebSocketTask?
        var session: URLSession?
    }

    private let endpoint: String
    private let apiKey: String
    private let model: String
    private let timeout: TimeInterval
    private let taskId: String = UUID().uuidString

    private let lock = OSAllocatedUnfairLock(initialState: State())

    // Callbacks
    private let onPartialResult: (STTPartialResult) -> Void
    private let onComplete: () -> Void
    private let onError: (Error) -> Void

    init(
        endpoint: String,
        apiKey: String,
        model: String,
        timeout: TimeInterval,
        onPartialResult: @escaping (STTPartialResult) -> Void,
        onComplete: @escaping () -> Void,
        onError: @escaping (Error) -> Void
    ) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.model = model
        self.timeout = timeout
        self.onPartialResult = onPartialResult
        self.onComplete = onComplete
        self.onError = onError
        super.init()
    }

    func start() {
        guard let url = URL(string: endpoint) else {
            complete(with: .failure(STTError.invalidURL))
            return
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        let urlSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let ws = urlSession.webSocketTask(with: request)

        let timeoutDuration = timeout
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutDuration))
            guard !Task.isCancelled else { return }
            self?.complete(with: .failure(STTError.transcriptionFailed("Transcription timeout")))
        }

        let started = lock.withLock { state -> Bool in
            guard !state.isCompleted else { return false }
            state.session = urlSession
            state.webSocket = ws
            state.timeoutTask = timeoutTask
            return true
        }

        guard started else {
            timeoutTask.cancel()
            ws.cancel(with: .normalClosure, reason: nil)
            urlSession.invalidateAndCancel()
            return
        }

        ws.resume()
        receiveMessage()
        sendRunTask()
    }

    func waitForReady() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enum Action {
                case resumeSuccess
                case resumeFailure(Error)
                case wait
            }

            let action: Action = lock.withLock { state in
                if state.isCompleted {
                    return .resumeFailure(state.terminalError ?? CancellationError())
                }
                if state.isReady {
                    return .resumeSuccess
                }
                state.readyContinuation = continuation
                return .wait
            }

            switch action {
            case .resumeSuccess:
                continuation.resume()
            case .resumeFailure(let error):
                continuation.resume(throwing: error)
            case .wait:
                break
            }
        }
    }

    func sendAudio(_ data: Data) {
        let wsToSend: URLSessionWebSocketTask? = lock.withLock { state in
            guard !state.isCompleted else { return nil }
            if !state.isReady {
                state.pendingAudioChunks.append(data)
                return nil
            }
            return state.webSocket
        }

        wsToSend?.send(.data(data)) { [weak self] error in
            if let error = error {
                self?.complete(with: .failure(STTError.networkError(error)))
            }
        }
    }

    func finishAudio() {
        sendFinishTask()
    }

    func cancel() {
        complete(with: .failure(CancellationError()), notifyCallbacks: false)
    }

    private func sendRunTask() {
        let runTask: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": taskId,
                "streaming": "duplex"
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": model,
                "parameters": [
                    "format": "pcm",
                    "sample_rate": 16000,
                    "disfluency_removal_enabled": true
                ],
                "input": [:]
            ]
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: runTask),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            complete(with: .failure(STTError.invalidResponse))
            return
        }

        let ws = lock.withLock { $0.webSocket }
        ws?.send(.string(jsonString)) { [weak self] error in
            if let error = error {
                self?.complete(with: .failure(STTError.networkError(error)))
            }
        }
    }

    private func sendFinishTask() {
        let finishTask: [String: Any] = [
            "header": [
                "action": "finish-task",
                "task_id": taskId,
                "streaming": "duplex"
            ],
            "payload": [
                "input": [:]
            ]
        ]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: finishTask),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            return
        }

        let ws = lock.withLock { $0.webSocket }
        ws?.send(.string(jsonString)) { _ in }
    }

    private func receiveMessage() {
        let (completed, ws) = lock.withLock { ($0.isCompleted, $0.webSocket) }
        guard !completed, let ws else { return }

        ws.receive { [weak self] result in
            guard let self else { return }
            guard !self.lock.withLock({ $0.isCompleted }) else { return }

            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleMessage(text)
                    }
                @unknown default:
                    break
                }
                self.receiveMessage()

            case .failure(let error):
                self.complete(with: .failure(STTError.networkError(error)))
            }
        }
    }

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = json["header"] as? [String: Any],
              let event = header["event"] as? String else {
            return
        }

        switch event {
        case "task-started":
            let (readyCont, bufferedChunks, ws) = lock.withLock { state -> (CheckedContinuation<Void, Error>?, [Data], URLSessionWebSocketTask?) in
                guard !state.isCompleted else { return (nil, [], nil) }
                state.isReady = true
                let cont = state.readyContinuation
                state.readyContinuation = nil
                let chunks = state.pendingAudioChunks
                state.pendingAudioChunks.removeAll()
                return (cont, chunks, state.webSocket)
            }

            readyCont?.resume()
            for chunk in bufferedChunks {
                ws?.send(.data(chunk)) { [weak self] error in
                    if let error = error {
                        self?.complete(with: .failure(STTError.networkError(error)))
                    }
                }
            }

        case "result-generated":
            if let payload = json["payload"] as? [String: Any],
               let output = payload["output"] as? [String: Any],
               let sentence = output["sentence"] as? [String: Any],
               let sentenceText = sentence["text"] as? String,
               let sentenceEnd = sentence["sentence_end"] as? Bool,
               sentenceEnd,
               !sentenceText.isEmpty {
                let idx: Int? = lock.withLock { state in
                    guard !state.isCompleted else { return nil }
                    let current = state.sentenceIndex
                    state.sentenceIndex += 1
                    return current
                }
                if let idx {
                    let partial = STTPartialResult(
                        text: sentenceText,
                        isFinal: true,
                        sentenceIndex: idx,
                        isComplete: false
                    )
                    onPartialResult(partial)
                }
            }

        case "task-finished":
            let final = STTPartialResult(
                text: "",
                isFinal: true,
                sentenceIndex: -1,
                isComplete: true
            )
            onPartialResult(final)
            complete(with: .success(()))

        case "task-failed":
            complete(with: .failure(STTError.transcriptionFailed(extractDashScopeErrorMessage(from: json))))

        default:
            break
        }
    }

    private func complete(with result: Result<Void, Error>, notifyCallbacks: Bool = true) {
        let extracted: (Task<Void, Never>?, URLSessionWebSocketTask?, URLSession?, CheckedContinuation<Void, Error>?)? = lock.withLock { state in
            guard !state.isCompleted else { return nil }
            state.isCompleted = true
            if case .failure(let error) = result {
                state.terminalError = error
            }
            let timeoutTask = state.timeoutTask
            let ws = state.webSocket
            let session = state.session
            let readyCont = state.readyContinuation
            state.timeoutTask = nil
            state.webSocket = nil
            state.session = nil
            state.readyContinuation = nil
            state.pendingAudioChunks.removeAll()
            return (timeoutTask, ws, session, readyCont)
        }

        guard let (timeoutTask, ws, session, readyCont) = extracted else { return }

        timeoutTask?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()

        switch result {
        case .success:
            readyCont?.resume()
            if notifyCallbacks {
                onComplete()
            }
        case .failure(let error):
            readyCont?.resume(throwing: error)
            if notifyCallbacks {
                onError(error)
            }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let shouldFail = lock.withLock { !$0.isCompleted }
        if shouldFail {
            let reasonString = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "Connection closed unexpectedly"
            complete(with: .failure(STTError.transcriptionFailed(reasonString)))
        }
    }
}
