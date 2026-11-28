//
//  DeepgramService.swift
//  Sparkle
//
//  Deepgram API integration
//

import Foundation

final class DeepgramService: STTServiceProtocol {
    private let apiKey: String
    private let apiURL = "https://api.deepgram.com/v1/listen"

    private struct DeepgramResponse: Decodable {
        struct Results: Decodable {
            struct Channel: Decodable {
                struct Alternative: Decodable {
                    let transcript: String
                }
                let alternatives: [Alternative]
            }
            let channels: [Channel]
        }
        let results: Results
    }

    private struct DeepgramError: Decodable {
        let err_msg: String
    }

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard !apiKey.isEmpty else {
            throw STTError.invalidAPIKey
        }

        guard let url = URL(string: "\(apiURL)?model=nova-2&smart_format=true") else {
            throw STTError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/m4a", forHTTPHeaderField: "Content-Type")

        do {
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: audioURL)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw STTError.invalidResponse
            }

            guard httpResponse.statusCode == 200 else {
                if let errorBody = try? JSONDecoder().decode(DeepgramError.self, from: data) {
                    throw STTError.transcriptionFailed(errorBody.err_msg)
                }
                throw STTError.transcriptionFailed("HTTP \(httpResponse.statusCode)")
            }

            guard let decoded = try? JSONDecoder().decode(DeepgramResponse.self, from: data),
                  let transcript = decoded.results.channels.first?.alternatives.first?.transcript else {
                throw STTError.invalidResponse
            }

            return transcript

        } catch let error as STTError {
            throw error
        } catch {
            throw STTError.networkError(error)
        }
    }
}
