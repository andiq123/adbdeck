import SwiftUI

/// Button that reports press state; with `repeats`, holding it fires `action` every 0.15 s after a short delay.
/// A plain tap fires once on release, so a scroll that starts on a key never sends anything.
struct KeyButton<Label: View>: View {
    var repeats = false
    let action: () -> Void
    @ViewBuilder let label: (Bool) -> Label
    @State private var repeatTask: Task<Void, Never>?
    @State private var didRepeat = false

    var body: some View {
        Button {
            if !didRepeat { action() }
            didRepeat = false
        } label: { EmptyView() }
        .buttonStyle(PressReportingStyle(label: label) { pressed in
            repeatTask?.cancel()
            repeatTask = nil
            guard pressed, repeats else { return }
            didRepeat = false
            repeatTask = Task {
                try? await Task.sleep(for: .milliseconds(400))
                while !Task.isCancelled {
                    didRepeat = true
                    action()
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        })
        .onDisappear { repeatTask?.cancel() }
    }
}

private struct PressReportingStyle<L: View>: ButtonStyle {
    let label: (Bool) -> L
    let onPress: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        label(configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in onPress(pressed) }
    }
}

/// Round key with an SF Symbol and optional caption.
struct RoundKey: View {
    let symbol: String
    var title: String?
    var tint: Color = .primary
    var fill: Color = Color(.systemGray5)
    var diameter: CGFloat = 56
    var repeats = false
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            KeyButton(repeats: repeats, action: action) { pressed in
                Image(systemName: symbol)
                    .font(.system(size: diameter * 0.36, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: diameter, height: diameter)
                    .background(Circle().fill(pressed ? Color.accentColor.opacity(0.25) : fill))
                    .overlay(Circle().strokeBorder(.white.opacity(0.08)))
                    .shadow(color: .black.opacity(pressed ? 0 : 0.12), radius: 3, y: 2)
                    .scaleEffect(pressed ? 0.92 : 1)
                    .animation(.snappy(duration: 0.15), value: pressed)
                    .contentShape(Circle())
            }
            .accessibilityLabel(title ?? symbol)
            if let title {
                Text(title).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            }
        }
    }
}

enum DPadDirection: CaseIterable, Identifiable {
    case up, right, down, left
    var id: Self { self }

    var key: RemoteKey {
        switch self {
        case .up: .up
        case .right: .right
        case .down: .down
        case .left: .left
        }
    }

    var degrees: Double {
        switch self {
        case .up: -90
        case .right: 0
        case .down: 90
        case .left: 180
        }
    }

    var symbol: String { "chevron.\(self)" }
}

/// One quarter of the D-pad ring, centered on `degrees` (0 = right, -90 = up).
struct RingSegment: Shape {
    let degrees: Double
    var innerRatio: CGFloat = 0.38
    var gap: Double = 3

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = outer * innerRatio
        let start = Angle(degrees: degrees - 45 + gap)
        let end = Angle(degrees: degrees + 45 - gap)
        var path = Path()
        path.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

struct DPad: View {
    var size: CGFloat = 250
    let press: (RemoteKey) -> Void

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(.systemGray6))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
            ForEach(DPadDirection.allCases) { direction in
                let segment = RingSegment(degrees: direction.degrees)
                KeyButton(repeats: true, action: { press(direction.key) }) { pressed in
                    ZStack {
                        segment.fill(pressed ? Color.accentColor.opacity(0.3) : Color(.systemGray5))
                        Image(systemName: direction.symbol)
                            .font(.system(size: size * 0.09, weight: .bold))
                            .foregroundStyle(pressed ? Color.accentColor : .primary)
                            .offset(x: cos(direction.degrees * .pi / 180) * size * 0.345,
                                    y: sin(direction.degrees * .pi / 180) * size * 0.345)
                    }
                    .frame(width: size, height: size)
                    .contentShape(segment)
                    .animation(.snappy(duration: 0.12), value: pressed)
                }
                .accessibilityLabel(String(describing: direction).capitalized)
            }
            KeyButton(action: { press(.select) }) { pressed in
                Text("OK")
                    .font(.system(size: size * 0.09, weight: .bold, design: .rounded))
                    .foregroundStyle(pressed ? .white : .primary)
                    .frame(width: size * 0.32, height: size * 0.32)
                    .background(Circle().fill(pressed ? Color.accentColor : Color(.systemGray4)))
                    .shadow(color: .black.opacity(pressed ? 0 : 0.18), radius: 4, y: 2)
                    .scaleEffect(pressed ? 0.94 : 1)
                    .animation(.snappy(duration: 0.12), value: pressed)
                    .contentShape(Circle())
            }
            .accessibilityLabel("OK")
        }
        .frame(width: size, height: size)
    }
}

/// Vertical-pill rocker used for volume.
struct RockerKey: View {
    let top: (symbol: String, key: RemoteKey)
    let bottom: (symbol: String, key: RemoteKey)
    let label: String
    let press: (RemoteKey) -> Void

    var body: some View {
        VStack(spacing: 6) {
            VStack(spacing: 0) {
                half(top.symbol, top.key, isTop: true)
                Divider().frame(width: 30)
                half(bottom.symbol, bottom.key, isTop: false)
            }
            .background(Capsule().fill(Color(.systemGray5)))
            .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
            Text(label).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    private func half(_ symbol: String, _ key: RemoteKey, isTop: Bool) -> some View {
        let radius: CGFloat = 28
        let shape = UnevenRoundedRectangle(topLeadingRadius: isTop ? radius : 0, bottomLeadingRadius: isTop ? 0 : radius,
                                           bottomTrailingRadius: isTop ? 0 : radius, topTrailingRadius: isTop ? radius : 0)
        return KeyButton(repeats: true, action: { press(key) }) { pressed in
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .bold))
                .frame(width: 56, height: 56)
                .background(shape.fill(pressed ? Color.accentColor.opacity(0.25) : .clear))
                .contentShape(shape)
                .animation(.snappy(duration: 0.12), value: pressed)
        }
        .accessibilityLabel(String(describing: key))
    }
}
