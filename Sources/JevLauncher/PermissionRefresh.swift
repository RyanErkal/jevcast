import AppKit
import Combine
import SwiftUI

/// One timer per visible window, connected only while permission rows are mounted.
@MainActor
final class PermissionRefresh: NSObject, NSWindowDelegate {
    private let visible = CurrentValueSubject<Bool, Never>(false)
    let updates: AnyPublisher<Void, Never>

    init(ticks: @escaping () -> AnyPublisher<Void, Never> = {
        Timer.publish(every: 2, on: .main, in: .common).autoconnect().map { _ in () }.eraseToAnyPublisher()
    }) {
        updates = visible.removeDuplicates().map { shown -> AnyPublisher<Void, Never> in
            guard shown else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
            return ticks().prepend(()).eraseToAnyPublisher()
        }.switchToLatest().share().eraseToAnyPublisher()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        setVisible(window.isVisible && window.occlusionState.contains(.visible))
    }

    func windowWillClose(_ notification: Notification) { setVisible(false) }

    func setVisible(_ value: Bool) { visible.send(value) }
}

private enum PermissionRefreshKey: EnvironmentKey {
    static let defaultValue = Empty<Void, Never>().eraseToAnyPublisher()
}

extension EnvironmentValues {
    var permissionRefresh: AnyPublisher<Void, Never> {
        get { self[PermissionRefreshKey.self] }
        set { self[PermissionRefreshKey.self] = newValue }
    }
}
