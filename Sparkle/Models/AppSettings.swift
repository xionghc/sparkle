//
//  AppSettings.swift
//  Sparkle
//
//  User settings with UserDefaults persistence
//

import Foundation
import SwiftUI
import Observation

@Observable
final class AppSettings {
    static let shared = AppSettings()

    static let defaultPrompt = """
    You are an AI assistant processing speech transcripts. Please:
    1. Organize spoken lists, steps, and key points into clear, structured text
    2. Detect and remove unnecessary repeated words
    3. Fix grammar and punctuation while preserving meaning
    4. Format appropriately for the content type (email, notes, document)

    Return only the polished text without any explanations or metadata.
    """

    private let defaults = UserDefaults.standard

    // Keys
    private enum Keys {
        static let sttProvider = "sttProvider"
        static let sttAPIURL = "sttAPIURL"
        static let sttAPIKey = "sttAPIKey"
        static let llmAPIURL = "llmAPIURL"
        static let llmAPIKey = "llmAPIKey"
        static let llmModel = "llmModel"
        static let transcriptionPrompt = "transcriptionPrompt"
        static let enableHotkeys = "enableHotkeys"
        static let autoPasteEnabled = "autoPasteEnabled"
        static let restoreClipboardAfterPaste = "restoreClipboardAfterPaste"
        static let localWhisperModelPath = "localWhisperModelPath"
    }

    var sttProviderRawValue: String {
        didSet { defaults.set(sttProviderRawValue, forKey: Keys.sttProvider) }
    }

    var sttAPIURL: String {
        didSet { defaults.set(sttAPIURL, forKey: Keys.sttAPIURL) }
    }

    var sttAPIKey: String {
        didSet { KeychainHelper.save(sttAPIKey, forKey: Keys.sttAPIKey) }
    }

    var llmAPIURL: String {
        didSet { defaults.set(llmAPIURL, forKey: Keys.llmAPIURL) }
    }

    var llmAPIKey: String {
        didSet { KeychainHelper.save(llmAPIKey, forKey: Keys.llmAPIKey) }
    }

    var llmModel: String {
        didSet { defaults.set(llmModel, forKey: Keys.llmModel) }
    }

    var transcriptionPrompt: String {
        didSet { defaults.set(transcriptionPrompt, forKey: Keys.transcriptionPrompt) }
    }

    var enableHotkeys: Bool {
        didSet { defaults.set(enableHotkeys, forKey: Keys.enableHotkeys) }
    }

    var autoPasteEnabled: Bool {
        didSet { defaults.set(autoPasteEnabled, forKey: Keys.autoPasteEnabled) }
    }

    var restoreClipboardAfterPaste: Bool {
        didSet { defaults.set(restoreClipboardAfterPaste, forKey: Keys.restoreClipboardAfterPaste) }
    }

    var localWhisperModelPath: String {
        didSet { defaults.set(localWhisperModelPath, forKey: Keys.localWhisperModelPath) }
    }

    var sttProvider: STTProvider {
        get { STTProvider(rawValue: sttProviderRawValue) ?? .openAIWhisper }
        set {
            sttProviderRawValue = newValue.rawValue
            if sttAPIURL.isEmpty || STTProvider.allCases.contains(where: { $0.defaultURL == sttAPIURL }) {
                sttAPIURL = newValue.defaultURL
            }
        }
    }

    var effectiveSTTAPIURL: String {
        sttProvider == .custom ? sttAPIURL : sttProvider.defaultURL
    }

    var isSTTConfigured: Bool {
        if sttProvider == .localWhisper {
            return !localWhisperModelPath.isEmpty
        }
        return !effectiveSTTAPIURL.isEmpty && !sttAPIKey.isEmpty
    }

    var isLLMConfigured: Bool {
        return !llmAPIURL.isEmpty && !llmAPIKey.isEmpty
    }

    func resetToDefaults() {
        sttProvider = .openAIWhisper
        sttAPIURL = STTProvider.openAIWhisper.defaultURL
        sttAPIKey = ""
        llmAPIURL = "https://api.openai.com/v1/chat/completions"
        llmAPIKey = ""
        llmModel = "gpt-4o-mini"
        transcriptionPrompt = AppSettings.defaultPrompt
        enableHotkeys = true
        autoPasteEnabled = true
        restoreClipboardAfterPaste = true
        localWhisperModelPath = ""
    }

    private static func loadSecret(key: String, defaults: UserDefaults) -> String {
        if let stored = KeychainHelper.read(forKey: key), !stored.isEmpty {
            // Ensure legacy plaintext copy is cleaned up
            if defaults.object(forKey: key) != nil {
                defaults.removeObject(forKey: key)
            }
            return stored
        }

        // One-time migration from legacy plaintext UserDefaults storage
        if let legacy = defaults.string(forKey: key), !legacy.isEmpty {
            if KeychainHelper.save(legacy, forKey: key) {
                defaults.removeObject(forKey: key)
            }
            return legacy
        }

        return ""
    }

    private init() {
        // Load from UserDefaults / Keychain or use defaults
        self.sttProviderRawValue = defaults.string(forKey: Keys.sttProvider) ?? STTProvider.openAIWhisper.rawValue
        self.sttAPIURL = defaults.string(forKey: Keys.sttAPIURL) ?? STTProvider.openAIWhisper.defaultURL
        self.sttAPIKey = Self.loadSecret(key: Keys.sttAPIKey, defaults: defaults)
        self.llmAPIURL = defaults.string(forKey: Keys.llmAPIURL) ?? "https://api.openai.com/v1/chat/completions"
        self.llmAPIKey = Self.loadSecret(key: Keys.llmAPIKey, defaults: defaults)
        self.llmModel = defaults.string(forKey: Keys.llmModel) ?? "gpt-4o-mini"
        self.transcriptionPrompt = defaults.string(forKey: Keys.transcriptionPrompt) ?? AppSettings.defaultPrompt
        self.enableHotkeys = defaults.object(forKey: Keys.enableHotkeys) as? Bool ?? true
        self.autoPasteEnabled = defaults.object(forKey: Keys.autoPasteEnabled) as? Bool ?? true
        self.restoreClipboardAfterPaste = defaults.object(forKey: Keys.restoreClipboardAfterPaste) as? Bool ?? true
        self.localWhisperModelPath = defaults.string(forKey: Keys.localWhisperModelPath) ?? ""
    }
}
