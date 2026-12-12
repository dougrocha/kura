import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsList(sync: library.sync)
                .id(library.controlAddress)
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .scrollEdgeEffectStyle(.hard, for: .top)
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}
