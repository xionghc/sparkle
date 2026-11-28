//
//  LLMService.swift
//  Sparkle
//
//  LLM API integration for text polishing
//

import Foundation

final class LLMService {
    private let settings: AppSettings

    private struct ChatRequest: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        let model: String
        let messages: [Message]
        let temperature: Double
        let max_tokens: Int
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message
        }
        let choices: [Choice]
    }

    private struct ErrorEnvelope: Decodable {
        struct ErrorDetail: Decodable {
            let message: String
        }
        let error: ErrorDetail
    }

    init(settings: AppSettings = .shared) {
        self.settings = settings
    }

    func polish(transcript: String) async throws -> String {
        guard let url = URL(string: settings.llmAPIURL) else {
            throw LLMError.invalidURL
        }

        guard !settings.llmAPIKey.isEmpty else {
            throw LLMError.invalidAPIKey
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer \(settings.llmAPIKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload = ChatRequest(
            model: settings.llmModel,
            messages: [
                .init(role: "system", content: settings.transcriptionPrompt),
                .init(role: "user", content: transcript)
            ],
            temperature: 0.3,
            max_tokens: 4096
        )

        request.httpBody = try JSONEncoder().encode(payload)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw LLMError.invalidResponse
            }

            guard httpResponse.statusCode == 200 else {
                if let errorEnvelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) {
                    throw LLMError.polishingFailed(errorEnvelope.error.message)
                }
                throw LLMError.polishingFailed("HTTP \(httpResponse.statusCode)")
            }

            guard let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data),
                  let content = decoded.choices.first?.message.content else {
                throw LLMError.invalidResponse
            }

            return content.trimmingCharacters(in: .whitespacesAndNewlines)

        } catch let error as LLMError {
            throw error
        } catch {
            throw LLMError.networkError(error)
        }
    }
}

enum LLMError: LocalizedError {
    case invalidURL
    case invalidAPIKey
    case networkError(Error)
    case invalidResponse
    case polishingFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid LLM API URL configured"
        case .invalidAPIKey:
            return "Invalid or missing LLM API key"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .invalidResponse:
            return "Invalid response from LLM service"
        case .polishingFailed(let message):
            return "Text polishing failed: \(message)"
        }
    }
}
