//
//  RecordingWidgetWindow.swift
//  Sparkle
//
//  Floating widget window configuration - bottom center positioning
//

import SwiftUI
import AppKit

struct RecordingWidgetWindowAccessor: NSViewRepresentable {
    final class Coordinator {
        weak var configuredWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()

        DispatchQueue.main.async {
            if let window = view.window {
                self.configureIfNeeded(window, coordinator: context.coordinator)
            }
        }

        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let window = nsView.window else { return }
        configureIfNeeded(window, coordinator: context.coordinator)
    }

    private func configureIfNeeded(_ window: NSWindow, coordinator: Coordinator) {
        // Avoid re-applying window mutations on every 20Hz waveform update
        guard coordinator.configuredWindow !== window else { return }
        coordinator.configuredWindow = window

        window.level = .floating
        window.styleMask = [.borderless]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        positionWindowAtBottomCenter(window)
    }

    private func positionWindowAtBottomCenter(_ window: NSWindow) {
        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.visibleFrame
        let windowFrame = window.frame
        let xPosition = screenFrame.origin.x + (screenFrame.width - windowFrame.width) / 2
        let yPosition = screenFrame.origin.y + 32
        window.setFrameOrigin(NSPoint(x: xPosition, y: yPosition))
    }
}

extension View {
    func recordingWidgetStyle() -> some View {
        self
            .background(RecordingWidgetWindowAccessor())
    }
}
