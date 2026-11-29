import SwiftUI

@main
struct ADBDeckApp: App {
    @State private var store = DeviceStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .tint(.indigo)
        }
    }
}
