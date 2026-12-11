import SwiftUI

struct WorkspacePalette: View {
    @ObservedObject var model: WorkspaceActions
    @FocusState private var searching: Bool
    @State private var hovered: Int?

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.24).onTapGesture { model.close() }
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search actions", text: $model.query)
                        .textFieldStyle(.plain).focused($searching)
                    Button { model.close() } label: { ShortcutCap("esc") }
                        .buttonStyle(.plain).accessibilityLabel("Close actions")
                }
                .font(.system(size: 16)).padding(.horizontal, 18).frame(height: 54)
                Divider()
                results
            }
            .frame(width: 454)
            .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.14)))
            .shadow(color: .black.opacity(0.24), radius: 24, y: 10)
            .padding(.top, 52)
        }
        .onAppear { searching = UISnapshots.directory == nil }
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder private var results: some View {
        let rows = model.matches
        if rows.isEmpty {
            Text("No matching actions").foregroundStyle(.secondary).frame(height: 82)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(rows.indices, id: \.self) { index in
                            let row = rows[index]
                            let selected = model.selected == index
                            Button { model.choose(index) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: row.symbol).frame(width: 22)
                                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    Text(row.title).fontWeight(selected ? .medium : .regular)
                                    Spacer()
                                    if !row.key.isEmpty { ShortcutCap(row.key) }
                                }
                                .font(.system(size: 13.5))
                                .padding(.horizontal, 10).frame(height: 35)
                                .background(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(hovered == index ? 0.065 : 0),
                                            in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).id(index)
                            .onHover { over in if over { hovered = index } else if hovered == index { hovered = nil } }
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                .frame(height: min(294, CGFloat(rows.count * 37 - 2)))
                .padding(8)
                .onChange(of: model.selected) { _, index in proxy.scrollTo(index) }
                .onChange(of: model.query) { _, _ in proxy.scrollTo(0, anchor: .top) }
            }
        }
    }
}
