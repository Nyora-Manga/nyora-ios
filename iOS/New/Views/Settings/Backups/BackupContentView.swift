import SwiftUI

struct BackupContentView: View {
    let file: NyoraBackupFile

    @StateObject private var model: NyoraBackupRestoreViewModel
    @State private var showReplaceConfirmation = false
    @State private var applyTask: Task<Void, Never>?

    @Environment(\.dismiss) private var dismiss

    init(file: NyoraBackupFile) {
        self.file = file
        _model = StateObject(wrappedValue: NyoraBackupRestoreViewModel(bytes: file.bytes))
    }

    var body: some View {
        PlatformNavigationStack {
            List {
                metadataSection
                if let plan = model.plan {
                    modeSection
                    sectionSummary(plan)
                    diagnostics(plan)
                    restoreSection
                } else if model.busy {
                    Section { ProgressView("Validating and planning…") }
                }
                if let appliedPlan = model.appliedPlan {
                    appliedSection(appliedPlan)
                }
            }
            .navigationTitle(NSLocalizedString("BACKUP_INFO_TITLE"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CloseButton {
                        cancelOperations()
                        dismiss()
                    }
                }
            }
            .task { await model.preview() }
            .onDisappear { cancelOperations() }
            .alert("Replace portable data?", isPresented: $showReplaceConfirmation) {
                Button(NSLocalizedString("CANCEL"), role: .cancel) {}
                Button("Replace", role: .destructive) { apply(confirmReplace: true) }
            } message: {
                Text("Nyora will replace every portable section shown in this preview. Downloads, local files, credentials, and device settings remain untouched.")
            }
            .alert(
                NSLocalizedString("BACKUP_ERROR"),
                isPresented: Binding(
                    get: { model.errorMessage != nil },
                    set: { if !$0 { model.errorMessage = nil } }
                )
            ) {
                Button(NSLocalizedString("OK"), role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? NSLocalizedString("UNKNOWN"))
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
            Picker("Restore mode", selection: $model.mode) {
                Text("Merge").tag(NyoraRestoreMode.merge)
                Text("Replace").tag(NyoraRestoreMode.replace)
            }
            .pickerStyle(.segmented)
            .disabled(model.busy)
            .onChange(of: model.mode) { _, newMode in
                Task { await model.replan(mode: newMode) }
            }
        } footer: {
            Text(model.mode == .merge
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
                if model.mode == .replace {
                    showReplaceConfirmation = true
                } else {
                    apply(confirmReplace: false)
                }
            } label: {
                HStack {
                    if model.busy { ProgressView() }
                    Image(systemName: "gearshape.arrow.trianglehead.2.clockwise.rotate.90")
                    Text(model.mode == .merge ? "Merge backup" : "Replace with backup")
                }
            }
            .disabled(model.busy)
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

    private func apply(confirmReplace: Bool) {
        applyTask?.cancel()
        applyTask = Task {
            if await model.apply(confirmReplace: confirmReplace) {
                NotificationCenter.default.post(name: .updateHistory, object: nil)
                NotificationCenter.default.post(name: .updateTrackers, object: nil)
                NotificationCenter.default.post(name: .updateCategories, object: nil)
                NotificationCenter.default.post(name: .updateLibrary, object: nil)
            }
            applyTask = nil
        }
    }

    private func cancelOperations() {
        applyTask?.cancel()
        applyTask = nil
        model.cancel()
    }
}

@MainActor
final class NyoraBackupRestoreViewModel: ObservableObject {
    @Published var mode: NyoraRestoreMode = .merge
    @Published private(set) var plan: NyoraRestorePlan?
    @Published private(set) var appliedPlan: NyoraRestorePlan?
    @Published private(set) var busy = false
    @Published var errorMessage: String?

    private let bytes: Data
    private let session: NyoraBackupRestoreSession
    private var operationCount = 0

    init(
        bytes: Data,
        session: NyoraBackupRestoreSession = NyoraBackupRestoreSession()
    ) {
        self.bytes = bytes
        self.session = session
    }

    func preview() async {
        beginOperation()
        defer { finishOperation() }
        do {
            plan = try await session.preview(bytes: bytes)
            mode = .merge
        } catch NyoraBackupRestoreSession.FlowError.staleOperation {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func replan(mode: NyoraRestoreMode) async {
        beginOperation()
        defer { finishOperation() }
        self.mode = mode
        appliedPlan = nil
        do {
            plan = try await session.select(mode: mode)
        } catch NyoraBackupRestoreSession.FlowError.staleOperation {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func apply(confirmReplace: Bool) async -> Bool {
        beginOperation()
        defer { finishOperation() }
        do {
            let result = try await session.apply(confirmReplace: confirmReplace)
            appliedPlan = result
            plan = result
            return true
        } catch NyoraBackupRestoreSession.FlowError.staleOperation {
            return false
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func cancel() {
        operationCount = 0
        busy = false
        errorMessage = nil
        Task { await session.cancel() }
    }

    private func beginOperation() {
        operationCount += 1
        busy = true
        errorMessage = nil
    }

    private func finishOperation() {
        operationCount = max(0, operationCount - 1)
        busy = operationCount > 0
    }
}
