import SwiftUI

struct OverviewNowPlayingCard: View {
    let session: DeviceSession
    let media: MediaSessionInfo

    private var app: DeviceApp { DeviceApp(packageName: media.packageName, isSystem: false) }

    var body: some View {
        Card {
            HStack(spacing: 12) {
                IconTile(symbol: app.symbol, color: app.tint, size: 44)
                    .symbolEffect(.pulse, isActive: media.isPlaying)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Now Playing").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(media.title ?? app.displayName).font(.headline).lineLimit(2)
                    Text(media.title == nil ? media.state : "\(app.displayName) · \(media.state)")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        .contentTransition(.opacity)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                control("Rewind", "backward.fill", .rewind)
                control(media.isPlaying ? "Pause" : "Play", media.isPlaying ? "pause.fill" : "play.fill", .playPause)
                    .font(.title)
                control("Fast Forward", "forward.fill", .forward)
            }
            .font(.title3)
            .frame(maxWidth: .infinity)
        }
        .sensoryFeedback(.selection, trigger: media.isPlaying)
    }

    private func control(_ title: String, _ symbol: String, _ key: RemoteKey) -> some View {
        Button {
            Task {
                await session.send(key)
                try? await Task.sleep(for: .milliseconds(400))
                await session.loadMediaSession()
            }
        } label: {
            Image(systemName: symbol)
                .contentTransition(.symbolEffect(.replace))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
    }
}

struct OverviewActivityCard: View {
    let session: DeviceSession

    private static let recentLimit = 8
    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 10)]

    var body: some View {
        Card {
            Text("Activity").font(.headline)
            current
            let recents = session.recentPackages.prefix(Self.recentLimit)
            if !recents.isEmpty {
                Divider()
                Text("Recent Apps").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(recents, id: \.self) { package in recent(app(package)) }
                }
            }
        }
        .disabled(session.isBusy)
    }

    @ViewBuilder
    private var current: some View {
        if let package = session.foregroundPackage {
            let app = app(package)
            HStack(spacing: 12) {
                IconTile(symbol: app.symbol, color: app.tint, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.displayName).font(.body.weight(.semibold)).lineLimit(1)
                    Text(app.packageName).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if package != session.currentLauncherPackage {
                    Button("Home", systemImage: "house.fill") { Task { await session.backgroundCurrentApp() } }
                    Button("Force Stop", systemImage: "stop.fill", role: .destructive) { stop(app) }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .id(package)
            .transition(.opacity)
        } else {
            Label("No app in front", systemImage: "rectangle.dashed")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func recent(_ app: DeviceApp) -> some View {
        Button { open(app) } label: {
            HStack(spacing: 10) {
                IconTile(symbol: app.symbol, color: app.tint, size: 30)
                Text(app.displayName).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.app") { open(app) }
            Button("Force Stop", systemImage: "stop.fill", role: .destructive) { stop(app) }
        }
        .transition(.scale(scale: 0.9).combined(with: .opacity))
    }

    private func app(_ package: String) -> DeviceApp {
        session.apps.first { $0.packageName == package } ?? DeviceApp(packageName: package, isSystem: false)
    }

    private func open(_ app: DeviceApp) {
        Task {
            await session.launch(app)
            try? await Task.sleep(for: .milliseconds(800))
            await session.loadActivity()
        }
    }

    private func stop(_ app: DeviceApp) {
        Task {
            await session.forceStop(app)
            await session.loadActivity()
        }
    }
}
