//
//  OpenAIWhisperService.swift
//  Sparkle
//
//  OpenAI Whisper API integration
//

import Foundation

final class OpenAIWhisperService: STTServiceProtocol {
    private let apiURL: String
    private let apiKey: String

    private struct TranscriptionResponse: Decodable {
        let text: String
    }

    private struct ErrorEnvelope: Decodable {
        struct ErrorDetail: Decodable {
            let message: String
        }
        let error: ErrorDetail
    }

    init(apiURL: String, apiKey: String) {
        self.apiURL = apiURL
        self.apiKey = apiKey
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard let url = URL(string: apiURL) else {
            throw STTError.invalidURL
        }

        guard !apiKey.isEmpty else {
            throw STTError.invalidAPIKey
        }

        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let tempURL = try MultipartFormBuilder.createMultipartFile(
            boundary: boundary,
            audioURL: audioURL,
            fields: [
                ("model", "whisper-1"),
                ("response_format", "json")
            ]
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: tempURL)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw STTError.invalidResponse
            }

            guard httpResponse.statusCode == 200 else {
                if let errorEnvelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) {
                    throw STTError.transcriptionFailed(errorEnvelope.error.message)
                }
                throw STTError.transcriptionFailed("HTTP \(httpResponse.statusCode)")
            }

            guard let decoded = try? JSONDecoder().decode(TranscriptionResponse.self, from: data) else {
                throw STTError.invalidResponse
            }

            return decoded.text

        } catch let error as STTError {
            throw error
        } catch {
            throw STTError.networkError(error)
        }
    }
}
