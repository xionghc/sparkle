//
//  CustomSTTService.swift
//  Sparkle
//
//  Custom API endpoint integration for STT
//

import Foundation

final class CustomSTTService: STTServiceProtocol {
    private let apiURL: String
    private let apiKey: String

    init(apiURL: String, apiKey: String) {
        self.apiURL = apiURL
        self.apiKey = apiKey
    }

    func transcribe(audioURL: URL) async throws -> String {
        guard let url = URL(string: apiURL) else {
            throw STTError.invalidURL
        }

        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120

        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let tempURL = try MultipartFormBuilder.createMultipartFile(
            boundary: boundary,
            audioURL: audioURL,
            fields: [
                ("model", "whisper-1")
            ]
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: tempURL)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw STTError.invalidResponse
            }

            guard httpResponse.statusCode == 200 else {
                if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let error = errorJson["error"] as? [String: Any],
                       let message = error["message"] as? String {
                        throw STTError.transcriptionFailed(message)
                    } else if let message = errorJson["error"] as? String {
                        throw STTError.transcriptionFailed(message)
                    } else if let message = errorJson["message"] as? String {
                        throw STTError.transcriptionFailed(message)
                    }
                }
                throw STTError.transcriptionFailed("HTTP \(httpResponse.statusCode)")
            }

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let text = json["text"] as? String {
                    return text
                }
                if let transcript = json["transcript"] as? String {
                    return transcript
                }
                if let result = json["result"] as? String {
                    return result
                }
            }

            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                return text
            }

            throw STTError.invalidResponse

        } catch let error as STTError {
            throw error
        } catch {
            throw STTError.networkError(error)
        }
    }
}
