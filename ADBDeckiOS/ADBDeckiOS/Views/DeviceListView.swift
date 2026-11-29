import SwiftUI

struct DeviceListView: View {
    @Environment(DeviceStore.self) private var store
    @State private var isAdding = false

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selection) {
            ForEach(store.sortedDevices) { device in
                DeviceListRow(device: device, state: store.state(for: device))
                    .tag(device.id)
                    .swipeActions {
                        Button("Forget", systemImage: "trash", role: .destructive) { store.forget(device.id) }
                        if store.state(for: device) == .connected {
                            Button("Disconnect", systemImage: "bolt.horizontal.circle") { store.disconnect(device.id) }
                                .tint(.orange)
                        }
                    }
                    .contextMenu {
                        if store.state(for: device) == .connected {
                            Button("Disconnect", systemImage: "bolt.horizontal.circle") { store.disconnect(device.id) }
                        } else {
                            Button("Connect", systemImage: "bolt.horizontal") { Task { await store.connect(device.id) } }
                        }
                        Button("Forget", systemImage: "trash", role: .destructive) { store.forget(device.id) }
                    }
            }
        }
        .overlay {
            if store.devices.isEmpty {
                if store.isScanning {
                    ContentUnavailableView {
                        Label("Searching…", systemImage: "antenna.radiowaves.left.and.right")
                    } description: {
                        Text("Looking for Android devices on your Wi-Fi.")
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Devices Found", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("Make sure your device is on the same Wi-Fi network with ADB debugging turned on, and that ADB Deck is allowed Local Network access in Settings › Privacy & Security.")
                    } actions: {
                        Button("Add by IP Address") { isAdding = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .refreshable { await store.scan() }
        .navigationTitle("Devices")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if store.isScanning {
                    ProgressView()
                } else {
                    Button("Scan", systemImage: "arrow.clockwise") { Task { await store.scan() } }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Add Device", systemImage: "plus") { isAdding = true }
            }
        }
        .sheet(isPresented: $isAdding) { DeviceListAddSheet() }
    }
}

private struct DeviceListRow: View {
    let device: DeviceRecord
    let state: ConnectionState

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: device.kind.symbol, color: device.kind.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName).font(.body.weight(.semibold)).lineLimit(1)
                Text(device.authorized ? device.typeLabel : device.subtitle)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(state.color).frame(width: 7, height: 7)
                    Text(state.label).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .animation(.snappy, value: state)
    }
}

private struct DeviceListAddSheet: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @FocusState private var focused: Bool

    private var isValid: Bool { ADBEndpoint(address) != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("192.168.1.20 or 192.168.1.20:5555", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .onSubmit(add)
                } header: {
                    Text("IP Address")
                } footer: {
                    Text("Port 5555 is used when none is given.")
                }
                Section("Turn On ADB") {
                    help("Fire TV", "flame.fill", .orange, "Settings › My Fire TV › Developer options › ADB debugging.")
                    help("Android TV / Google TV", "tv.fill", .blue, "Developer options › Network debugging (or USB debugging). Uses port 5555.")
                    help("Phones & Tablets", "iphone", .teal, "Run `adb tcpip 5555` once from a computer. Android 11+ wireless-debugging pairing isn't supported yet.")
                }
            }
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: add).disabled(!isValid)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func help(_ title: String, _ symbol: String, _ color: Color, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: symbol, color: color, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func add() {
        guard isValid else { return }
        dismiss()
        Task { await store.add(address: address) }
    }
}
