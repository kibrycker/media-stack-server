import AppKit
import SwiftUI

struct UpdatesView: View {
    @Bindable var model: AppModel
    @State private var pendingRestore: BackupRecord?
    @State private var showFeedHint = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let error = model.updateError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                appUpdatePanel
                componentUpdatesPanel
                backupsPanel
                journalPanel
            }
            .padding(24)
            .frame(maxWidth: 980, alignment: .leading)
        }
        .navigationTitle(model.localization[.updatesTitle])
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.checkUpdates() }
                } label: {
                    Label(model.localization[.updatesCheck], systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(model.checkingUpdates)
            }
        }
        .confirmationDialog(
            model.localization[.updatesRestoreConfirm],
            isPresented: Binding(
                get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } }
            ),
            presenting: pendingRestore
        ) { record in
            Button(model.localization[.actionRestore], role: .destructive) {
                Task { await model.restore(record) }
                pendingRestore = nil
            }
            Button(model.localization[.actionCancel], role: .cancel) {
                pendingRestore = nil
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.localization[.updatesTitle]).font(.largeTitle.bold())
            if model.checkingUpdates {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.localization[.busyLabel])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !model.isUpdateFeedConfigured {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                    Text(model.localization[.updatesEmptyFeed])
                    Button(model.localization[.actionCheck]) { showFeedHint.toggle() }
                        .buttonStyle(.link)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var appUpdatePanel: some View {
        Panel(title: model.localization[.updatesApp]) {
            if let update = model.appUpdate {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "shippingbox.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.localization.format(.updatesAvailable, update.item.displayVersion))
                            .font(.subheadline.weight(.semibold))
                        Text(model.localization.format(.updatesCurrent, update.installedVersion))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let minimum = update.item.minimumSystemVersion {
                            Text(model.localization.format(.updatesMinimumSystem, minimum))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        if model.canUseSparkleUpdater {
                            Button(model.localization[.updatesInstall]) {
                                model.checkForAppUpdateWithSparkle()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        HStack(spacing: 8) {
                            Button(model.localization[.actionOpenPage]) {
                                NSWorkspace.shared.open(update.item.downloadURL)
                            }
                            if let notes = update.item.releaseNotesURL {
                                Button(model.localization[.actionShowLog]) {
                                    NSWorkspace.shared.open(notes)
                                }
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            } else {
                Text(model.localization[.updatesNoUpdates])
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
        }
    }

    private var componentUpdatesPanel: some View {
        Panel(title: model.localization[.updatesComponents]) {
            if let plan = model.updatePlan {
                if plan.updates.isEmpty && plan.blocked.isEmpty {
                    Text(model.localization[.updatesNoUpdates])
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                VStack(spacing: 10) {
                    ForEach(plan.updates) { planned in
                        UpdateRow(model: model, planned: planned)
                    }
                    ForEach(plan.blocked) { blocked in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(blocked.update.id).font(.subheadline.weight(.semibold))
                                Text("\(blocked.update.version)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(model.localization[.updatesBlocked])
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                            ForEach(blocked.reasons, id: \.self) { reason in
                                Text("• \(reason)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(10)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            } else {
                Text(model.localization[.updatesCheck])
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
        }
    }

    private var backupsPanel: some View {
        Panel(
            title: model.localization[.updatesBackups]
        ) {
            Button(model.localization[.updatesBackupNow]) {
                Task { await model.createBackup() }
            }
            .buttonStyle(.bordered)
        } content: {
            if model.backups.isEmpty {
                Text(model.localization[.updatesNoBackups])
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                VStack(spacing: 8) {
                    ForEach(model.backups) { record in
                        HStack(spacing: 12) {
                            Image(systemName: "archivebox")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.displayName)
                                    .font(.subheadline.weight(.medium))
                                Text("\(record.components.map(\.id).joined(separator: ", ")) · \(byteText(record.sizeBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button(model.localization[.actionRestore]) {
                                pendingRestore = record
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private var journalPanel: some View {
        Panel(title: model.localization[.updatesJournal]) {
            if model.updateJournal.isEmpty {
                Text(model.localization[.updatesNoJournal])
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                VStack(spacing: 8) {
                    ForEach(model.updateJournal) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: symbol(for: entry.result))
                                .foregroundStyle(color(for: entry.result))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(entry.componentID) \(entry.fromVersion ?? "?") → \(entry.toVersion ?? "?")")
                                    .font(.subheadline.monospaced())
                                if let message = entry.message {
                                    Text(message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(entry.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let path = entry.logPath,
                                   entry.result != .success {
                                    Button(model.localization[.updatesOpenLog]) {
                                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                }
                            }
                        }
                        .padding(10)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private func symbol(for result: UpdateResult) -> String {
        switch result {
        case .success: "checkmark.circle.fill"
        case .rolledBack: "arrow.uturn.backward.circle.fill"
        case .failed: "xmark.circle.fill"
        case .skipped: "minus.circle.fill"
        }
    }

    private func color(for result: UpdateResult) -> Color {
        switch result {
        case .success: .green
        case .rolledBack: .orange
        case .failed: .red
        case .skipped: .secondary
        }
    }

    private func byteText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

private struct UpdateRow: View {
    @Bindable var model: AppModel
    let planned: PlannedUpdate

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title3)
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 3) {
                Text(planned.update.id).font(.subheadline.weight(.semibold))
                Text("\(planned.fromVersion) → \(planned.update.version)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if !planned.update.requires.isEmpty {
                    Text(
                        model.localization.format(
                            .updatesRequires,
                            planned.update.requires
                                .map { "\($0.key) \($0.value)" }
                                .sorted()
                                .joined(separator: ", ")
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.updatingComponents.contains(planned.id) {
                ProgressView().controlSize(.small)
                Text(model.localization[.updatesInstalling])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button(model.localization[.updatesInstall]) {
                    Task { await model.install(planned) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }
}
