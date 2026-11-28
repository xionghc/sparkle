//
//  MultipartFormBuilder.swift
//  Sparkle
//
//  Safe streaming multipart/form-data builder backed by a temporary file
//

import Foundation

enum MultipartFormBuilder {
    /// Streams an audio file plus text fields into a temporary multipart/form-data file.
    /// Caller is responsible for deleting the returned temporary file URL.
    static func createMultipartFile(
        boundary: String,
        audioURL: URL,
        fileFieldName: String = "file",
        fileName: String = "audio.m4a",
        mimeType: String = "audio/m4a",
        fields: [(name: String, value: String)]
    ) throws -> URL {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sparkle-upload-\(UUID().uuidString)")

        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw STTError.fileReadError
        }

        do {
            let handle = try FileHandle(forWritingTo: tempURL)
            defer { try? handle.close() }

            func writeString(_ string: String) throws {
                if let data = string.data(using: .utf8) {
                    try handle.write(contentsOf: data)
                }
            }

            // Audio file part
            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(fileName)\"\r\n")
            try writeString("Content-Type: \(mimeType)\r\n\r\n")

            let audioHandle = try FileHandle(forReadingFrom: audioURL)
            defer { try? audioHandle.close() }

            let chunkSize = 64 * 1024
            while let chunk = try audioHandle.read(upToCount: chunkSize), !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
            }

            try writeString("\r\n")

            // Additional form fields
            for field in fields {
                try writeString("--\(boundary)\r\n")
                try writeString("Content-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n")
                try writeString("\(field.value)\r\n")
            }

            try writeString("--\(boundary)--\r\n")
            try handle.close()

            return tempURL
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
