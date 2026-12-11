import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            SettingsList(sync: library.sync, path: $path)
                .id(library.controlAddress)
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .scrollEdgeEffectStyle(.hard, for: .top)
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}
