import SwiftUI

struct ConnectView: View {
    @Environment(DeviceStore.self) private var store
    let device: DeviceRecord

    private var state: ConnectionState { store.state(for: device) }
    private var isWorking: Bool { state == .connecting || state == .awaitingApproval }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    IconTile(symbol: device.kind.symbol, color: device.kind.color, size: 96)
                    Text(device.displayName).font(.title2.bold()).multilineTextAlignment(.center)
                    Text(device.typeLabel).font(.headline).foregroundStyle(.secondary)
                    Text(device.endpoint.id).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Circle().fill(state.color).frame(width: 8, height: 8)
                        Text(state.label).font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                }

                switch state {
                case .awaitingApproval:
                    Card {
                        Label("Approve on Your TV", systemImage: "hand.raised.fill")
                            .font(.headline).foregroundStyle(.orange)
                        Text("Look at your TV and choose **Allow**. Tick **Always allow from this computer** so you won't be asked again.")
                            .font(.subheadline)
                    }
                    .transition(.blurReplace)
                case .offline(let reason?):
                    Card {
                        Label("Couldn't Reach Device", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.red)
                        Text(reason).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .transition(.blurReplace)
                default:
                    EmptyView()
                }

                Button {
                    Task { await store.connect(device.id) }
                } label: {
                    HStack {
                        if isWorking { ProgressView().tint(.white) }
                        Text(isWorking ? state.label : "Connect")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isWorking)
            }
            .frame(maxWidth: 440)
            .padding(24)
            .frame(maxWidth: .infinity)
            .animation(.snappy, value: state)
        }
        .background(Color(.systemGroupedBackground))
        .sensoryFeedback(.warning, trigger: state) { _, new in new == .awaitingApproval }
    }
}
