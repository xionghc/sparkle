//
//  RecordingManager.swift
//  Sparkle
//
//  Orchestrates the recording flow state machine with realtime and file-based STT support
//

import Foundation
import SwiftUI
import SwiftData
import Observation

enum RecordingState {
    case idle
    case starting
    case recording
    case processing
    case completed
    case failed(Error)
}

/// Active pipeline state for realtime streaming mode
private struct ActivePipeline {
    let sttService: AliyunASRService
    var accumulatedTranscript: String = ""
    var sttError: Error?
}

@MainActor
@Observable
final class RecordingManager {
    var state: RecordingState = .idle
    var currentRecording: Recording?
    var errorMessage: String?
    var processingProgress: Double = 0
    var currentAmplitude: Float = 0

    // Callback to keep HotkeyManager in sync when recording stops/cancels/fails
    var onRecordingEnded: (() -> Void)?

    // Traditional file-based recorder
    private let audioRecorder = AudioRecorder()

    // Realtime audio capture for streaming mode
    private var realtimeCapture: RealtimeAudioCapture?

    // Active pipeline for realtime mode
    private var activePipeline: ActivePipeline?
    private var sttProcessingTask: Task<Void, Never>?
    private var activeProcessingTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?

    // Handle quick release or cancel while async startup is still in progress
    private var pendingStopWhileStarting = false
    private var pendingCancelWhileStarting = false

    private let llmService = LLMService()
    private let clipboardManager = ClipboardManager.shared
    private let soundManager = SoundManager.shared
    private let settings = AppSettings.shared

    private var modelContext: ModelContext?
    private(set) var isHandsFreeMode = false

    /// Whether using realtime streaming mode (Aliyun ASR)
    private var isRealtimeMode: Bool {
        settings.sttProvider == .aliyunASR
    }

    var isStarting: Bool {
        if case .starting = state { return true }
        return false
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    var isProcessing: Bool {
        if case .processing = state { return true }
        return false
    }

    init() {
        audioRecorder.onAmplitudeUpdate = { [weak self] amplitude in
            self?.currentAmplitude = amplitude
        }
    }

    func setModelContext(_ context: ModelContext) {
        self.modelContext = context
    }

    // MARK: - Recording Controls

    func startRecording() {
        guard case .idle = state else { return }

        state = .starting
        errorMessage = nil
        pendingStopWhileStarting = false
        pendingCancelWhileStarting = false

        startTask = Task {
            do {
                if isRealtimeMode {
                    try await startRealtimePipeline()
                } else {
                    try await startTraditionalRecording()
                }

                // If user cancelled or released while startup was awaiting permission/engine
                if pendingCancelWhileStarting {
                    pendingCancelWhileStarting = false
                    pendingStopWhileStarting = false
                    cancelRecording()
                } else if pendingStopWhileStarting {
                    pendingStopWhileStarting = false
                    stopRecording()
                }
            } catch {
                pendingStopWhileStarting = false
                pendingCancelWhileStarting = false
                isHandsFreeMode = false
                state = .failed(error)
                errorMessage = error.localizedDescription
                onRecordingEnded?()
            }
        }
    }

    /// Traditional file-based recording (for non-Aliyun STT providers)
    private func startTraditionalRecording() async throws {
        let url = try await audioRecorder.startRecording()

        let recording = Recording(
            audioFileURL: url,
            status: .recording
        )
        currentRecording = recording

        state = .recording
        errorMessage = nil

        soundManager.playStartSound()
    }

    /// Realtime streaming pipeline (for Aliyun ASR)
    private func startRealtimePipeline() async throws {
        // Check microphone permission before starting AVAudioEngine
        let permission = await AudioRecorder.requestMicrophonePermission()
        guard permission else {
            throw RecordingError.permissionDenied
        }

        let capture = RealtimeAudioCapture()
        capture.onAmplitudeUpdate = { [weak self] amplitude in
            self?.currentAmplitude = amplitude
        }
        realtimeCapture = capture

        // Start audio capture and get 16kHz PCM stream
        let audioStream = try capture.startCapturing()

        // Create STT service and start realtime transcription stream
        let sttService = AliyunASRService(apiKey: settings.sttAPIKey)
        let sttResultStream = sttService.transcribeRealtime(audioStream: audioStream)

        let recording = Recording(
            audioFileURL: nil,
            status: .recording
        )
        currentRecording = recording

        activePipeline = ActivePipeline(sttService: sttService)

        state = .recording
        errorMessage = nil

        soundManager.playStartSound()

        // Process STT partial results as they arrive
        sttProcessingTask = Task { [weak self] in
            await self?.processSTTResults(sttResultStream)
        }
    }

    /// Collect realtime STT results into activePipeline and currentRecording
    private func processSTTResults(_ stream: AsyncThrowingStream<STTPartialResult, Error>) async {
        var transcript = ""

        do {
            for try await partial in stream {
                guard !Task.isCancelled else { break }

                if partial.isComplete {
                    break
                }

                if !partial.text.isEmpty {
                    if !transcript.isEmpty {
                        transcript += " "
                    }
                    transcript += partial.text

                    currentRecording?.originalTranscript = transcript
                    activePipeline?.accumulatedTranscript = transcript
                }
            }
        } catch is CancellationError {
            // Expected on cancelRecording()
        } catch {
            activePipeline?.sttError = error

            if case .recording = state {
                // Stop capture immediately on mid-recording STT failure
                let savedURL = realtimeCapture?.stopCapturing()
                currentRecording?.audioFileURL = savedURL
                currentRecording?.duration = realtimeCapture?.recordingDuration ?? 0
                failCurrentRecording(with: error)
                cleanupPipeline()
            }
        }
    }

    func stopRecording() {
        if case .starting = state {
            pendingStopWhileStarting = true
            return
        }

        guard case .recording = state else { return }

        isHandsFreeMode = false
        onRecordingEnded?()
        soundManager.playEndSound()

        if isRealtimeMode && realtimeCapture != nil {
            stopRealtimePipeline()
        } else {
            stopTraditionalRecording()
        }
    }

    /// Stop traditional file-based recording
    private func stopTraditionalRecording() {
        guard let url = audioRecorder.stopRecording() else {
            failCurrentRecording(with: RecordingError.recordingFailed)
            return
        }

        currentRecording?.audioFileURL = url
        currentRecording?.duration = audioRecorder.recordingDuration

        processRecording()
    }

    /// Stop realtime pipeline and complete optional LLM polishing
    private func stopRealtimePipeline() {
        let savedURL = realtimeCapture?.stopCapturing()
        currentRecording?.audioFileURL = savedURL
        currentRecording?.duration = realtimeCapture?.recordingDuration ?? 0

        state = .processing
        processingProgress = 0.5

        activeProcessingTask = Task {
            // Wait for realtime STT stream to finalize
            await sttProcessingTask?.value

            guard !Task.isCancelled else { return }

            // Abort completion if STT failed
            if let sttError = activePipeline?.sttError {
                failCurrentRecording(with: sttError)
                cleanupPipeline()
                return
            }

            let transcript = (activePipeline?.accumulatedTranscript ?? currentRecording?.originalTranscript ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            currentRecording?.originalTranscript = transcript

            // Polish with LLM if configured and transcript is non-empty
            if settings.isLLMConfigured && !transcript.isEmpty {
                processingProgress = 0.7
                do {
                    let polished = try await llmService.polish(transcript: transcript)
                    currentRecording?.polishedText = polished
                } catch {
                    // Fall back to raw transcript on LLM failure
                    currentRecording?.polishedText = transcript
                    errorMessage = "LLM polishing failed, using raw transcript: \(error.localizedDescription)"
                }
                processingProgress = 0.9
            } else {
                currentRecording?.polishedText = transcript
            }

            completePipeline()
        }
    }

    /// Shared completion logic for the realtime pipeline
    private func completePipeline() {
        currentRecording?.status = .completed
        processingProgress = 1.0

        if let recording = currentRecording {
            saveRecording(recording)
            deliverResult(recording.polishedText)
        }

        state = .completed
        cleanupPipeline()
        currentRecording = nil
    }

    /// Copy and optionally auto-paste non-empty output text
    private func deliverResult(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if settings.autoPasteEnabled {
            clipboardManager.pasteAtCursor(text: text, restoreOriginal: settings.restoreClipboardAfterPaste)
        } else {
            clipboardManager.copy(text: text)
        }
    }

    /// Persist failed recording (so its audio file is not orphaned on disk) and update state
    private func failCurrentRecording(with error: Error) {
        if let recording = currentRecording {
            recording.status = .failed
            if recording.audioFileURL != nil {
                saveRecording(recording)
            }
        }
        currentRecording = nil
        isHandsFreeMode = false
        state = .failed(error)
        errorMessage = error.localizedDescription
        onRecordingEnded?()
    }

    /// Cleanup pipeline resources
    private func cleanupPipeline() {
        activePipeline = nil
        sttProcessingTask = nil
        realtimeCapture = nil
        currentAmplitude = 0
    }

    func cancelRecording() {
        if case .starting = state {
            pendingCancelWhileStarting = true
            isHandsFreeMode = false
            onRecordingEnded?()
            return
        }

        activeProcessingTask?.cancel()
        activeProcessingTask = nil

        if realtimeCapture != nil {
            realtimeCapture?.cancelCapturing()
            sttProcessingTask?.cancel()
            cleanupPipeline()
        } else {
            audioRecorder.cancelRecording()
        }

        currentRecording = nil
        state = .idle
        isHandsFreeMode = false
        onRecordingEnded?()
    }

    /// Reset state to idle (called when widget dismisses)
    func resetToIdle() {
        state = .idle
    }

    func toggleHandsFreeRecording() {
        if case .recording = state {
            isHandsFreeMode = false
            stopRecording()
        } else if case .idle = state {
            isHandsFreeMode = true
            startRecording()
        }
    }

    func startHoldRecording() {
        guard case .idle = state else { return }
        isHandsFreeMode = false
        startRecording()
    }

    func stopHoldRecording() {
        guard !isHandsFreeMode else { return }
        if case .starting = state {
            pendingStopWhileStarting = true
            return
        }
        guard case .recording = state else { return }
        stopRecording()
    }

    // MARK: - Processing

    private func processRecording() {
        guard let recording = currentRecording,
              let audioURL = recording.audioFileURL else {
            failCurrentRecording(with: RecordingError.fileNotFound)
            return
        }

        state = .processing
        processingProgress = 0

        activeProcessingTask = Task {
            do {
                // Step 1: Transcribe audio (0-50% progress)
                processingProgress = 0.1

                let sttService = STTServiceFactory.createService(
                    for: settings.sttProvider,
                    settings: settings
                )

                let transcript = try await sttService.transcribe(audioURL: audioURL)
                recording.originalTranscript = transcript
                processingProgress = 0.5

                // Step 2: Polish with LLM (50-100% progress)
                let trimmedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if settings.isLLMConfigured && !trimmedTranscript.isEmpty {
                    processingProgress = 0.6

                    let polished = try await llmService.polish(transcript: transcript)
                    recording.polishedText = polished
                    processingProgress = 0.9
                } else {
                    recording.polishedText = transcript
                }

                // Step 3: Complete
                recording.status = .completed
                processingProgress = 1.0

                saveRecording(recording)
                deliverResult(recording.polishedText)

                state = .completed
                currentRecording = nil

            } catch is CancellationError {
                // Cancelled explicitly
            } catch {
                failCurrentRecording(with: error)
            }
        }
    }

    private func saveRecording(_ recording: Recording) {
        guard let context = modelContext else { return }

        if recording.modelContext == nil {
            context.insert(recording)
        }
        do {
            try context.save()
        } catch {
            errorMessage = "Failed to save recording: \(error.localizedDescription)"
        }
    }

    // MARK: - History Management

    func deleteRecording(_ recording: Recording) {
        guard let context = modelContext else { return }

        if let url = recording.audioFileURL {
            audioRecorder.deleteRecording(at: url)
        }

        context.delete(recording)
        do {
            try context.save()
        } catch {
            errorMessage = "Failed to delete recording: \(error.localizedDescription)"
        }
    }

    func repolish(_ recording: Recording) {
        guard !recording.originalTranscript.isEmpty else { return }

        Task {
            do {
                let polished = try await llmService.polish(transcript: recording.originalTranscript)
                recording.polishedText = polished
                do {
                    try modelContext?.save()
                } catch {
                    errorMessage = "Failed to save polished text: \(error.localizedDescription)"
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Re-run STT (and optional LLM polish) on a saved recording with an existing audio file
    func retranscribe(_ recording: Recording) {
        guard let audioURL = recording.audioFileURL,
              FileManager.default.fileExists(atPath: audioURL.path) else {
            errorMessage = RecordingError.fileNotFound.localizedDescription
            return
        }

        recording.status = .processing
        try? modelContext?.save()

        Task {
            do {
                let sttService = STTServiceFactory.createService(
                    for: settings.sttProvider,
                    settings: settings
                )
                let transcript = try await sttService.transcribe(audioURL: audioURL)
                recording.originalTranscript = transcript

                let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if settings.isLLMConfigured && !trimmed.isEmpty {
                    recording.polishedText = try await llmService.polish(transcript: transcript)
                } else {
                    recording.polishedText = transcript
                }

                recording.status = .completed
                try modelContext?.save()
            } catch {
                recording.status = .failed
                try? modelContext?.save()
                errorMessage = error.localizedDescription
            }
        }
    }
}
