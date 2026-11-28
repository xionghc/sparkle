//
//  AssemblyAIService.swift
//  Sparkle
//
//  AssemblyAI API integration
//

import Foundation

final class AssemblyAIService: STTServiceProtocol {
    private let apiKey: String
    private let uploadURL = "https://api.assemblyai.com/v2/upload"
    private let transcriptURL = "https://api.assemblyai.com/v2/transcript"

    private struct UploadResponse: Decodable {
        let upload_url: String
    }

    private struct CreateTranscriptRequest: Encodable {
        let audio_url: String
    }

    private struct TranscriptResponse: Decodable {
        let id: String?
        let status: String?
        let text: String?
        let error: String?
    }

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard !apiKey.isEmpty else {
            throw STTError.invalidAPIKey
        }

        let uploadedURL = try await uploadAudio(audioURL: audioURL)
        let transcriptID = try await createTranscript(audioURL: uploadedURL)
        return try await pollForResult(transcriptID: transcriptID)
    }

    private func uploadAudio(audioURL: URL) async throws -> String {
        guard let url = URL(string: uploadURL) else {
            throw STTError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: audioURL)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw STTError.transcriptionFailed("Failed to upload audio (HTTP \(code))")
        }

        guard let decoded = try? JSONDecoder().decode(UploadResponse.self, from: data) else {
            throw STTError.invalidResponse
        }

        return decoded.upload_url
    }

    private func createTranscript(audioURL: String) async throws -> String {
        guard let url = URL(string: transcriptURL) else {
            throw STTError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(CreateTranscriptRequest(audio_url: audioURL))

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw STTError.transcriptionFailed("Failed to create transcript (HTTP \(code))")
        }

        guard let decoded = try? JSONDecoder().decode(TranscriptResponse.self, from: data),
              let transcriptID = decoded.id else {
            throw STTError.invalidResponse
        }

        return transcriptID
    }

    private func pollForResult(transcriptID: String) async throws -> String {
        guard let url = URL(string: "\(transcriptURL)/\(transcriptID)") else {
            throw STTError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")

        let maxAttempts = 120  // Up to ~2 minutes for longer recordings
        var attempts = 0

        while attempts < maxAttempts {
            try Task.checkCancellation()

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw STTError.invalidResponse
            }

            // Retry transient rate-limit or server errors with backoff
            if httpResponse.statusCode == 429 || (500...599).contains(httpResponse.statusCode) {
                attempts += 1
                try await Task.sleep(for: .seconds(2))
                continue
            }

            guard httpResponse.statusCode == 200 else {
                throw STTError.transcriptionFailed("Polling failed (HTTP \(httpResponse.statusCode))")
            }

            guard let decoded = try? JSONDecoder().decode(TranscriptResponse.self, from: data),
                  let status = decoded.status else {
                throw STTError.invalidResponse
            }

            switch status {
            case "completed":
                guard let text = decoded.text else {
                    throw STTError.invalidResponse
                }
                return text
            case "error":
                throw STTError.transcriptionFailed(decoded.error ?? "Unknown error")
            default:
                try await Task.sleep(for: .seconds(1))
                attempts += 1
            }
        }

        throw STTError.transcriptionFailed("Transcription timed out")
    }
}
