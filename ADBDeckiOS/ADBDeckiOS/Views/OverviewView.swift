import SwiftUI

struct OverviewView: View {
    let session: DeviceSession
    @State private var pendingAction: PowerAction?

    private var device: DeviceRecord { session.device }
    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                if let result = session.cleanupResult {
                    OverviewCleanupCard(result: result) { withAnimation(.snappy) { session.cleanupResult = nil } }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let media = session.mediaSession {
                    OverviewNowPlayingCard(session: session, media: media)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                OverviewActivityCard(session: session)
                health
                actions
                power
            }
            .padding()
            .padding(.bottom, 80)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
            .animation(.snappy, value: session.cleanupResult)
            .animation(.smooth, value: session.mediaSession == nil)
        }
        .background(Color(.systemGroupedBackground))
        .refreshable { await session.refreshOverview() }
        .task {
            await session.refreshOverview()
            var tick = 0
            while (try? await Task.sleep(for: .seconds(3))) != nil {
                tick += 1
                await session.loadPerformance()
                if tick.isMultiple(of: 2) {
                    await session.loadActivity()
                    await session.loadMediaSession()
                }
            }
        }
        .sensoryFeedback(.success, trigger: session.cleanupResult) { _, new in new != nil }
        .confirmationDialog(pendingAction?.title ?? "", isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
                            titleVisibility: .visible, presenting: pendingAction) { action in
            Button(action.title, role: .destructive) { Task { await session.perform(action) } }
        } message: { action in
            Text(action.warning)
        }
    }

    private var header: some View {
        Card {
            HStack(spacing: 14) {
                IconTile(symbol: device.kind.symbol, color: device.kind.color, size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.displayName).font(.title3.bold()).lineLimit(2)
                    Text(device.typeLabel).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                if let version = device.androidVersion {
                    row("Android", device.apiLevel.map { "\(version) (API \($0))" } ?? version)
                }
                if let architecture = device.architectureLabel { row("Architecture", architecture) }
                row("Address", device.endpoint.id)
            }
            .font(.subheadline)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).lineLimit(1).truncationMode(.middle)
        }
    }

    private var health: some View {
        Card {
            HStack {
                Text("Health").font(.headline)
                Spacer()
                Label(session.powerState.rawValue, systemImage: session.powerState.symbol)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(session.powerState == .awake ? .orange : .secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 16)], spacing: 16) {
                OverviewMetric(title: "Storage", symbol: "internaldrive.fill", fraction: session.storage?.usedFraction,
                               detail: session.storage.map { "\($0.used.bytes) used · \($0.free.bytes) free" },
                               tint: session.storage?.isLow == true ? .red : .blue)
                OverviewMetric(title: "Memory", symbol: "memorychip.fill", fraction: session.performance?.memoryFraction,
                               detail: session.performance.map { "\($0.memoryUsed.bytes) of \($0.memoryTotal.bytes)" },
                               tint: (session.performance?.memoryFraction ?? 0) > 0.85 ? .red : .purple)
                OverviewMetric(title: "CPU", symbol: "cpu.fill", fraction: session.performance?.cpuFraction,
                               detail: session.performance?.cpuFraction == nil ? "Measuring…" : "Updated every 3 seconds",
                               tint: (session.performance?.cpuFraction ?? 0) > 0.85 ? .red : .green)
            }
        }
    }

    private var actions: some View {
        Card {
            Text("Quick Actions").font(.headline)
            LazyVGrid(columns: columns, spacing: 12) {
                Menu {
                    Button("Clean Up", systemImage: "sparkles") { Task { await session.cleanUp() } }
                    Button("Deep Clean", systemImage: "wand.and.stars") { Task { await session.cleanUp(deep: true) } }
                } label: {
                    OverviewActionLabel(title: "Clean Up", subtitle: "Hold for Deep Clean", symbol: "sparkles", color: .teal)
                } primaryAction: {
                    Task { await session.cleanUp() }
                }
                Button { Task { await session.refreshOverview() } } label: {
                    OverviewActionLabel(title: "Refresh", subtitle: "Storage & status", symbol: "arrow.clockwise", color: .blue)
                }
            }
            .buttonStyle(.plain)
            .disabled(session.isBusy)
        }
    }

    private var power: some View {
        Card {
            Text("Power").font(.headline)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(PowerAction.available(for: device)) { action in
                    Button {
                        if action.disconnects { pendingAction = action } else { Task { await session.perform(action) } }
                    } label: {
                        OverviewActionLabel(title: action.title, subtitle: nil, symbol: action.symbol,
                                            color: action.disconnects ? .red : .indigo)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(session.isBusy)
        }
    }
}

private struct OverviewMetric: View {
    let title: String
    let symbol: String
    let fraction: Double?
    let detail: String?
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
                Spacer()
                Group {
                    if let fraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .contentTransition(.numericText(value: fraction))
                    } else {
                        Text("—")
                    }
                }
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint)
            }
            Gauge(value: fraction ?? 0) { EmptyView() }
                .gaugeStyle(.accessoryLinearCapacity)
                .tint(tint)
            Text(detail ?? "Loading…")
                .font(.caption).foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
        .animation(.smooth, value: fraction)
    }
}

private struct OverviewActionLabel: View {
    let title: String
    let subtitle: String?
    let symbol: String
    let color: Color
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol, color: color, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(isEnabled ? 1 : 0.5)
    }
}

private struct OverviewCleanupCard: View {
    let result: CleanupResult
    let dismiss: () -> Void

    var body: some View {
        Card {
            HStack {
                Label("Cleanup Complete", systemImage: "checkmark.seal.fill")
                    .font(.headline).foregroundStyle(.green)
                Spacer()
                Button("Dismiss", systemImage: "xmark.circle.fill", action: dismiss)
                    .labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary)
                    .buttonStyle(.plain)
            }
            HStack(spacing: 0) {
                stat(result.storageRecovered?.bytes ?? "—", "Storage recovered")
                Divider()
                stat(result.memoryReleased?.bytes ?? "—", "Memory released")
                Divider()
                stat("\(result.appsStopped)", result.appsStopped == 1 ? "App stopped" : "Apps stopped")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func stat(_ value: String, _ title: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}
