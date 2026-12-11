import AppKit
import SwiftUI

/// Fixed moments in one invented dictation. Uses the same canvas as the live panel, without a microphone.
@MainActor
enum DictationSnapshots {
    static func write(to directory: String) {
        let levels = [0.2, 0.3, 0.5, 0.32, 0.45, 0.77, 0.85, 0.61, 0.33, 0.62, 0.92, 0.94,
                      0.77, 0.6, 0.29, 0.48, 0.78, 0.75, 0.32, 0.48, 0.3, 0.16, 0.1]
        let scene = VStack(spacing: 0) {
            HStack(spacing: 0) {
                DictationPill(phase: .starting, elapsed: 0.11)
                DictationPill(phase: .recording, elapsed: 0, levels: Array(repeating: 0, count: 23))
                DictationPill(phase: .recording, elapsed: 1.2, levels: levels)
            }
            HStack(spacing: 0) {
                DictationPill(phase: .processing, elapsed: 0.12, levels: levels)
                DictationPill(phase: .processing, elapsed: 0.39)
                DictationPill(phase: .completed, elapsed: 0.12)
            }
            HStack(spacing: 0) {
                DictationPill(phase: .completed, elapsed: 0.24)
                DictationPill(phase: .completed, elapsed: 0.41)
                DictationPill(phase: .completed, elapsed: 0.24, reducedMotion: true)
            }
        }
        .background(LinearGradient(colors: [Color(red: 0.18, green: 0.23, blue: 0.46),
                                             Color(red: 0.49, green: 0.42, blue: 0.65)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        let folder = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        save(scene, to: folder.appendingPathComponent("dictation.png"))
        save(DictationPill(phase: .recording, elapsed: 1.2, levels: levels),
             to: folder.appendingPathComponent("dictation-wave.png"))
    }

    private static func save(_ content: some View, to url: URL) {
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? data.write(to: url)
    }
}
