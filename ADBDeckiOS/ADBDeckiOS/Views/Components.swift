import SwiftUI

/// Progress banner + toast shown at the bottom of every device screen.
struct SessionStatusOverlay: View {
    let session: DeviceSession

    var body: some View {
        VStack(spacing: 8) {
            if let toast = session.toast {
                Label(toast, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let activity = session.activity {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(activity.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer()
                        if let fraction = activity.fraction { Text(fraction, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                    if !activity.detail.isEmpty { Text(activity.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    if let fraction = activity.fraction { ProgressView(value: fraction) }
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(.horizontal)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 8)
        .animation(.snappy, value: session.activity)
        .animation(.snappy, value: session.toast)
    }
}

/// Rounded tinted icon used for devices and apps.
struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

/// Card container used across Overview / Launchers.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
