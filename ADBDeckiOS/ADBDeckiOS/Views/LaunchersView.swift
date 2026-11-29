import SwiftUI

struct LaunchersView: View {
    let session: DeviceSession
    @State private var pendingKeep: DeviceLauncher?
    @State private var confirmRestore = false
    @State private var showFallbacks = false
    @State private var feedback = 0

    private var regular: [DeviceLauncher] { session.launchers.filter { !$0.isFallback } }
    private var fallbacks: [DeviceLauncher] { session.launchers.filter(\.isFallback) }
    private var supportsKeep: Bool { session.device.kind.supportsPersistentHome }

    private func name(for component: String?) -> String? {
        guard let component else { return nil }
        if let launcher = session.launchers.first(where: { $0.component == component }) { return launcher.name }
        let package = String(component.split(separator: "/").first ?? "")
        return session.launchers.first(where: { $0.packageName == package })?.name ?? package
    }

    var body: some View {
        List {
            Section { homeCard }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

            if regular.isEmpty {
                Section {
                    if session.isLoadingLaunchers {
                        HStack { Spacer(); ProgressView("Looking for launchers…"); Spacer() }
                            .padding(.vertical, 24)
                    } else {
                        ContentUnavailableView("No Launchers Found", systemImage: "house.slash",
                                               description: Text("Install a launcher APK below, then pull to refresh."))
                    }
                }
            } else {
                Section {
                    ForEach(regular) { LauncherRow(session: session, launcher: $0, supportsKeep: supportsKeep, onKeep: { pendingKeep = $0 }, onSet: set) }
                } header: {
                    Text("Installed Launchers")
                } footer: {
                    if supportsKeep {
                        Text("“Keep as Home” installs a tiny ADB Deck accessibility helper that sends the Home button to your launcher. It's needed on Fire TV, where Amazon locks the default Home, and keeps working after you disconnect.")
                    }
                }
            }

            if !fallbacks.isEmpty {
                Section {
                    DisclosureGroup("System fallbacks (\(fallbacks.count))", isExpanded: $showFallbacks) {
                        ForEach(fallbacks) { LauncherRow(session: session, launcher: $0, supportsKeep: false, onKeep: { _ in }, onSet: set) }
                    }
                } footer: {
                    Text("Placeholder activities Android uses while booting or recovering. You normally don't need these.")
                }
            }

            Section {
                InstallButton(session: session, title: "Install Launcher APK")
            } header: {
                Text("Get a Launcher")
            } footer: {
                Text("Popular TV launchers: Projectivy Launcher, FLauncher, Wolf Launcher and ATV Launcher. Download the APK to Files, then install it here.")
            }
        }
        .listStyle(.insetGrouped)
        .disabled(session.isBusy)
        .task { await session.loadLaunchers() }
        .refreshable { await session.loadLaunchers() }
        .sensoryFeedback(.success, trigger: feedback)
        .confirmationDialog("Restore the original Home?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore Original Home", role: .destructive) {
                Task { await session.restoreStockHome(); if session.error == nil { feedback += 1 } }
            }
        } message: {
            Text("The ADB Deck helper stops redirecting the Home button and the device's original Home comes back.")
        }
        .alert("Keep as Home?", isPresented: Binding(get: { pendingKeep != nil }, set: { if !$0 { pendingKeep = nil } }), presenting: pendingKeep) { launcher in
            Button("Cancel", role: .cancel) {}
            Button("Keep as Home") {
                Task { await session.keepAsHome(launcher); if session.error == nil { feedback += 1 } }
            }
        } message: { launcher in
            Text("ADB Deck installs a tiny accessibility helper that opens \(launcher.name) whenever Home is pressed. It keeps working after your phone disconnects and after restarts. The original Home app is never removed.")
        }
    }

    private func set(_ launcher: DeviceLauncher) {
        Task { await session.setDefault(launcher); if session.error == nil { feedback += 1 } }
    }

    private var homeCard: some View {
        Card {
            HStack(spacing: 12) {
                IconTile(symbol: "house.fill", color: .green, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Current Home").font(.caption).foregroundStyle(.secondary)
                    Text(name(for: session.currentLauncher) ?? (session.isLoadingLaunchers ? "Checking…" : "Unknown"))
                        .font(.headline)
                }
                Spacer()
                if session.isLoadingLaunchers { ProgressView() }
            }
            Text("The Home app opens when you press Home on the remote or device. Pick any installed launcher below to replace it.")
                .font(.subheadline).foregroundStyle(.secondary)
            if let persistent = session.persistentLauncher {
                Divider()
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(name(for: persistent) ?? persistent) kept as Home by ADB Deck helper").font(.subheadline.weight(.semibold))
                        Text("Works without your phone, even after restarts.").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
                }
                Button(role: .destructive) { confirmRestore = true } label: {
                    Label("Restore Original Home", systemImage: "arrow.uturn.backward")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

private struct LauncherRow: View {
    let session: DeviceSession
    let launcher: DeviceLauncher
    let supportsKeep: Bool
    let onKeep: (DeviceLauncher) -> Void
    let onSet: (DeviceLauncher) -> Void

    private var isCurrent: Bool { launcher.component == session.currentLauncher }
    private var isKept: Bool { launcher.component == session.persistentLauncher }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                IconTile(symbol: launcher.isStock ? "house.fill" : "square.grid.2x2.fill",
                         color: launcher.isStock ? .gray : (isCurrent ? .green : .indigo))
                VStack(alignment: .leading, spacing: 3) {
                    Text(launcher.name).font(.body.weight(.semibold)).lineLimit(1)
                    Text(launcher.packageName).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if isCurrent || launcher.isStock || isKept {
                        HStack(spacing: 4) {
                            if isCurrent { LauncherBadge(text: "Current", color: .green) }
                            if isKept { LauncherBadge(text: "Kept as Home", color: .blue) }
                            if launcher.isStock { LauncherBadge(text: "Stock", color: .gray) }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            if !isCurrent || (supportsKeep && !isKept && !launcher.isStock) {
                HStack(spacing: 8) {
                    if !isCurrent {
                        Button { onSet(launcher) } label: { Label("Set as Default", systemImage: "checkmark.circle") }
                            .buttonStyle(.bordered)
                    }
                    if supportsKeep && !isKept && !launcher.isStock {
                        Button { onKeep(launcher) } label: { Label("Keep as Home", systemImage: "lock.shield") }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if !isCurrent { Button { onSet(launcher) } label: { Label("Set as Default", systemImage: "checkmark.circle") } }
            if supportsKeep && !isKept { Button { onKeep(launcher) } label: { Label("Keep as Home", systemImage: "lock.shield") } }
            Button { UIPasteboard.general.string = launcher.packageName } label: { Label("Copy Package Name", systemImage: "doc.on.doc") }
        }
    }
}

private struct LauncherBadge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
}
