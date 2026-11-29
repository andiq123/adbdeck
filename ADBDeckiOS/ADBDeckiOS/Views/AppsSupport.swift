import SwiftUI
import UIKit

enum AppConfirmation: Identifiable {
    case uninstall(DeviceApp), clearData(DeviceApp), disable(DeviceApp)
    var id: String {
        switch self {
        case .uninstall(let app): "uninstall-\(app.id)"
        case .clearData(let app): "clear-\(app.id)"
        case .disable(let app): "disable-\(app.id)"
        }
    }
    var title: String {
        switch self {
        case .uninstall(let app): "Uninstall \(app.displayName)?"
        case .clearData(let app): "Clear Data for \(app.displayName)?"
        case .disable(let app): "Disable \(app.displayName)?"
        }
    }
    var message: String {
        switch self {
        case .uninstall: "The app and all of its data will be removed from the device."
        case .clearData: "Accounts, settings, downloads and other app data will be deleted. The app stays installed."
        case .disable: "The app is hidden and can't run until you enable it again."
        }
    }
    var actionTitle: String {
        switch self {
        case .uninstall: "Uninstall"
        case .clearData: "Clear Data"
        case .disable: "Disable"
        }
    }

    @MainActor func perform(on session: DeviceSession) async {
        switch self {
        case .uninstall(let app): await session.uninstall(app)
        case .clearData(let app): await session.clearData(app)
        case .disable(let app): await session.setEnabled(app, false)
        }
    }
}

struct ClonedApp: Identifiable {
    let url: URL
    var id: URL { url }
}

extension View {
    func appConfirmation(_ pending: Binding<AppConfirmation?>, session: DeviceSession, onDone: @escaping () -> Void = {}) -> some View {
        confirmationDialog(pending.wrappedValue?.title ?? "", isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: pending.wrappedValue) { confirmation in
            Button(confirmation.actionTitle, role: .destructive) {
                Task {
                    await confirmation.perform(on: session)
                    onDone()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
    }

    func appShareSheet(_ cloned: Binding<ClonedApp?>) -> some View {
        sheet(item: cloned) { item in
            AppShareSheet(url: item.url)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
    }
}

struct AppShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct AppBadges: View {
    let app: DeviceApp
    let session: DeviceSession
    var showsSystem = false

    var body: some View {
        HStack(spacing: 6) {
            if app.packageName == session.foregroundPackage { AppPill(text: "Running", color: .green) }
            if app.packageName == session.currentLauncherPackage { AppPill(text: "Home", color: .blue) }
            if showsSystem && app.isSystem { AppPill(text: "System", color: .gray) }
            if !app.isEnabled { AppPill(text: "Disabled", color: .secondary) }
        }
    }
}

struct AppPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
    }
}
