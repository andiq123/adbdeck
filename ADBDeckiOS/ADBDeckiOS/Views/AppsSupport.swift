import SwiftUI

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

extension View {
    func appConfirmation(_ pending: Binding<AppConfirmation?>, session: DeviceSession, onDone: @escaping () -> Void = {}) -> some View {
        confirmationDialog(pending.wrappedValue?.title ?? "", isPresented: Binding(isPresent: pending),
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

}

struct AppBadges: View {
    let app: DeviceApp
    let session: DeviceSession
    var showsSystem = false

    var body: some View {
        HStack(spacing: 6) {
            if app.packageName == session.foregroundPackage { Pill(text: "Running", color: .green) }
            if app.packageName == session.currentLauncherPackage { Pill(text: "Home", color: .blue) }
            if showsSystem && app.isSystem { Pill(text: "System", color: .gray) }
            if !app.isEnabled { Pill(text: "Disabled", color: .secondary) }
        }
    }
}
