import SwiftUI

struct AutomaticBackupsView: View {
    @StateObject private var enabled = UserDefaultsBool(key: "AutomaticBackups.enabled")
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PlatformNavigationStack {
            List {
                Section {
                    toggle(key: "AutomaticBackups.enabled", title: NSLocalizedString("AUTOMATIC_BACKUPS"))
                    if enabled.value {
                        SettingView(setting: .init(
                            key: "AutomaticBackups.interval",
                            title: NSLocalizedString("BACKUP_INTERVAL"),
                            value: .select(.init(
                                values: ["6hours", "12hours", "daily", "2days", "weekly"],
                                titles: [
                                    NSLocalizedString("EVERY_6_HOURS"),
                                    NSLocalizedString("EVERY_12_HOURS"),
                                    NSLocalizedString("DAILY"),
                                    NSLocalizedString("EVERY_2_DAYS"),
                                    NSLocalizedString("WEEKLY")
                                ]
                            ))
                        ))
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Automatic backups are complete portable-data snapshots. Downloads, secrets, and device settings are excluded.")
                        let date = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "AutomaticBackups.lastBackup"))
                        if date > Date.distantPast {
                            Text(String(
                                format: NSLocalizedString("LAST_BACKED_UP_%@"),
                                date.formatted(.relative(presentation: .named))
                            ))
                        }
                    }
                }
            }
            .animation(.default, value: enabled.value)
            .navigationTitle(NSLocalizedString("AUTOMATIC_BACKUPS"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() } }
            }
            .onChange(of: enabled.value) {
                Task { await BackupManager.shared.scheduleAutoBackup() }
            }
        }
    }

    private func toggle(key: String, title: String) -> some View {
        SettingView(setting: .init(key: key, title: title, value: .toggle(.init())))
    }
}
