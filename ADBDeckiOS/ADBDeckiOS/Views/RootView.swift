import SwiftUI

struct RootView: View {
    @Environment(DeviceStore.self) private var store

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            DeviceListView()
        } detail: {
            if let id = store.selection, let device = store.devices.first(where: { $0.id == id }) {
                NavigationStack {
                    DeviceDetailView(device: device)
                }
                .id(id)
            } else {
                ContentUnavailableView("Select a Device", systemImage: "tv.and.mediabox",
                                       description: Text("Pick an Android TV, streaming box, or phone on your network."))
            }
        }
        .alert("Couldn't Connect", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? "")
        }
        .task { await store.scan() }
    }
}

/// Section picker inside a device.
enum DeviceTab: String, CaseIterable, Identifiable {
    case overview = "Overview", apps = "Apps", launchers = "Launchers", remote = "Remote", files = "Files"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .apps: "square.grid.3x3.fill"
        case .launchers: "house.fill"
        case .remote: "av.remote.fill"
        case .files: "folder.fill"
        }
    }
}

struct DeviceDetailView: View {
    @Environment(DeviceStore.self) private var store
    let device: DeviceRecord
    @State private var tab: DeviceTab = .overview

    var body: some View {
        Group {
            if let session = store.session(for: device.id) {
                VStack(spacing: 0) {
                    Picker("Section", selection: $tab) {
                        ForEach(DeviceTab.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    switch tab {
                    case .overview: OverviewView(session: session)
                    case .apps: AppsView(session: session)
                    case .launchers: LaunchersView(session: session)
                    case .remote: RemoteView(session: session)
                    case .files: FilesView(session: session)
                    }
                }
                .overlay(alignment: .bottom) { SessionStatusOverlay(session: session) }
                .alert(session.error?.title ?? "Error", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(session.error?.message ?? "")
                }
            } else {
                ConnectView(device: device)
            }
        }
        .navigationTitle(device.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}
