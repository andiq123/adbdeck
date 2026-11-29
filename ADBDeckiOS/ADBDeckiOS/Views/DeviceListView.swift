import Network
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
    enum Mode: String, CaseIterable { case address = "IP Address", pair = "Pair with Code" }

    @Environment(DeviceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var mode = Mode.address
    @State private var address = ""
    @State private var pairingAddress = ""
    @State private var pairingService: WirelessDiscovery.Service?
    @State private var code = ""
    @State private var connectPort = ""
    @State private var isPairing = false
    @State private var pairingError: String?
    @FocusState private var focused: Bool

    private var isValid: Bool {
        switch mode {
        case .address: ADBEndpoint(address) != nil
        case .pair: pairingEndpoint != nil && code.filter(\.isNumber).count == 6 && (connectPort.isEmpty || UInt16(connectPort) != nil)
        }
    }

    private var pairingEndpoint: NWEndpoint? {
        if let pairingService { return pairingService.endpoint }
        guard pairingAddress.contains(":"), let endpoint = ADBEndpoint(pairingAddress), let port = NWEndpoint.Port(rawValue: endpoint.port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(endpoint.host), port: port)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Method", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                switch mode {
                case .address: addressSections
                case .pair: pairSections
                }
            }
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isPairing {
                        ProgressView()
                    } else {
                        Button(mode == .address ? "Connect" : "Pair", action: submit).disabled(!isValid)
                    }
                }
            }
            .onAppear { focused = true }
            .interactiveDismissDisabled(isPairing)
        }
    }

    @ViewBuilder private var addressSections: some View {
        Section {
            TextField("192.168.1.20 or 192.168.1.20:5555", text: $address)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .onSubmit(submit)
        } header: {
            Text("IP Address")
        } footer: {
            Text("Port 5555 is used when none is given.")
        }
        Section("Turn On ADB") {
            help("Fire TV", "flame.fill", .orange, "Settings › My Fire TV › Developer options › ADB debugging.")
            help("Android TV / Google TV", "tv.fill", .blue, "Developer options › Network debugging (or USB debugging). Uses port 5555.")
            help("Phones & Tablets (Android 11+)", "iphone", .teal, "Developer options › Wireless debugging, then use Pair with Code.")
        }
    }

    @ViewBuilder private var pairSections: some View {
        if !store.wireless.pairingServices.isEmpty {
            Section("Ready to Pair") {
                ForEach(store.wireless.pairingServices) { service in
                    Button {
                        pairingService = pairingService == service ? nil : service
                    } label: {
                        HStack {
                            Label(service.name, systemImage: "iphone.radiowaves.left.and.right")
                            Spacer()
                            if pairingService == service { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
        Section {
            if pairingService == nil {
                TextField("192.168.1.20:37123", text: $pairingAddress)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            TextField("Wi-Fi pairing code", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.body.monospacedDigit())
                .focused($focused)
        } header: {
            Text("Pairing")
        } footer: {
            Text("On the device: Developer options › Wireless debugging › Pair device with pairing code. Enter the IP address & port and the 6-digit code it shows.")
        }
        Section {
            TextField("Optional", text: $connectPort)
                .keyboardType(.numberPad)
        } header: {
            Text("Connect Port")
        } footer: {
            Text("The port under Wireless debugging › IP address & Port. Leave empty to find it automatically.")
        }
        if let pairingError {
            Section { Label(pairingError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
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

    private func submit() {
        guard isValid else { return }
        switch mode {
        case .address:
            dismiss()
            Task { await store.add(address: address) }
        case .pair:
            guard let pairingEndpoint else { return }
            isPairing = true
            pairingError = nil
            Task {
                defer { isPairing = false }
                do {
                    try await store.pair(service: pairingEndpoint, code: code, connectPort: UInt16(connectPort))
                    dismiss()
                } catch {
                    pairingError = error.localizedDescription
                }
            }
        }
    }
}
