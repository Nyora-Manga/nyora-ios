import SwiftUI

struct BackupContentView: View {
    let file: NyoraBackupFile

    @State private var mode: NyoraRestoreMode = .merge
    @State private var plan: NyoraRestorePlan?
    @State private var appliedPlan: NyoraRestorePlan?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var showReplaceConfirmation = false

    @Environment(\.dismiss) private var dismiss

    private let session: NyoraBackupRestoreSession

    init(file: NyoraBackupFile) {
        self.file = file
        session = NyoraBackupRestoreSession()
    }

    var body: some View {
        PlatformNavigationStack {
            List {
                metadataSection
                if let plan {
                    modeSection
                    sectionSummary(plan)
                    diagnostics(plan)
                    restoreSection
                } else if busy {
                    Section { ProgressView("Validating and planning…") }
                }
                if let appliedPlan {
                    appliedSection(appliedPlan)
                }
            }
            .navigationTitle(NSLocalizedString("BACKUP_INFO_TITLE"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() } }
            }
            .task { await preview() }
            .alert("Replace portable data?", isPresented: $showReplaceConfirmation) {
                Button(NSLocalizedString("CANCEL"), role: .cancel) {}
                Button("Replace", role: .destructive) { apply(confirmReplace: true) }
            } message: {
                Text("Nyora will replace every portable section shown in this preview. Downloads, local files, credentials, and device settings remain untouched.")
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

    private var metadataSection: some View {
        Section {
            infoCell(title: NSLocalizedString("DATE"), value: file.date.formatted(date: .numeric, time: .shortened))
            infoCell(title: "Platform", value: file.snapshot.platform)
            infoCell(title: "Archive", value: file.snapshot.archiveID)
            infoCell(
                title: "Size",
                value: ByteCountFormatter.string(fromByteCount: Int64(file.bytes.count), countStyle: .file)
            )
        }
    }

    private var modeSection: some View {
        Section {
            Picker("Restore mode", selection: $mode) {
                Text("Merge").tag(NyoraRestoreMode.merge)
                Text("Replace").tag(NyoraRestoreMode.replace)
            }
            .pickerStyle(.segmented)
            .disabled(busy)
            .onChange(of: mode) { _, newMode in
                Task { await replan(mode: newMode) }
            }
        } footer: {
            Text(mode == .merge
                ? "Merge keeps the newest version of each portable item."
                : "Replace makes portable data match this archive and requires confirmation.")
        }
    }

    private func sectionSummary(_ plan: NyoraRestorePlan) -> some View {
        Section("Changes") {
            ForEach(plan.sections.keys.sorted(), id: \.self) { name in
                if let counts = plan.sections[name] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name.capitalized)
                        Text("+\(counts.additions)  ~\(counts.updates)  −\(counts.deletions)  =\(counts.unchanged)")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func diagnostics(_ plan: NyoraRestorePlan) -> some View {
        if !plan.unresolvedSources.isEmpty {
            Section {
                ForEach(plan.unresolvedSources, id: \.self) { Text($0) }
            } header: {
                Text("Unavailable sources")
            } footer: {
                Text("Their portable data is retained and can become available when the source is installed.")
            }
        }
        if !plan.warnings.isEmpty {
            Section("Warnings") {
                ForEach(plan.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle") }
            }
        }
        if !plan.omissions.isEmpty {
            Section("Not included") {
                ForEach(plan.omissions.keys.sorted(), id: \.self) { key in
                    infoCell(title: key, value: String(plan.omissions[key] ?? 0))
                }
            }
        }
    }

    private var restoreSection: some View {
        Section {
            LargeButton {
                if mode == .replace {
                    showReplaceConfirmation = true
                } else {
                    apply(confirmReplace: false)
                }
            } label: {
                HStack {
                    if busy { ProgressView() }
                    Image(systemName: "gearshape.arrow.trianglehead.2.clockwise.rotate.90")
                    Text(mode == .merge ? "Merge backup" : "Replace with backup")
                }
            }
            .disabled(busy)
        }
    }

    private func appliedSection(_ result: NyoraRestorePlan) -> some View {
        Section("Applied") {
            ForEach(result.sections.keys.sorted(), id: \.self) { name in
                if let counts = result.sections[name] {
                    let changed = counts.additions + counts.updates + counts.deletions
                    infoCell(title: name.capitalized, value: String(changed))
                }
            }
        }
    }

    private func infoCell(title: String, value: String) -> some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer()
            Text(value).lineLimit(1).foregroundStyle(.secondary)
        }
    }

    private func preview() async {
        busy = true
        do {
            plan = try await session.preview(bytes: file.bytes)
            mode = .merge
        } catch NyoraBackupRestoreSession.FlowError.staleOperation {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        busy = false
    }

    private func replan(mode: NyoraRestoreMode) async {
        busy = true
        appliedPlan = nil
        do {
            plan = try await session.select(mode: mode)
        } catch NyoraBackupRestoreSession.FlowError.staleOperation {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        busy = false
    }

    private func apply(confirmReplace: Bool) {
        busy = true
        Task {
            do {
                let result = try await session.apply(confirmReplace: confirmReplace)
                appliedPlan = result
                plan = result
                NotificationCenter.default.post(name: .updateHistory, object: nil)
                NotificationCenter.default.post(name: .updateTrackers, object: nil)
                NotificationCenter.default.post(name: .updateCategories, object: nil)
                NotificationCenter.default.post(name: .updateLibrary, object: nil)
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
        }
    }
}
