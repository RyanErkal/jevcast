import AppKit
import SwiftUI

/// One scale for Mail's text, spacing, and motion, close to the launcher's own, so Mail reads as
/// part of the same app.
enum MailStyle {
    static let sender: CGFloat = 14
    static let subject: CGFloat = 13
    static let preview: CGFloat = 12
    static let meta: CGFloat = 11.5
    static let body: CGFloat = 14.5
    static let title: CGFloat = 17
    /// Text lines longer than this are hard to read, so a plain message stops here.
    static let readingWidth: CGFloat = 760
    /// The space around a designed message's light card in the reader.
    static let cardInset: CGFloat = 12

    /// Short and quiet. Nothing moves when Reduce Motion is on, or in a snapshot run, so each
    /// capture shows the finished layout.
    static var motion: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || snapshotRun ? nil : .easeOut(duration: 0.18)
    }
    private static let snapshotRun = CommandLine.arguments.contains("--snapshot-ui")

    /// "PDF document · 2 KB" in place of a MIME type. The names come from a fixed table, not from
    /// macOS, so drawing a row never waits for another process.
    static func kind(mimeType: String, filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        if let name = kinds[ext] { return name }
        let type = mimeType.lowercased()
        if let name = kinds[String(type.split(separator: "/").last ?? "")] { return name }
        switch type.split(separator: "/").first.map(String.init) ?? "" {
        case "image": return "Image"
        case "audio": return "Audio"
        case "video": return "Video"
        case "text": return "Text file"
        default: return ext.isEmpty || ext.count > 8 ? "File" : ext.uppercased() + " file"
        }
    }

    private static let kinds: [String: String] = [
        "pdf": "PDF document", "doc": "Word document", "docx": "Word document", "pages": "Pages document", "rtf": "Rich text",
        "xls": "Spreadsheet", "xlsx": "Spreadsheet", "numbers": "Numbers spreadsheet", "csv": "CSV file",
        "ppt": "Presentation", "pptx": "Presentation", "key": "Keynote presentation",
        "png": "Image", "jpg": "Image", "jpeg": "Image", "gif": "Image", "heic": "Image", "webp": "Image", "tiff": "Image", "svg": "Image",
        "mp4": "Video", "mov": "Video", "m4v": "Video", "mp3": "Audio", "m4a": "Audio", "wav": "Audio",
        "zip": "ZIP archive", "gz": "Archive", "tar": "Archive", "7z": "Archive", "dmg": "Disk image",
        "txt": "Text file", "md": "Text file", "html": "Web page", "htm": "Web page", "json": "JSON file", "xml": "XML file",
        "ics": "Calendar file", "calendar": "Calendar file", "vcf": "Contact card", "eml": "Email message", "rfc822": "Email message"
    ]

    /// One or two letters for a sender with no picture: "Sam Lee" gives "SL".
    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2)
        let letters = words.compactMap(\.first).map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "?" : letters
    }

    /// Marks each place the search words occur, so a result shows why it matched.
    /// On the solid selection colour the text stays white and the mark is a light one.
    static func highlighted(_ text: String, words: String, onSelection: Bool = false) -> AttributedString {
        var result = AttributedString(text)
        for word in words.split(whereSeparator: \.isWhitespace) where word.count >= 2 {
            var from = result.startIndex
            while from < result.endIndex, let range = result[from...].range(of: String(word), options: [.caseInsensitive, .diacriticInsensitive]) {
                result[range].backgroundColor = onSelection ? MailListWash.focusedText.opacity(0.25) : Color.yellow.opacity(0.32)
                result[range].foregroundColor = onSelection ? MailListWash.focusedText : .primary
                from = range.upperBound
            }
        }
        return result
    }
}

/// A sender's initials on a steady color, where a picture would be.
struct MailAvatar: View {
    let name: String
    let address: String
    var size: CGFloat = 34

    /// The sender’s address determines the colour of their initials.
    static func color(for address: String) -> Color {
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .brown, .mint, .red]
        return palette[paletteIndex(for: address)]
    }

    /// The place in the ten-colour palette for a key. The reader's conversation document uses it too.
    static func paletteIndex(for key: String) -> Int {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return Int(hash % 10)
    }

    var body: some View {
        Text(MailStyle.initials(name.isEmpty ? address : name))
            .font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(Self.color(for: address.lowercased()).gradient))
            .accessibilityHidden(true)
    }
}

/// An icon button in Mail's toolbars: it lights up under the pointer, so it reads as a button.
struct MailIconButtonStyle: ButtonStyle {
    /// In a rounded group of the top row: a fixed target with rounded ends.
    var inBar = false
    func makeBody(configuration: Configuration) -> some View { Lit(configuration: configuration, inBar: inBar) }
    private struct Lit: View {
        let configuration: Configuration
        let inBar: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .padding(.horizontal, 5).padding(.vertical, inBar ? 0 : 4)
                .frame(minWidth: inBar ? 32 : nil, minHeight: inBar ? 28 : nil)
                .background(RoundedRectangle(cornerRadius: inBar ? 14 : 6, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering && enabled ? 0.08 : 0)))
                .opacity(enabled ? 1 : 0.4)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// Where a list or a pane has nothing to show: a symbol, what is true, and what to do next.
struct MailEmptyState: View {
    let symbol: String
    let title: String
    var detail: String?
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 30, weight: .light)).foregroundStyle(.tertiary)
            Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
            if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(.tertiary).multilineTextAlignment(.center) }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// Grey rows where messages will be, while the first page loads.
struct MailLoadingRows: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<7, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.09)).frame(width: 120 + CGFloat(index % 3) * 30, height: 11)
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.07)).frame(width: 200 + CGFloat(index % 2) * 40, height: 10)
                    RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.05)).frame(maxWidth: .infinity).frame(height: 9)
                }
                .padding(.horizontal, 22).padding(.vertical, 10)
                Divider().padding(.leading, 22)
            }
            Spacer(minLength: 0)
        }
        .accessibilityLabel("Loading messages")
    }
}
