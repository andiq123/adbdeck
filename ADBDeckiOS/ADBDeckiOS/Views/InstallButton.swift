import SwiftUI
import UniformTypeIdentifiers

struct InstallButton: View {
    let session: DeviceSession
    var title: String = "Install App"
    @State private var isImporting = false

    private static let contentTypes: [UTType] =
        AppPackage.supportedExtensions.compactMap { UTType(filenameExtension: $0) } + [.zip, .data]

    var body: some View {
        Button { isImporting = true } label: {
            Label(title, systemImage: "square.and.arrow.down")
        }
        .disabled(session.isBusy)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: Self.contentTypes) { result in
            guard case .success(let url) = result else { return }
            Task { await session.install(from: url) }
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(get: { session.installConfirmation != nil }, set: { if !$0 { cancel() } }),
            titleVisibility: .visible,
            presenting: session.installConfirmation
        ) { confirmation in
            if !isDowngrade(confirmation) {
                Button(confirmation.isSameVersion ? "Reinstall" : "Update") { install(confirmation, replace: false) }
            }
            Button("Replace (deletes app data)", role: .destructive) { install(confirmation, replace: true) }
            Button("Cancel", role: .cancel) { cancel() }
        } message: { confirmation in
            Text(message(for: confirmation))
        }
    }

    private var dialogTitle: String {
        guard let confirmation = session.installConfirmation else { return "" }
        return "\(confirmation.package.displayName) Is Already Installed"
    }

    private func message(for confirmation: InstallConfirmation) -> String {
        let installed = "Installed: \(confirmation.installed.display)\nPackage: \(confirmation.package.metadata.version.display)"
        if confirmation.isSameVersion { return "\(installed)\n\nThis is the same version." }
        if !isDowngrade(confirmation) { return "\(installed)\n\nUpdating keeps your app data." }
        return "\(installed)\n\nThis is an older version. Android only allows it by removing the installed app and its data first."
    }

    private func isDowngrade(_ confirmation: InstallConfirmation) -> Bool {
        guard let new = confirmation.package.metadata.version.code, let old = confirmation.installed.code else { return false }
        return new < old
    }

    private func install(_ confirmation: InstallConfirmation, replace: Bool) {
        session.installConfirmation = nil
        Task { await session.install(confirmation.package, replace: replace) }
    }

    private func cancel() {
        guard let confirmation = session.installConfirmation else { return }
        confirmation.package.cleanUp()
        session.installConfirmation = nil
    }
}
