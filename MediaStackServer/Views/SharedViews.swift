import SwiftUI

/// Небольшой цветной индикатор состояния, общий для всех экранов.
struct StatusDot: View {
    let state: ComponentState

    var color: Color {
        switch state {
        case .running: .green
        case .starting, .stopping: .orange
        case .crashed: .red
        case .unavailable: .gray
        case .disabled, .stopped: .secondary
        }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .overlay(Circle().stroke(.black.opacity(0.08), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

struct ComponentStateBadge: View {
    let state: ComponentState
    let localization: Localization

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(state: state)
            Text(localization[key])
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .accessibilityLabel(Text(localization[key]))
    }

    private var key: L10nKey {
        switch state {
        case .disabled: .stateDisabled
        case .stopped: .stateStopped
        case .starting: .stateStarting
        case .running: .stateRunning
        case .stopping: .stateStopping
        case .crashed: .stateCrashed
        case .unavailable: .stateUnavailable
        }
    }
}

struct IntegrationStateBadge: View {
    let state: IntegrationState
    let localization: Localization

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .labelStyle(.titleAndIcon)
    }

    private var text: String {
        switch state {
        case .ok: localization[.integrationsOk]
        case .broken: localization[.integrationsBroken]
        case .unknown: localization[.integrationsUnknown]
        }
    }

    private var symbol: String {
        switch state {
        case .ok: "checkmark.circle.fill"
        case .broken: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle"
        }
    }

    private var color: Color {
        switch state {
        case .ok: .green
        case .broken: .orange
        case .unknown: .secondary
        }
    }
}

/// Карточка с заголовком и необязательным содержимым справа.
struct Panel<Content: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                trailing
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        )
    }
}

extension Panel where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: title, subtitle: subtitle, content: content) {
            EmptyView()
        }
    }
}

extension Panel {
    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
        self.trailing = trailing()
    }
}

struct LevelChip: View {
    let level: LogLevel
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (isOn ? color.opacity(0.22) : Color.secondary.opacity(0.12)),
                    in: Capsule()
                )
                .foregroundStyle(isOn ? color : .secondary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var title: String {
        switch level {
        case .error: "ERROR"
        case .warning: "WARN"
        case .info: "INFO"
        case .debug: "DEBUG"
        }
    }

    private var color: Color {
        switch level {
        case .error: .red
        case .warning: .orange
        case .info: .blue
        case .debug: .secondary
        }
    }
}

struct NoticeBanner: View {
    let notice: AppModel.Notice
    let closeLabel: String
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(color)
            Text(notice.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(closeLabel))
        }
        .padding(12)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(color.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var symbol: String {
        switch notice.kind {
        case .success: "checkmark.circle.fill"
        case .error: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    private var color: Color {
        switch notice.kind {
        case .success: .green
        case .error: .red
        case .info: .blue
        }
    }
}
