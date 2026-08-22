import SwiftUI

struct BackupCreateView: View {
    @State private var creating = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PlatformNavigationStack {
            List {
                Section {
                    Label("Library and categories", systemImage: "books.vertical")
                    Label("Reading history and chapters", systemImage: "clock")
                    Label("Bookmarks and tracking", systemImage: "bookmark")
                    Label("Portable source preferences", systemImage: "slider.horizontal.3")
                } header: {
                    Text("Portable data")
                } footer: {
                    Text("Downloads, local files, credentials, cookies, logs, and device settings are never included.")
                }
            }
            .navigationTitle(NSLocalizedString("CREATE_BACKUP"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CloseButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        ProgressView()
                    } else {
                        DoneButton { create() }
                    }
                }
            }
            .alert(
                NSLocalizedString("BACKUP_ERROR"),
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button(NSLocalizedString("OK"), role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? NSLocalizedString("UNKNOWN"))
            }
        }
    }

    private func create() {
        creating = true
        Task {
            do {
                _ = try await BackupManager.shared.createBackup()
                dismiss()
            } catch {
                creating = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
