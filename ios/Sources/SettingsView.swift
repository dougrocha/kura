import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    /// Device pages and Add Device are pushed here, so pairing never stacks a sheet on Settings.
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            SettingsList(sync: library.sync, path: $path)
                .id(library.controlAddress)
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}
