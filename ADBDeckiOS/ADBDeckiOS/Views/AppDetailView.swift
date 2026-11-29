import SwiftUI

struct AppDetailView: View {
    let session: DeviceSession
    let app: DeviceApp
    @Environment(\.dismiss) private var dismiss
    @State private var pending: AppConfirmation?
    @State private var cloned: ClonedApp?

    private var current: DeviceApp { session.apps.first { $0.packageName == app.packageName } ?? app }
    private var isInstalled: Bool { session.apps.contains { $0.packageName == app.packageName } }

    var body: some View {
        List {
            header
            actions
            info
            storage
            permissions
        }
        .listStyle(.insetGrouped)
        .navigationTitle(current.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task { await session.inspect(current) }
        .refreshable { await session.inspect(current) }
        .appConfirmation($pending, session: session) {
            if !isInstalled { dismiss() }
        }
        .appShareSheet($cloned)
        .sensoryFeedback(.success, trigger: session.toast) { _, new in new != nil }
    }

    private var header: some View {
        Section {
            VStack(spacing: 10) {
                IconTile(symbol: current.symbol, color: current.tint, size: 76)
                    .opacity(current.isEnabled ? 1 : 0.45)
                Text(current.displayName).font(.title2.weight(.bold)).multilineTextAlignment(.center)
                Text(current.packageName).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                AppBadges(app: current, session: session, showsSystem: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowBackground(Color.clear)
        }
    }

    private var actions: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                ActionTile(title: "Open", symbol: "play.fill", color: .green) { Task { await session.launch(current) } }
                    .disabled(!current.isEnabled)
                ActionTile(title: "Force Stop", symbol: "stop.fill", color: .orange) { Task { await session.forceStop(current) } }
                ActionTile(title: "Clone App", symbol: "square.and.arrow.up", color: .indigo) {
                    Task { cloned = await session.clone(current).map(ClonedApp.init) }
                }
                ActionTile(title: "Clear Cache", symbol: "sparkles", color: .blue) { Task { await session.clearCache(current) } }
                ActionTile(title: "Clear Data", symbol: "eraser.fill", color: .purple) { pending = .clearData(current) }
                if current.isSystem {
                    if current.isEnabled {
                        ActionTile(title: "Disable", symbol: "nosign", color: .red) { pending = .disable(current) }
                    } else {
                        ActionTile(title: "Enable", symbol: "checkmark.circle.fill", color: .teal) { Task { await session.setEnabled(current, true) } }
                    }
                } else {
                    ActionTile(title: "Uninstall", symbol: "trash.fill", color: .red) { pending = .uninstall(current) }
                }
            }
            .disabled(session.isBusy)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private var info: some View {
        Section("Details") {
            if let inspection = session.inspection {
                LabeledContent("Version", value: inspection.version.display)
                LabeledContent("Min SDK", value: inspection.minSDK ?? "—")
                LabeledContent("Target SDK", value: inspection.targetSDK ?? "—")
                LabeledContent("State") {
                    Label(inspection.isStopped ? "Stopped" : "Ready", systemImage: inspection.isStopped ? "pause.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(inspection.isStopped ? .orange : .green)
                }
            } else {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }
            LabeledContent("Installed", value: current.installedAt.map(Self.formatted) ?? session.inspection?.installedAt ?? "—")
            LabeledContent("Updated", value: current.updatedAt.map(Self.formatted) ?? "—")
        }
    }

    private var storage: some View {
        let storage = current.storage
        return Section {
            LabeledContent("App", value: storage.map { $0.code.bytes } ?? "—")
            LabeledContent("Data", value: storage.flatMap { $0.isEstimate ? nil : $0.data.bytes } ?? "—")
            LabeledContent("Cache", value: storage.flatMap { $0.isEstimate ? nil : $0.cache.bytes } ?? "—")
            LabeledContent("Total") {
                Text(storage.map { $0.isEstimate ? "~\($0.total.bytes)" : $0.total.bytes } ?? "—").fontWeight(.semibold)
            }
        } header: {
            Text("Storage")
        } footer: {
            if storage?.isEstimate == true {
                Text("Android didn't report data and cache usage for this app, so the total is the size of its APK files.")
            }
        }
    }

    @ViewBuilder private var permissions: some View {
        if let inspection = session.inspection, !inspection.permissions.isEmpty {
            Section {
                ForEach(inspection.permissions) { permission in
                    Toggle(isOn: Binding(get: { permission.granted }, set: { granted in
                        Task { await session.setPermission(permission, granted: granted, for: current) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permission.shortName)
                            Text(permission.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                .disabled(session.isBusy)
            } header: {
                Text("Runtime Permissions")
            } footer: {
                Text("Changes apply immediately. Some apps need a restart to notice.")
            }
        }
    }

    private static func formatted(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct ActionTile: View {
    let title: String
    let symbol: String
    let color: Color
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title3.weight(.semibold))
                Text(title).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(isEnabled ? color : .secondary)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
