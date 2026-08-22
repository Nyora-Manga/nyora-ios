import SwiftUI
import UniformTypeIdentifiers

struct BackupsView: View {
    @State private var backupUrls: [URL] = BackupManager.backupUrls
    @State private var backups: [URL: NyoraBackupFile] = [:]
    @State private var invalidBackups: Set<URL> = []
    @State private var targetRestoreBackup: NyoraBackupFile?
    @State private var showCreateSheet = false
    @State private var showImportSheet = false
    @State private var showAutoBackupsSheet = false
    @State private var importError: String?

    @EnvironmentObject private var path: NavigationCoordinator
    @Namespace private var transitionNamespace

    private enum SheetID: String { case autoBackup }

    var body: some View {
        let list = List {
            Section {
                ForEach(backupUrls, id: \.self) { url in
                    if let backup = backups[url] {
                        backupCell(backup)
                    } else if invalidBackups.contains(url) {
                        Label(NSLocalizedString("CORRUPTED_BACKUP"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().progressViewStyle(.circular)
                    }
                }
                .onDelete(perform: onDelete)
            } footer: {
                if !backupUrls.isEmpty {
                    Text("Nyora backups contain portable library data only.")
                }
            }
        }
        .animation(.default, value: backupUrls)
        .navigationTitle(NSLocalizedString("BACKUPS"))
        .sheet(isPresented: $showCreateSheet) { BackupCreateView() }
        .sheet(isPresented: $showImportSheet) {
            DocumentPickerView(
                allowedContentTypes: [.init(filenameExtension: "nyorabk")!],
                onDocumentsPicked: { urls in
                    guard let url = urls.first else { return }
                    importArchive(url)
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showAutoBackupsSheet) {
            AutomaticBackupsView()
                .navigationTransitionZoom(sourceID: SheetID.autoBackup, in: transitionNamespace)
        }
        .sheet(item: $targetRestoreBackup) { backup in
            BackupContentView(file: backup)
        }
        .alert(
            NSLocalizedString("IMPORT_FAIL"),
            isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })
        ) {
            Button(NSLocalizedString("OK"), role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? NSLocalizedString("BACKUP_IMPORT_FAIL_TEXT"))
        }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .updateBackupList)) { _ in
            Task { await reload() }
        }

        if #available(iOS 26.0, *) {
            list.toolbar { toolbarContentiOS26 }
        } else {
            list.toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    autoBackupButton
                    createBackupButton
                }
            }
        }
    }

    private var autoBackupButton: some View {
        Button { showAutoBackupsSheet = true } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .matchedTransitionSourcePlease(id: SheetID.autoBackup, in: transitionNamespace)
    }

    private var createBackupButton: some View {
        Menu {
            Button { showCreateSheet = true } label: {
                Label(NSLocalizedString("CREATE_BACKUP"), systemImage: "plus")
            }
            Button { showImportSheet = true } label: {
                Label(NSLocalizedString("IMPORT_BACKUP"), systemImage: "square.and.arrow.down")
            }
        } label: {
            Image(systemName: "plus")
        }
    }

    @available(iOS 26.0, *)
    @ToolbarContentBuilder
    private var toolbarContentiOS26: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { autoBackupButton }
        ToolbarSpacer(placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) { createBackupButton }
    }

    private func backupCell(_ backup: NyoraBackupFile) -> some View {
        Button { targetRestoreBackup = backup } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(backup.displayName ?? String(
                            format: NSLocalizedString("BACKUP_%@"),
                            DateFormatter.localizedString(from: backup.date, dateStyle: .short, timeStyle: .short)
                        ))
                        .lineLimit(1)
                        if backup.automatic { automaticBadge }
                    }
                    Text("\(backup.snapshot.library.count) library · \(backup.snapshot.history.count) history")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(backup.bytes.count), countStyle: .file))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.primary)
        .swipeActions {
            Button(role: .destructive) { remove(backup.url) } label: {
                Label(NSLocalizedString("DELETE"), systemImage: "trash")
            }
            Button { showRenamePrompt(backup) } label: {
                Label(NSLocalizedString("RENAME"), systemImage: "pencil")
            }
            .tint(.indigo)
        }
        .contextMenu {
            Button { export(backup.url) } label: {
                Label(NSLocalizedString("EXPORT"), systemImage: "square.and.arrow.up")
            }
        }
    }

    private var automaticBadge: some View {
        Text(NSLocalizedString("AUTO"))
            .font(.caption)
            .padding(.vertical, 3)
            .padding(.horizontal, 7)
            .background(.blue.opacity(0.3))
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func importArchive(_ url: URL) {
        Task {
            do {
                let file = try await BackupManager.shared.bufferImport(from: url)
                await reload()
                targetRestoreBackup = file
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    private func reload() async {
        let urls = BackupManager.backupUrls
        var loaded: [URL: NyoraBackupFile] = [:]
        var invalid = Set<URL>()
        for url in urls {
            do {
                loaded[url] = try await BackupManager.shared.loadBackup(at: url)
            } catch {
                invalid.insert(url)
            }
        }
        backupUrls = urls
        backups = loaded
        invalidBackups = invalid
    }

    private func onDelete(at offsets: IndexSet) {
        for offset in offsets { remove(backupUrls[offset]) }
    }

    private func remove(_ url: URL) {
        Task {
            await BackupManager.shared.removeBackup(url: url)
            await reload()
        }
    }

    private func showRenamePrompt(_ backup: NyoraBackupFile) {
        var field: UITextField?
        (UIApplication.shared.delegate as? AppDelegate)?.presentAlert(
            title: NSLocalizedString("RENAME_BACKUP"),
            message: NSLocalizedString("RENAME_BACKUP_TEXT"),
            actions: [
                UIAlertAction(title: NSLocalizedString("CANCEL"), style: .cancel),
                UIAlertAction(title: NSLocalizedString("OK"), style: .default) { _ in
                    guard let name = field?.text else { return }
                    Task {
                        _ = try? await BackupManager.shared.renameFile(at: backup.url, name: name)
                        await reload()
                    }
                }
            ],
            textFieldHandlers: [{ textField in
                textField.text = backup.displayName
                textField.placeholder = NSLocalizedString("BACKUP_NAME")
                field = textField
            }],
            textFieldDisablesLastActionWhenEmpty: true
        )
    }

    private func export(_ url: URL) {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        guard let sourceView = path.rootViewController?.view else { return }
        controller.popoverPresentationController?.sourceView = sourceView
        controller.popoverPresentationController?.sourceRect = CGRect(
            x: sourceView.bounds.midX,
            y: sourceView.bounds.midY,
            width: 1,
            height: 1
        )
        path.present(controller)
    }
}
