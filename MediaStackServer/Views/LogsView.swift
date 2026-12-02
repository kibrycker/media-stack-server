import SwiftUI

struct LogsView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            content
        }
        .navigationTitle(model.localization[.logsTitle])
        .task {
            if model.logComponent == nil {
                model.logComponent = model.components.first?.componentID
            }
            if model.logEntries.isEmpty {
                model.loadLogs()
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Picker(model.localization[.logsComponent], selection: $model.logComponent) {
                    Text(model.localization[.logsChoose]).tag(Optional<ComponentID>.none)
                    ForEach(model.components) { manifest in
                        Text(manifest.displayName).tag(Optional(manifest.componentID))
                    }
                }
                .frame(maxWidth: 240)

                TextField(model.localization[.logsSearch], text: $model.logSearch)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.loadLogs() }
                Button {
                    model.loadLogs()
                } label: {
                    Label(model.localization[.actionRefresh], systemImage: "arrow.clockwise")
                }
                .disabled(model.logComponent == nil)
            }

            HStack(spacing: 8) {
                ForEach(LogLevel.allCases, id: \.self) { level in
                    LevelChip(
                        level: level,
                        isOn: model.logLevels.contains(level)
                    ) {
                        model.toggleLevel(level)
                    }
                }
                Divider().frame(height: 16)
                Toggle(isOn: Binding(
                    get: { model.logFollow },
                    set: { _ in model.toggleFollow() }
                )) {
                    Label(model.localization[.logsFollow], systemImage: "dot.radiowaves.left.and.right")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(model.logComponent == nil)

                Spacer()
                if model.logsLoading {
                    ProgressView().controlSize(.small)
                }
                Text(model.localization.format(.logsLines, model.logEntries.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        if model.logComponent == nil {
            ContentUnavailableView(
                model.localization[.logsChoose],
                systemImage: "text.alignleft"
            )
        } else if model.logEntries.isEmpty {
            ContentUnavailableView(
                model.localization[.logsEmpty],
                systemImage: "text.alignleft"
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.logEntries) { entry in
                            LogLine(entry: entry)
                                .id(entry.id)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .background(.background)
                .onChange(of: model.logEntries.count) { _, _ in
                    guard model.logFollow, let last = model.logEntries.last else { return }
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }
}

private struct LogLine: View {
    let entry: LogEntry

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(String(entry.lineNumber))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(minWidth: 42, alignment: .trailing)
            if !entry.timestampText.isEmpty {
                Text(entry.timestampText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Text(entry.text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 1.5)
        .background(background)
    }

    private var color: Color {
        switch entry.level {
        case .error: .red
        case .warning: .orange
        case .info: .primary
        case .debug: .secondary
        case .none: .primary
        }
    }

    private var background: Color {
        switch entry.level {
        case .error: .red.opacity(0.06)
        case .warning: .orange.opacity(0.05)
        default: .clear
        }
    }
}
