import SwiftUI

struct SettingsView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var paired: Int?
    @State private var appearances = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        LibraryDetail().navigationTitle("Library")
                    } label: {
                        LibrarySummaryRow()
                    }
                }
                Section {
                    NavigationLink {
                        PhoneDevicesDetail().navigationTitle("Devices")
                    } label: {
                        Label {
                            Text("Devices")
                        } icon: {
                            SettingsIcon(symbol: "laptopcomputer.and.iphone", color: .green, size: 30)
                        }
                    }
                    .badge(paired ?? 0)
                }
                TailnetStatusSection()
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onAppear { appearances += 1 }
            .task(id: CountKey(sync: library.sync, appearance: appearances)) { await countPaired() }
        }
    }

    private func countPaired() async {
        guard case .control(let address) = library.sync else {
            paired = nil
            return
        }
        if let rows = try? await SyncControl(address: address).devices() {
            paired = rows.count
        }
    }
}

private struct CountKey: Equatable {
    let sync: SyncStatus
    let appearance: Int
}
