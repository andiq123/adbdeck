import SwiftUI

struct AppsView: View {
    @Bindable var session: DeviceSession
    @State private var query = ""
    @State private var pending: AppConfirmation?
    @State private var cloned: ClonedApp?

    private var filtered: [DeviceApp] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return session.sortedApps }
        return session.sortedApps.filter { $0.displayName.localizedCaseInsensitiveContains(text) || $0.packageName.localizedCaseInsensitiveContains(text) }
    }

    private var running: DeviceApp? {
        guard let package = session.foregroundPackage else { return nil }
        return filtered.first { $0.packageName == package }
    }

    private var summary: String {
        let apps = filtered
        let total = apps.count == session.apps.count ? session.appsStorageTotal : apps.compactMap(\.storage?.total).reduce(0, +)
        return total > 0 ? "\(apps.count) apps · \(total.bytes)" : "\(apps.count) apps"
    }

    var body: some View {
        List {
            if let running {
                Section("Running") { row(running) }
            }
            Section {
                ForEach(filtered) { row($0) }
            } header: {
                if !filtered.isEmpty { Text(session.showSystemApps ? "All Apps" : "Installed Apps") }
            } footer: {
                if !filtered.isEmpty { Text(summary) }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if session.apps.isEmpty {
                if session.isLoadingApps {
                    ProgressView("Loading Apps…")
                } else {
                    ContentUnavailableView("No Apps", systemImage: "square.grid.3x3", description: Text("Pull to refresh or install an APK."))
                }
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, prompt: "Name or package")
        .refreshable { await session.loadApps() }
        .task { if session.apps.isEmpty { await session.loadApps() } }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { InstallButton(session: session) }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort By", selection: $session.appSort) {
                        ForEach(AppSort.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) }
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Toggle(isOn: $session.showSystemApps) { Label("Show System Apps", systemImage: "gearshape.2") }
            }
        }
        .appConfirmation($pending, session: session)
        .appShareSheet($cloned)
        .sensoryFeedback(.success, trigger: session.toast) { _, new in new != nil }
    }

    private func row(_ app: DeviceApp) -> some View {
        NavigationLink {
            AppDetailView(session: session, app: app)
        } label: {
            AppRow(app: app, session: session)
        }
        .swipeActions(edge: .leading) {
            Button { Task { await session.launch(app) } } label: { Label("Open", systemImage: "play.fill") }
                .tint(.green)
                .disabled(session.isBusy)
        }
        .swipeActions(edge: .trailing) {
            Group {
                if !app.isSystem {
                    Button(role: .destructive) { pending = .uninstall(app) } label: { Label("Uninstall", systemImage: "trash") }
                }
                Button { Task { await session.forceStop(app) } } label: { Label("Force Stop", systemImage: "stop.fill") }
                    .tint(.orange)
            }
            .disabled(session.isBusy)
        }
        .contextMenu {
            Group { contextActions(app) }.disabled(session.isBusy)
        }
    }

    @ViewBuilder private func contextActions(_ app: DeviceApp) -> some View {
        Button { Task { await session.launch(app) } } label: { Label("Open", systemImage: "play") }
        Button { Task { await session.forceStop(app) } } label: { Label("Force Stop", systemImage: "stop") }
        Button { Task { cloned = await session.clone(app).map(ClonedApp.init) } } label: { Label("Clone App", systemImage: "square.and.arrow.up") }
        Divider()
        Button { Task { await session.clearCache(app) } } label: { Label("Clear Cache", systemImage: "sparkles") }
        Button(role: .destructive) { pending = .clearData(app) } label: { Label("Clear Data…", systemImage: "eraser") }
        Divider()
        if app.isSystem {
            if app.isEnabled {
                Button(role: .destructive) { pending = .disable(app) } label: { Label("Disable…", systemImage: "nosign") }
            } else {
                Button { Task { await session.setEnabled(app, true) } } label: { Label("Enable", systemImage: "checkmark.circle") }
            }
        } else {
            Button(role: .destructive) { pending = .uninstall(app) } label: { Label("Uninstall…", systemImage: "trash") }
        }
    }
}

private struct AppRow: View {
    let app: DeviceApp
    let session: DeviceSession

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: app.symbol, color: app.tint, size: 36)
                .opacity(app.isEnabled ? 1 : 0.45)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.displayName).font(.body.weight(.medium)).lineLimit(1)
                    AppBadges(app: app, session: session)
                }
                Text(app.packageName).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            trailing
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var trailing: some View {
        switch session.appSort {
        case .installed: date(app.installedAt)
        case .updated: date(app.updatedAt)
        case .name, .size:
            if let storage = app.storage { Text(storage.isEstimate ? "~\(storage.total.bytes)" : storage.total.bytes) }
        }
    }

    @ViewBuilder private func date(_ value: Date?) -> some View {
        if let value { Text(value, format: .relative(presentation: .named)) }
    }
}
