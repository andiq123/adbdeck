import SwiftUI
import UIKit

struct RemoteView: View {
    let session: DeviceSession
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var presses = 0
    @State private var text = ""
    @State private var live = false
    @State private var tapMarker: CGPoint?
    @FocusState private var typing: Bool

    var body: some View {
        ScrollView {
            Group {
                if sizeClass == .regular {
                    HStack(alignment: .top, spacing: 24) {
                        remote.frame(maxWidth: 400)
                        VStack(spacing: 16) {
                            typeCard
                            screenCard
                        }
                    }
                } else {
                    VStack(spacing: 16) {
                        remote
                        typeCard
                        screenCard
                    }
                }
            }
            .padding()
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemGroupedBackground))
        .sensoryFeedback(.impact, trigger: presses)
        .task(id: live) {
            guard live else { return }
            while !Task.isCancelled {
                // Stop on the first failure instead of raising a new error alert every cycle.
                guard await session.captureScreen() else { live = false; return }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func press(_ key: RemoteKey) {
        presses += 1
        Task { await session.send(key) }
    }

    // MARK: Remote

    private var remote: some View {
        VStack(spacing: 22) {
            HStack(spacing: 14) {
                RoundKey(symbol: "power", tint: .white, fill: .red, diameter: 46) { press(.power) }
                    .accessibilityLabel("Power")
                Spacer()
                RoundKey(symbol: "square.stack", diameter: 40) { press(.recents) }.accessibilityLabel("Recent apps")
                RoundKey(symbol: "gearshape.fill", diameter: 40) { press(.settings) }.accessibilityLabel("Settings")
                RoundKey(symbol: "magnifyingglass", diameter: 40) { press(.search) }.accessibilityLabel("Search")
            }

            DPad(size: sizeClass == .regular ? 270 : 250, press: press)

            HStack(spacing: 28) {
                RoundKey(symbol: "chevron.backward", title: "Back") { press(.back) }
                RoundKey(symbol: "house.fill", title: "Home") { press(.home) }
                RoundKey(symbol: "line.3.horizontal", title: "Menu") { press(.menu) }
            }

            HStack(alignment: .center, spacing: 22) {
                RockerKey(top: ("plus", .volumeUp), bottom: ("minus", .volumeDown), label: "Volume", press: press)
                VStack(spacing: 16) {
                    HStack(spacing: 14) {
                        RoundKey(symbol: "backward.fill", diameter: 50) { press(.rewind) }.accessibilityLabel("Rewind")
                        RoundKey(symbol: "playpause.fill", tint: .white, fill: .accentColor, diameter: 58) { press(.playPause) }
                            .accessibilityLabel("Play or pause")
                        RoundKey(symbol: "forward.fill", diameter: 50) { press(.forward) }.accessibilityLabel("Fast forward")
                    }
                    RoundKey(symbol: "speaker.slash.fill", title: "Mute", diameter: 44) { press(.mute) }
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground).gradient)
                .shadow(color: .black.opacity(0.08), radius: 12, y: 6)
        )
    }

    // MARK: Text

    private var typeCard: some View {
        Card {
            Label("Type", systemImage: "keyboard").font(.headline)
            HStack(spacing: 10) {
                TextField("Text to send", text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .focused($typing)
                    .onSubmit(sendText)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Button(action: sendText) {
                    Image(systemName: "paperplane.fill").font(.body.weight(.semibold)).frame(width: 44, height: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .disabled(text.isEmpty)
                .accessibilityLabel("Send text")
            }
        }
    }

    private func sendText() {
        let value = text
        guard !value.isEmpty else { return }
        text = ""
        presses += 1
        Task { await session.sendText(value) }
    }

    // MARK: Screen

    private var screenCard: some View {
        Card {
            HStack {
                Label("Screen", systemImage: "rectangle.on.rectangle").font(.headline)
                Spacer()
                Toggle("Live", isOn: $live).toggleStyle(.switch).fixedSize()
            }
            Button {
                Task { await session.captureScreen() }
            } label: {
                HStack {
                    if session.isCapturing { ProgressView().controlSize(.small) } else { Image(systemName: "camera.viewfinder") }
                    Text("Capture Screen")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(session.isCapturing)

            if let image = session.screenshot {
                screenshot(image)
                Text("Tap the image to tap the device screen.").font(.caption).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("No Capture Yet", systemImage: "photo",
                                       description: Text("Capture the screen to see it here and tap to control it."))
                    .frame(maxWidth: .infinity, minHeight: 160)
            }
        }
    }

    private func screenshot(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: 480)
            .overlay {
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        Color.clear
                        if let tapMarker {
                            Circle()
                                .stroke(Color.accentColor, lineWidth: 3)
                                .frame(width: 36, height: 36)
                                .position(tapMarker)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .local) { location in
                        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
                        guard let point = Self.pixelPoint(for: location, in: proxy.size, imagePixels: pixels) else { return }
                        presses += 1
                        withAnimation(.snappy) { tapMarker = location }
                        Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            withAnimation(.easeOut) { if tapMarker == location { tapMarker = nil } }
                        }
                        Task { await session.tap(x: Int(point.x), y: Int(point.y)) }
                    }
                }
            }
    }

    /// Maps a tap in an aspect-fit container to image pixel coordinates; nil when the tap lands in the letterbox.
    static func pixelPoint(for location: CGPoint, in container: CGSize, imagePixels: CGSize) -> CGPoint? {
        guard container.width > 0, container.height > 0, imagePixels.width > 0, imagePixels.height > 0 else { return nil }
        let fitsWidth = container.width / imagePixels.width <= container.height / imagePixels.height
        let shown = fitsWidth
            ? CGSize(width: container.width, height: container.width * imagePixels.height / imagePixels.width)
            : CGSize(width: container.height * imagePixels.width / imagePixels.height, height: container.height)
        let x = (location.x - (container.width - shown.width) / 2) * imagePixels.width / shown.width
        let y = (location.y - (container.height - shown.height) / 2) * imagePixels.height / shown.height
        guard x >= 0, y >= 0, x < imagePixels.width, y < imagePixels.height else { return nil }
        return CGPoint(x: x.rounded(.down), y: y.rounded(.down))
    }
}
