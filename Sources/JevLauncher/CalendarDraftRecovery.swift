import Foundation

/// At most one editor, with one owner-only local checkpoint. Recovery never submits an event.
final class CalendarDraftRecovery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "calendar.draft.recovery", qos: .utility)
    private let folder: URL
    private var file: URL { folder.appendingPathComponent("unfinished.json") }

    init(folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(AppIdentity.name + "/Calendar", isDirectory: true)) {
        self.folder = folder
    }

    func restore() -> CalendarEditing? {
        queue.sync {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? 0) <= 2_000_000, let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(CalendarEditing.self, from: data)
        }
    }

    func checkpoint(_ edit: CalendarEditing?) {
        queue.async { [self] in
            let manager = FileManager.default
            do {
                guard let edit, edit.draft != edit.original else {
                    if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
                    return
                }
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let attributes = try manager.attributesOfItem(atPath: folder.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory,
                      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { return }
                try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                try JSONEncoder().encode(edit).write(to: file, options: .atomic)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch { NSLog("Calendar could not update the event recovery file.") }
        }
    }
}
