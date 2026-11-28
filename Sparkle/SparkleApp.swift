//
//  SparkleApp.swift
//  Sparkle
//
//  Voice-to-Text macOS Application with STT and LLM polishing
//

import SwiftUI
import SwiftData
import AppKit

@main
struct SparkleApp: App {
    @State private var recordingManager: RecordingManager
    @State private var hotkeyManager: HotkeyManager

    let sharedModelContainer: ModelContainer

    init() {
        let schema = Schema([Recording.self])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        let container: ModelContainer
        do {
            container = try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }

        let recManager = RecordingManager()
        let hkManager = HotkeyManager()

        // Inject persistent SwiftData context at app launch so menu bar / hotkey recordings always save
        recManager.setModelContext(container.mainContext)

        // Keep HotkeyManager state synchronized whenever recording stops/cancels/fails from any UI
        recManager.onRecordingEnded = { [weak hkManager] in
            hkManager?.recordingStopped()
        }

        // Wire global hotkey callbacks at app lifecycle level (persists even when main window is closed)
        Self.configureHotkeyCallbacks(hotkeyManager: hkManager, recordingManager: recManager)
        hkManager.setupGlobalMonitor()

        self.sharedModelContainer = container
        self._recordingManager = State(initialValue: recManager)
        self._hotkeyManager = State(initialValue: hkManager)
    }

    var body: some Scene {
        // Main window with history
        WindowGroup("Sparkle", id: "main-window") {
            MainView()
                .environment(recordingManager)
                .environment(hotkeyManager)
        }
        .modelContainer(sharedModelContainer)
        .commands {
            CommandGroup(replacing: .newItem) { }
            CommandGroup(after: .appInfo) {
                Button("Start Recording") {
                    recordingManager.startRecording()
                    Self.showRecordingWidget()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        // Menu bar status item (always alive in background — also hosts the widget open listener)
        MenuBarExtra {
            MenuBarView()
                .environment(recordingManager)
                .environment(hotkeyManager)
        } label: {
            MenuBarLabelView(recordingManager: recordingManager)
        }

        // Floating recording widget window
        Window("Recording", id: "recording-widget") {
            RecordingWidgetView()
                .environment(recordingManager)
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultPosition(.bottom)

        // Settings window
        #if os(macOS)
        Window("Settings", id: "settings-window") {
            SettingsWindowView()
                .environment(recordingManager)
                .environment(hotkeyManager)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 820, height: 560)
        #endif
    }

    @MainActor
    private static func configureHotkeyCallbacks(
        hotkeyManager: HotkeyManager,
        recordingManager: RecordingManager
    ) {
        hotkeyManager.onStartHoldRecording = { [weak recordingManager] in
            recordingManager?.startHoldRecording()
            showRecordingWidget()
        }

        hotkeyManager.onStopHoldRecording = { [weak recordingManager] in
            recordingManager?.stopHoldRecording()
        }

        hotkeyManager.onToggleHandsFreeRecording = { [weak recordingManager] in
            if recordingManager?.isRecording == false {
                showRecordingWidget()
            }
            recordingManager?.toggleHandsFreeRecording()
        }

        hotkeyManager.onStartHandsFreeRecording = { [weak recordingManager] in
            if recordingManager?.isRecording == false {
                showRecordingWidget()
                recordingManager?.toggleHandsFreeRecording()
            }
        }

        hotkeyManager.onStopHandsFreeWithSingleFn = { [weak recordingManager] in
            if recordingManager?.isRecording == true && recordingManager?.isHandsFreeMode == true {
                recordingManager?.stopRecording()
            }
        }
    }

    @MainActor
    static func showRecordingWidget() {
        for window in NSApp.windows {
            if window.title == "Recording" {
                window.orderFrontRegardless()
                return
            }
        }
        NotificationCenter.default.post(name: .openRecordingWidget, object: nil)
    }
}

/// Persistent label view inside MenuBarExtra so `.openRecordingWidget` works even when MainView is closed
private struct MenuBarLabelView: View {
    let recordingManager: RecordingManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: recordingManager.isRecording ? "waveform.circle.fill" : "waveform.circle")
            .symbolEffect(.pulse, isActive: recordingManager.isRecording)
            .onReceive(NotificationCenter.default.publisher(for: .openRecordingWidget)) { _ in
                openWindow(id: "recording-widget")
            }
    }
}
