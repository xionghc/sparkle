//
//  Recording.swift
//  Sparkle
//
//  SwiftData model for recording entries
//

import Foundation
import SwiftData

enum RecordingStatus: String, Codable {
    case recording
    case processing
    case completed
    case failed
}

@Model
final class Recording {
    var id: UUID
    var createdAt: Date
    var audioFileURL: URL?
    var originalTranscript: String
    var polishedText: String
    var duration: TimeInterval
    var statusRawValue: String

    var status: RecordingStatus {
        get { RecordingStatus(rawValue: statusRawValue) ?? .failed }
        set { statusRawValue = newValue.rawValue }
    }

    var title: String {
        // Generate a concise title supporting both CJK and space-delimited languages
        let raw = (polishedText.isEmpty ? originalTranscript : polishedText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")

        guard !raw.isEmpty else { return "Untitled Recording" }

        let maxCharacters = 32
        if raw.count <= maxCharacters {
            return raw
        }

        // For space-delimited text, prefer truncating at a word boundary within the character budget
        let prefixText = String(raw.prefix(maxCharacters))
        if let lastSpace = prefixText.lastIndex(of: " "),
           prefixText.distance(from: prefixText.startIndex, to: lastSpace) >= 12 {
            return String(prefixText[..<lastSpace]) + "..."
        }
        return prefixText + "..."
    }

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private static let timeOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    var formattedDate: String {
        Self.dateTimeFormatter.string(from: createdAt)
    }

    var formattedTime: String {
        Self.timeOnlyFormatter.string(from: createdAt)
    }

    var formattedDuration: String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        audioFileURL: URL? = nil,
        originalTranscript: String = "",
        polishedText: String = "",
        duration: TimeInterval = 0,
        status: RecordingStatus = .recording
    ) {
        self.id = id
        self.createdAt = createdAt
        self.audioFileURL = audioFileURL
        self.originalTranscript = originalTranscript
        self.polishedText = polishedText
        self.duration = duration
        self.statusRawValue = status.rawValue
    }
}
