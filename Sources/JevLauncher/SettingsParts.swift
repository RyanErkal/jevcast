import SwiftUI

/// Keep navigation in the fixed heading. Only the settings themselves scroll.
/// The menu, sidebar search and restored window all use the same saved selections.
@MainActor
struct SettingsParts: DynamicProperty {
    static let store = UISnapshots.directory == nil ? UserDefaults.standard : UserDefaults(suiteName: LauncherSnapshotRig.suite)!
    @AppStorage("settingsGeneralPart", store: SettingsParts.store) var general: GeneralSettings.Part = .general
    @AppStorage("settingsLibraryPart", store: SettingsParts.store) var library: CommandSettings.Part = .commands
    @AppStorage("settingsAIPart", store: SettingsParts.store) var ai: AISettings.Part = .jev
    @AppStorage("settingsAutomationsPart", store: SettingsParts.store) var automations: AutomationSettingsPane.Part = .runner

    @ViewBuilder
    func picker(for tab: SettingsWindow.Tab) -> some View {
        switch tab {
        case .general: sections(tab, $general) { $0 == .general ? "Preferences" : $0.rawValue }
        case .library: sections(tab, $library)
        case .ai: sections(tab, $ai)
        case .automations: sections(tab, $automations)
        default: EmptyView()
        }
    }

    private func sections<Part: Hashable & CaseIterable & RawRepresentable>(
        _ tab: SettingsWindow.Tab, _ selection: Binding<Part>, title: @escaping (Part) -> String = { $0.rawValue }
    ) -> some View where Part.RawValue == String {
        Picker(tab.title + " section", selection: selection) {
            ForEach(Array(Part.allCases), id: \.self) { part in Text(title(part)).tag(part) }
        }
        .labelsHidden().pickerStyle(.segmented)
        .fixedSize()
    }
}
