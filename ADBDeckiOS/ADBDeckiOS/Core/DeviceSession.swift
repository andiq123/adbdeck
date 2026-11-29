import Foundation
import SwiftUI
import UIKit

struct Activity: Equatable {
    var title: String
    var detail: String = ""
    var fraction: Double?
}

struct OperationError: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

/// A pending install that would replace an app already on the device.
struct InstallConfirmation: Identifiable {
    let id = UUID()
    let package: AppPackage
    let installed: AppVersion
    var isUpgrade: Bool { (package.metadata.version.code ?? 0) > (installed.code ?? 0) }
    var isSameVersion: Bool { package.metadata.version.code != nil && package.metadata.version.code == installed.code }
}

/// Everything you can do with one connected device. All UI reads state from here.
@MainActor
@Observable
final class DeviceSession {
    private(set) var device: DeviceRecord
    let connection: ADBConnection
    private let client: ADBClient
    @ObservationIgnored private weak var store: DeviceStore?

    // Overview
    private(set) var storage: DeviceStorage?
    private(set) var performance: DevicePerformance?
    private(set) var powerState = PowerState.unknown
    private(set) var foregroundPackage: String?
    private(set) var recentPackages: [String] = []
    private(set) var mediaSession: MediaSessionInfo?
    var cleanupResult: CleanupResult?

    // Apps
    private(set) var apps: [DeviceApp] = []
    private(set) var isLoadingApps = false
    var appSort = AppSort.name
    var sortedApps: [DeviceApp] { appSort.sorted(apps) }
    var appsStorageTotal: Int64 { apps.compactMap(\.storage?.total).reduce(0, +) }
    var showSystemApps = false { didSet { if oldValue != showSystemApps { Task { await loadApps() } } } }
    private(set) var inspection: AppInspection?
    @ObservationIgnored private var inspectedPackage: String?

    // Install
    var installConfirmation: InstallConfirmation?

    // Launchers
    private(set) var launchers: [DeviceLauncher] = []
    private(set) var currentLauncher: String?
    private(set) var persistentLauncher: String?
    private(set) var isLoadingLaunchers = false

    // Remote
    private(set) var screenshot: UIImage?
    private(set) var isCapturing = false

    // Files
    private(set) var files: [RemoteFile] = []
    private(set) var currentPath = "/sdcard"
    private(set) var isLoadingFiles = false
    private(set) var folderAccess = FolderAccess.unknown
    var clipboard: FileClipboard?
    @ObservationIgnored private var folderSizeRequest = UUID()

    // Status
    private(set) var activity: Activity?
    @ObservationIgnored private var runningActions = 0
    @ObservationIgnored private var keyInFlight = false
    var error: OperationError?
    private(set) var toast: String?

    init(device: DeviceRecord, connection: ADBConnection, store: DeviceStore) {
        self.device = device
        self.connection = connection
        self.client = ADBClient(connection: connection)
        self.store = store
    }

    var isBusy: Bool { activity != nil }
    var currentLauncherPackage: String? { currentLauncher.map { String($0.split(separator: "/").first ?? "") } }

    func isAlive() async -> Bool { await connection.isConnected }

    // MARK: Identity & overview

    func identify() async {
        let banner = await connection.banner
        if let model = banner.model { device.model = model; device.name = model }
        guard let props = try? await client.shell(
            "printf '%s|%s|%s|%s|%s|%s' \"$(getprop ro.product.manufacturer)\" \"$(getprop ro.product.model)\" \"$(getprop ro.product.cpu.abilist | grep . || getprop ro.product.cpu.abi)\" \"$(getprop ro.build.version.release)\" \"$(getprop ro.build.version.sdk)\" \"$(getprop ro.build.characteristics)\"")
        else { return }
        let parts = props.trimmingCharacters(in: .newlines).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 6 {
            if !parts[0].isEmpty { device.manufacturer = parts[0].capitalized }
            if !parts[1].isEmpty { device.model = parts[1]; device.name = parts[1] }
            device.abis = parts[2].isEmpty ? nil : parts[2]
            device.androidVersion = parts[3].isEmpty ? nil : parts[3]
            device.apiLevel = parts[4].isEmpty ? nil : parts[4]
            device.characteristics = parts[5].isEmpty ? nil : parts[5]
        }
        device.authorized = true
        device.lastSeen = .now
    }

    func refreshOverview() async {
        async let storageTask: Void = loadStorage()
        async let perfTask: Void = loadPerformance()
        async let activityTask: Void = loadActivity()
        async let mediaTask: Void = loadMediaSession()
        _ = await (storageTask, perfTask, activityTask, mediaTask)
    }

    func loadStorage() async {
        guard let output = try? await client.shell("df -k /data") else { return }
        storage = DeviceStorage.parse(df: output)
    }

    func loadPerformance() async {
        do {
            let output = try await client.shell("grep '^cpu ' /proc/stat; grep -E '^(MemTotal|MemAvailable|MemFree|Buffers|Cached):' /proc/meminfo; dumpsys power | grep -E 'mWakefulness=|Display Power: state=' || true")
            if let parsed = DevicePerformance.parse(output, previous: performance?.ticks) { performance = parsed }
            powerState = PowerState.parse(output)
        } catch { handleConnectionError(error) }
    }

    /// Foreground app plus recently used apps (from the Android task list).
    func loadActivity() async {
        async let currentTask = client.shell("dumpsys activity activities | grep -E 'ResumedActivity' | head -n 3")
        async let recentTask = client.shell("dumpsys activity recents | grep 'Recent #'")
        guard let current = try? await currentTask else { return }
        let foreground = ActivityParser.foreground(current)
        let recents = ActivityParser.recents((try? await recentTask) ?? "").filter { $0 != foreground && $0 != HomeHelper.packageName }
        withAnimation(.smooth) {
            foregroundPackage = foreground
            recentPackages = recents
        }
    }

    func loadMediaSession() async {
        guard let output = try? await client.shell("dumpsys media_session") else { return }
        withAnimation(.smooth) { mediaSession = MediaSessionInfo.parse(output) }
    }

    /// Sends the current app to the background (Home), keeping it in recents.
    func backgroundCurrentApp() async {
        await run("Going Home") { try await $0.shell("input keyevent KEYCODE_HOME") }
        try? await Task.sleep(for: .milliseconds(300))
        await loadActivity()
    }

    func perform(_ action: PowerAction) async {
        await run(action.title) { client in
            switch action {
            case .sleep: try await client.shell("input keyevent KEYCODE_SLEEP")
            case .wake: try await client.shell("input keyevent KEYCODE_WAKEUP")
            case .restart: try await client.reboot()
            case .recovery: try await client.reboot("recovery")
            case .bootloader: try await client.reboot("bootloader")
            case .download: try await client.reboot("download")
            case .shutdown: _ = try? await client.shell("reboot -p", timeout: 5)
            }
        }
        if action.disconnects {
            store?.connectionLost(device.id)
        } else {
            powerState = action == .wake ? .awake : .asleep
        }
    }

    /// "Clean Up": closes cached background processes and trims caches when storage is low.
    /// Deep clean also force-stops third-party apps running in the background (never the playing media app or Home).
    func cleanUp(deep: Bool = false) async {
        let freeBefore = storage?.free
        let memoryBefore = performance?.memoryUsed
        var stopped = 0
        await run(deep ? "Deep cleaning" : "Cleaning up", detail: "Closing background apps", fraction: 0.1) { [self] client in
            if deep {
                async let runningTask = client.shell("dumpsys activity processes | grep -oE 'ProcessRecord\\{[^ ]+ [0-9]+:[a-zA-Z0-9_.]+/u0a' | sed -E 's/.*:([^/]+)\\/.*/\\1/' | sort -u")
                async let userTask = client.shell("pm list packages -3")
                async let mediaTask = client.shell("dumpsys media_session | grep -m1 'Media button session is' || true")
                let (running, user, media) = try await (runningTask, userTask, mediaTask)
                let thirdParty = Set(user.split(whereSeparator: \.isNewline).compactMap { $0.hasPrefix("package:") ? String($0.dropFirst(8)) : nil })
                let keep: Set<String> = [foregroundPackage, currentLauncherPackage, HomeHelper.packageName].compactMap { $0 }.reduce(into: []) { $0.insert($1) }
                let targets = running.split(whereSeparator: \.isNewline).map(String.init)
                    .filter { thirdParty.contains($0) && !keep.contains($0) && !media.contains($0) }
                for package in targets { _ = try? await client.shell("am force-stop \(Shell.quote(package))") }
                stopped = targets.count
            }
            try await client.shell("am kill-all")
            if deep || storage?.isLow == true {
                setActivity(detail: "Trimming app caches", fraction: 0.6)
                let target = max((storage?.total ?? 0) / 4, Int64(8) * 1024 * 1024 * 1024)
                try await client.shell("pm trim-caches \(target)", timeout: 120)
            }
            setActivity(detail: "Measuring", fraction: 0.9)
        }
        guard error == nil else { return }
        await loadStorage()
        await loadPerformance()
        cleanupResult = CleanupResult(
            storageRecovered: freeBefore.flatMap { before in storage.map { max($0.free - before, 0) } },
            memoryReleased: memoryBefore.flatMap { before in performance.map { max(before - $0.memoryUsed, 0) } },
            appsStopped: stopped)
    }

    // MARK: Apps

    func loadApps() async {
        isLoadingApps = true
        defer { isLoadingApps = false }
        do {
            async let userTask = client.shell("pm list packages -3")
            async let disabledTask = client.shell("pm list packages -d")
            async let systemTask = showSystemApps ? client.shell("pm list packages -s") : ""
            async let homeTask: Void = loadCurrentLauncher()
            let (user, disabledOutput, system, _) = try await (userTask, disabledTask, systemTask, homeTask)
            func names(_ text: String) -> [String] {
                text.split(whereSeparator: \.isNewline).compactMap { $0.hasPrefix("package:") ? String($0.dropFirst(8)) : nil }
            }
            let disabled = Set(names(disabledOutput))
            let loaded = names(user).map { DeviceApp(packageName: $0, isSystem: false, isEnabled: !disabled.contains($0)) }
                + names(system).map { DeviceApp(packageName: $0, isSystem: true, isEnabled: !disabled.contains($0)) }
            let previous = Dictionary(apps.map { ($0.packageName, $0) }, uniquingKeysWith: { first, _ in first })
            withAnimation(.smooth) {
                apps = loaded.map { app in
                    var app = app
                    app.storage = previous[app.packageName]?.storage
                    app.installedAt = previous[app.packageName]?.installedAt
                    app.updatedAt = previous[app.packageName]?.updatedAt
                    return app
                }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            }
            Task { await loadAppDetails() }
        } catch { report(error, "Load apps") }
    }

    /// Fills in install/update dates and sizes (diskstats, then APK size for anything missing).
    func loadAppDetails() async {
        async let datesTask = client.shell("dumpsys package packages | grep -E '^  Package \\[|firstInstallTime=|lastUpdateTime='", timeout: 60)
        async let statsTask = client.shell("dumpsys diskstats", timeout: 60)
        let dates = AppStorageParser.dates((try? await datesTask) ?? "")
        var sizes = AppStorageParser.diskstats((try? await statsTask) ?? "")
        let missing = apps.filter { !$0.isSystem && sizes[$0.packageName] == nil }.map(\.packageName)
        if !missing.isEmpty {
            let commands = missing.map { package in
                "du -sk $(pm path \(Shell.quote(package)) | cut -d: -f2) 2>/dev/null | awk -v p=\(Shell.quote(package)) '{s+=$1} END {if(s) print p \"\\t\" s*1024}'"
            }
            for batch in await commandBatches(commands) {
                if let output = try? await client.shell("timeout 15 sh -c \(Shell.quote(batch))", timeout: 20) {
                    sizes.merge(AppStorageParser.apkSizes(output)) { current, _ in current }
                }
            }
        }
        apps = apps.map { app in
            var app = app
            app.storage = sizes[app.packageName] ?? app.storage
            app.installedAt = dates[app.packageName]?.installed ?? app.installedAt
            app.updatedAt = dates[app.packageName]?.updated ?? app.updatedAt
            return app
        }
    }

    /// Copies an installed app off the device: a plain `.apk`, or an `.adbdeck` bundle for split apps
    /// (same format as the macOS ADB Deck, so it can be reinstalled from either app).
    func clone(_ app: DeviceApp) async -> URL? {
        var result: URL?
        await run("Cloning \(app.displayName)", detail: "Reading package files", fraction: 0) { [self] client in
            let paths = try await client.shell("pm path \(Shell.quote(app.packageName))")
                .split(whereSeparator: \.isNewline).compactMap { $0.hasPrefix("package:") ? String($0.dropFirst(8)) : nil }
            guard !paths.isEmpty else { throw ADBError.commandFailed("Android didn't return a package path for \(app.displayName).") }
            let clones = FileManager.default.temporaryDirectory.appendingPathComponent("Clones", isDirectory: true)
            try? FileManager.default.removeItem(at: clones)
            let folder = clones.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var pulled: [(name: String, url: URL)] = []
            for (index, remote) in paths.enumerated() {
                let name = paths.count == 1 ? "\(app.packageName).apk" : (remote as NSString).lastPathComponent
                let local = folder.appendingPathComponent(name)
                let share = 1.0 / Double(paths.count)
                setActivity(detail: paths.count == 1 ? "Downloading APK" : "Downloading \(index + 1) of \(paths.count)")
                try await client.pull(remote, to: local, progress: { value in
                    Task { @MainActor in self.setActivity(fraction: (Double(index) + value) * share * 0.95) }
                })
                pulled.append((name, local))
            }
            let safeName = app.displayName.replacingOccurrences(of: "/", with: "-")
            if pulled.count == 1 {
                let destination = folder.appendingPathComponent("\(safeName).apk")
                try FileManager.default.moveItem(at: pulled[0].url, to: destination)
                result = destination
            } else {
                let manifest = ["formatVersion": 1, "packageName": app.packageName, "displayName": app.displayName,
                                "files": pulled.map(\.name)] as [String: Any]
                let manifestURL = folder.appendingPathComponent("manifest.json")
                try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]).write(to: manifestURL)
                let destination = clones.appendingPathComponent("\(safeName).adbdeck")
                setActivity(detail: "Bundling \(pulled.count) APKs", fraction: 0.97)
                try ZipWriter.write([("manifest.json", manifestURL)] + pulled, to: destination)
                result = destination
            }
        }
        return result
    }

    func launch(_ app: DeviceApp) async {
        await run("Opening \(app.displayName)") { client in
            let output = try await client.shell("monkey -p \(Shell.quote(app.packageName)) -c android.intent.category.LAUNCHER 1")
            if output.contains("No activities found") {
                try await client.shell("monkey -p \(Shell.quote(app.packageName)) -c android.intent.category.LEANBACK_LAUNCHER 1")
            }
        }
        foregroundPackage = app.packageName
        showToast("Opened \(app.displayName)")
    }

    func forceStop(_ app: DeviceApp) async {
        await run("Stopping \(app.displayName)") { try await $0.shell("am force-stop \(Shell.quote(app.packageName))") }
        showToast("Stopped \(app.displayName)")
    }

    func uninstall(_ app: DeviceApp) async {
        var output = ""
        await run("Removing \(app.displayName)") { output = try await $0.shell("pm uninstall \(Shell.quote(app.packageName))") }
        if output.contains("Success") {
            withAnimation(.smooth) { apps.removeAll { $0.packageName == app.packageName } }
            showToast("Removed \(app.displayName)")
        } else if error == nil {
            error = OperationError(title: "Remove \(app.displayName)", message: output.isEmpty ? "Android did not confirm the removal." : output)
        }
    }

    /// Android 14+ can clear one app's cache; older versions can only trim every app's cache.
    func clearCache(_ app: DeviceApp) async {
        var output = ""
        await run("Clearing cache") { output = try await $0.shell("pm clear --cache-only \(Shell.quote(app.packageName)) 2>&1") }
        guard error == nil else { return }
        if output.contains("Success") {
            showToast("Cleared cache for \(app.displayName)")
        } else {
            await run("Trimming caches") { try await $0.shell("pm trim-caches 999G", timeout: 120) }
            if error == nil { showToast("This Android version trims caches for all apps at once") }
        }
    }

    func clearData(_ app: DeviceApp) async {
        var output = ""
        await run("Clearing data") { output = try await $0.shell("pm clear \(Shell.quote(app.packageName))") }
        if output.contains("Success") { showToast("Cleared data for \(app.displayName)") }
        else if error == nil { error = OperationError(title: "Clear data", message: output) }
    }

    func setEnabled(_ app: DeviceApp, _ enabled: Bool) async {
        if !enabled, let reason = AppSafety.disableReason(for: app.packageName, currentLauncherPackage: currentLauncherPackage) {
            error = OperationError(title: "Disable \(app.displayName)", message: reason)
            return
        }
        await run(enabled ? "Enabling" : "Disabling") { client in
            try await client.shell(enabled ? "pm enable \(Shell.quote(app.packageName))" : "pm disable-user --user 0 \(Shell.quote(app.packageName))")
        }
        if let index = apps.firstIndex(where: { $0.packageName == app.packageName }) { apps[index].isEnabled = enabled }
    }

    func inspect(_ app: DeviceApp) async {
        inspection = nil
        inspectedPackage = app.packageName
        guard let output = try? await client.shell("dumpsys package \(Shell.quote(app.packageName))"),
              inspectedPackage == app.packageName else { return }
        inspection = AppInspection.parse(output)
    }

    func setPermission(_ permission: AppPermission, granted: Bool, for app: DeviceApp) async {
        guard inspectedPackage == app.packageName else { return }
        await run(granted ? "Granting" : "Revoking") { client in
            try await client.shell("pm \(granted ? "grant" : "revoke") \(Shell.quote(app.packageName)) \(Shell.quote(permission.name))")
        }
        await inspect(app)
    }

    // MARK: Install

    /// Opens a picked .apk/.apkm/.apks/.xapk; asks for confirmation if the app already exists.
    func install(from url: URL) async {
        activity = Activity(title: "Reading \(url.lastPathComponent)", detail: "Checking the package")
        let package: AppPackage
        do {
            package = try await Task.detached(priority: .userInitiated) { try AppPackage.open(url) }.value
        } catch {
            activity = nil
            report(error, "Open \(url.lastPathComponent)")
            return
        }
        let existing = (try? await client.shell("dumpsys package \(Shell.quote(package.metadata.packageName)) | grep -E 'versionCode=|versionName='")) ?? ""
        activity = nil
        if existing.contains("versionCode=") {
            installConfirmation = InstallConfirmation(package: package, installed: AppVersion.parse(dumpsys: existing))
        } else {
            await install(package, replace: false)
        }
    }

    /// `replace` uninstalls first (needed for downgrades / signature changes; wipes app data).
    func install(_ package: AppPackage, replace: Bool) async {
        installConfirmation = nil
        defer { package.cleanUp() }
        let name = package.displayName
        await run("Installing \(name)", detail: "Uploading to \(device.displayName)", fraction: 0) { [self] client in
            if replace { _ = try await client.shell("pm uninstall \(Shell.quote(package.metadata.packageName))") }
            let progress: @Sendable (Double) -> Void = { value in
                Task { @MainActor in self.setActivity(detail: value < 0.85 ? "Uploading \(Int(value * 100))%" : "Installing on device", fraction: value) }
            }
            if package.isSplit {
                let density = SplitSelection.density(from: (try? await client.shell("wm density")) ?? "")
                let selected = try package.selectedAPKs(supportedABIs: device.abis, density: density)
                try await client.installMultiple(apks: selected, progress: progress)
            } else {
                try await client.install(apk: package.apks[0], progress: progress)
            }
        }
        guard error == nil else { return }
        showToast("Installed \(name)")
        await loadApps()
        await loadLaunchers()
    }

    func installHomeHelper() async throws {
        guard let helper = Bundle.main.url(forResource: "ADBDeckFireTVHelper", withExtension: "apk") else {
            throw ADBError.commandFailed("The Home helper APK is missing from this build.")
        }
        try await client.install(apk: helper)
    }

    // MARK: Launchers

    private func loadCurrentLauncher() async {
        if let output = try? await client.shell("cmd package resolve-activity --brief --components \(LauncherParser.homeIntent)") {
            currentLauncher = LauncherParser.components(output).first
        }
    }

    func loadLaunchers() async {
        isLoadingLaunchers = true
        defer { isLoadingLaunchers = false }
        do {
            async let choicesTask = client.shell("cmd package query-activities --brief --components --query-flags 0x200 \(LauncherParser.homeIntent)")
            async let currentTask = client.shell("cmd package resolve-activity --brief --components \(LauncherParser.homeIntent)")
            async let enabledTask = client.shell("settings get secure \(HomeHelper.enabledSetting); settings get secure \(HomeHelper.componentSetting); settings get secure enabled_accessibility_services")
            let (choices, current, persistent) = try await (choicesTask, currentTask, enabledTask)
            let resolved = LauncherParser.components(current).first
            currentLauncher = resolved
            let lines = persistent.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let serviceRunning = lines.count > 2 && lines[2].contains(HomeHelper.service)
            persistentLauncher = lines.first == "1" && serviceRunning && lines[1] != "null" ? lines[1] : nil
            launchers = LauncherParser.components(choices)
                .filter { !$0.hasPrefix(HomeHelper.packageName) }
                .map { component in
                    let package = String(component.split(separator: "/").first ?? "")
                    return DeviceLauncher(component: component, name: DeviceApp(packageName: package, isSystem: false).displayName)
                }
                .sorted {
                    if ($0.component == resolved) != ($1.component == resolved) { return $0.component == resolved }
                    if $0.isFallback != $1.isFallback { return !$0.isFallback }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
        } catch { report(error, "Detect launchers") }
    }

    /// Sets the default Home activity and verifies Android actually accepted it.
    func setDefault(_ launcher: DeviceLauncher) async {
        await run("Switching to \(launcher.name)") { [self] client in
            let output = try await client.shell("cmd package set-home-activity --user 0 \(Shell.quote(launcher.component))")
            try? await Task.sleep(for: .milliseconds(400))
            let resolved = LauncherParser.components(try await client.shell("cmd package resolve-activity --brief --components \(LauncherParser.homeIntent)")).first
            guard resolved == launcher.component else {
                let hint = device.kind == .fireTV
                    ? "Fire OS locks the default Home. Use “Keep as Home” instead — it installs a small helper that sends the Home button to \(launcher.name)."
                    : "Android kept \(resolved ?? "another launcher") as default."
                throw ADBError.commandFailed("\(hint)\n\nDevice response: \(output.isEmpty ? "none" : output)")
            }
            try await client.shell("input keyevent KEYCODE_HOME")
        }
        if error == nil { currentLauncher = launcher.component; showToast("\(launcher.name) is now Home") }
    }

    /// Fire TV / Google TV: installs the helper accessibility service that redirects Home to the chosen launcher.
    func keepAsHome(_ launcher: DeviceLauncher) async {
        guard device.kind.supportsPersistentHome, !launcher.isFallback, !launcher.isStock,
              launchers.contains(launcher) else { return }
        await run("Keeping \(launcher.name) as Home", detail: "Checking the launcher", fraction: 0.05) { [self] client in
            let licensing = try await client.shell("dumpsys package \(Shell.quote(launcher.packageName)) | grep -c com.pairip.licensecheck || true")
            if (Int(licensing.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0,
               !(try await client.shell("pm list packages com.android.vending")).contains("package:com.android.vending") {
                throw ADBError.commandFailed("\(launcher.name) needs Google Play licensing, which this device doesn't have. Use a build of the launcher made for Fire TV.")
            }
            setActivity(detail: "Installing the Home helper", fraction: 0.15)
            try await installHomeHelper()
            try await Task.sleep(for: .milliseconds(500))
            do {
                try await enableHelper(for: launcher, client)
            } catch {
                await disableHelper(client)
                throw error
            }
        }
        if error == nil {
            persistentLauncher = launcher.component
            showToast("\(launcher.name) stays Home — no phone needed")
            await loadLaunchers()
        }
    }

    /// Points the helper at `launcher`, waits for its accessibility service, and verifies Home really opens it.
    private func enableHelper(for launcher: DeviceLauncher, _ client: ADBClient) async throws {
        setActivity(detail: "Enabling the helper", fraction: 0.6)
        let services = HomeHelper.accessibilityServices(try await client.shell("settings get secure enabled_accessibility_services"), enabling: true)
        let savedOriginal = try await client.shell("settings get secure \(HomeHelper.originalSetting)").trimmingCharacters(in: .whitespacesAndNewlines)
        if savedOriginal.isEmpty || savedOriginal == "null" {
            let resolved = LauncherParser.components(try await client.shell("cmd package resolve-activity --brief --components \(LauncherParser.homeIntent)")).first
            if let original = currentLauncher ?? resolved, !original.hasPrefix(launcher.packageName + "/"), !original.hasPrefix(HomeHelper.packageName + "/") {
                try await client.shell("settings put secure \(HomeHelper.originalSetting) \(Shell.quote(original))")
            }
        }
        try await client.shell("settings put secure \(HomeHelper.componentSetting) \(Shell.quote(launcher.component))")
        try await client.shell("settings put secure \(HomeHelper.enabledSetting) 1")
        try await client.shell("settings put secure enabled_accessibility_services \(Shell.quote(services))")
        try await client.shell("settings put secure accessibility_enabled 1")

        var bound = false
        for _ in 0..<12 {
            if try await client.shell("dumpsys accessibility").contains("label=ADB Deck Home redirect") { bound = true; break }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard bound else { throw ADBError.commandFailed("Android installed the helper but didn't start it. The original Home was restored.") }

        _ = try? await client.shell("dumpsys deviceidle whitelist +\(HomeHelper.packageName)")
        _ = try? await client.shell("cmd package set-home-activity --user 0 \(Shell.quote(launcher.component))")
        setActivity(detail: "Checking Home opens \(launcher.name)", fraction: 0.85)
        try await client.shell("input keyevent KEYCODE_HOME")
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(500))
            let front = try await client.shell("dumpsys activity activities | grep -E 'ResumedActivity' | head -n 3")
            if ActivityParser.foreground(front) == launcher.packageName { return }
        }
        throw ADBError.commandFailed("The helper couldn't send Home to \(launcher.name). It was turned off and the original Home was restored.")
    }

    func restoreStockHome() async {
        await run("Restoring original Home") { [self] client in await disableHelper(client) }
        persistentLauncher = nil
        await loadLaunchers()
    }

    private func disableHelper(_ client: ADBClient) async {
        let services = HomeHelper.accessibilityServices((try? await client.shell("settings get secure enabled_accessibility_services")) ?? "", enabling: false)
        let original = (try? await client.shell("settings get secure \(HomeHelper.originalSetting)"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try? await client.shell("settings put secure \(HomeHelper.enabledSetting) 0")
        if services.isEmpty {
            _ = try? await client.shell("settings delete secure enabled_accessibility_services; settings put secure accessibility_enabled 0")
        } else {
            _ = try? await client.shell("settings put secure enabled_accessibility_services \(Shell.quote(services))")
        }
        _ = try? await client.shell("am force-stop \(HomeHelper.packageName)")
        let fallback = device.kind == .fireTV ? "com.amazon.tv.launcher/.ui.HomeActivity_vNext" : nil
        if let home = (original == "null" || original?.isEmpty == true ? nil : original) ?? fallback {
            _ = try? await client.shell("cmd package set-home-activity --user 0 \(Shell.quote(home))")
        }
        _ = try? await client.shell("settings delete secure \(HomeHelper.componentSetting); settings delete secure \(HomeHelper.originalSetting); input keyevent KEYCODE_HOME")
    }

    // MARK: Remote

    /// One key at a time: presses that arrive while a key is still being sent are dropped,
    /// so holding a button never queues up and overshoots on slow devices.
    func send(_ key: RemoteKey) async {
        guard !keyInFlight else { return }
        keyInFlight = true
        defer { keyInFlight = false }
        do { try await client.shell("input keyevent \(key.rawValue)", timeout: 5) } catch { report(error, "Remote") }
    }

    func sendText(_ text: String) async {
        do { try await client.shell(try TextInput.command(for: text)) } catch { report(error, "Send text") }
    }

    @discardableResult
    func captureScreen() async -> Bool {
        guard !isCapturing else { return true }
        isCapturing = true
        defer { isCapturing = false }
        do {
            let data = try await client.exec("screencap -p", timeout: 20)
            guard let image = UIImage(data: data) else {
                throw ADBError.commandFailed("The device didn't return a screen image. Protected video (DRM) blocks capture.")
            }
            screenshot = image
            return true
        } catch {
            report(error, "Screenshot")
            return false
        }
    }

    /// Tap at a point in screenshot pixel coordinates.
    func tap(x: Int, y: Int) async {
        do {
            try await client.shell("input tap \(x) \(y)", timeout: 5)
            try? await Task.sleep(for: .milliseconds(250))
            await captureScreen()
        } catch { report(error, "Tap") }
    }

    // MARK: Files

    func loadFiles(_ path: String? = nil) async {
        let target = path ?? currentPath
        isLoadingFiles = true
        defer { isLoadingFiles = false }
        do {
            let output = try await client.shell("ls -laL \(Shell.quote(target.hasSuffix("/") ? target : target + "/")) 2>/dev/null")
            currentPath = target
            withAnimation(.smooth) { files = RemoteFile.parse(output, in: target) }
            folderAccess = .unknown
            let access = (try? await client.shell("[ -r \(Shell.quote(target)) ] && echo r; [ -w \(Shell.quote(target)) ] && echo w; true")) ?? ""
            folderAccess = access.contains("w") ? .readWrite : access.contains("r") ? .readOnly : .denied
            await loadFolderSizes(in: target)
        } catch { report(error, "Open folder") }
    }

    /// Measures folder sizes with `du` (only under /sdcard, where it's fast and readable).
    private func loadFolderSizes(in path: String) async {
        let request = UUID()
        folderSizeRequest = request
        let folders = files.filter { $0.isDirectory && !$0.isLink }
        guard path.hasPrefix("/sdcard"), !folders.isEmpty else { return }
        var output = ""
        for batch in await commandBatches(folders.map { Shell.quote($0.path) }, separator: " ") {
            output += (try? await client.shell("timeout 10 du -sk \(batch) 2>/dev/null", timeout: 15)) ?? ""
        }
        guard folderSizeRequest == request, currentPath == path else { return }
        var sizes: [String: Int64] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if fields.count == 2, let kilobytes = Int64(fields[0]) { sizes[String(fields[1])] = kilobytes * 1024 }
        }
        withAnimation(.smooth) {
            files = files.map { file in
                var file = file
                if let size = sizes[file.path] { file.folderSize = size }
                return file
            }
        }
    }

    func rename(_ file: RemoteFile, to name: String) async {
        guard RemoteFile.validName(name) else { error = OperationError(title: "Rename", message: "Enter a valid name."); return }
        let destination = RemoteFile.join(RemoteFile.parent(of: file.path), name)
        var output = ""
        await run("Renaming") { output = try await $0.shell("if [ -e \(Shell.quote(destination)) ]; then echo EXISTS; else mv \(Shell.quote(file.path)) \(Shell.quote(destination)) 2>&1; fi") }
        if output.contains("EXISTS") { error = OperationError(title: "Rename", message: "An item named “\(name)” already exists here.") }
        await loadFiles()
    }

    /// Pastes the clipboard into the current folder; never overwrites an existing item.
    func paste() async {
        guard let clipboard else { return }
        let destination = RemoteFile.join(currentPath, clipboard.file.name)
        guard destination != clipboard.file.path else { error = OperationError(title: "Paste", message: "The item is already in this folder."); return }
        var output = ""
        await run(clipboard.operation == .copy ? "Copying \(clipboard.file.name)" : "Moving \(clipboard.file.name)") { client in
            let command = clipboard.operation == .copy ? "cp -R" : "mv"
            output = try await client.shell("if [ -e \(Shell.quote(destination)) ]; then echo EXISTS; else \(command) \(Shell.quote(clipboard.file.path)) \(Shell.quote(destination)) 2>&1; fi", timeout: 600)
        }
        if output.contains("EXISTS") {
            error = OperationError(title: "Paste", message: "An item named “\(clipboard.file.name)” already exists here.")
        } else if error == nil {
            if clipboard.operation == .move { self.clipboard = nil }
            showToast(clipboard.operation == .copy ? "Copied \(clipboard.file.name)" : "Moved \(clipboard.file.name)")
        }
        await loadFiles()
    }

    func upload(_ urls: [URL]) async {
        for (index, url) in urls.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let destination = RemoteFile.join(currentPath, url.lastPathComponent)
            await run("Uploading \(url.lastPathComponent)", detail: "\(index + 1) of \(urls.count)", fraction: 0) { [self] client in
                try await client.push(url, to: destination, progress: { value in
                    Task { @MainActor in self.setActivity(fraction: value) }
                })
            }
            if error != nil { break }
        }
        await loadFiles()
    }

    /// Downloads to a temporary file the UI can share or save.
    func download(_ file: RemoteFile) async -> URL? {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
        try? FileManager.default.removeItem(at: local)
        await run("Downloading \(file.name)", fraction: 0) { [self] client in
            try await client.pull(file.path, to: local, expectedSize: file.size, progress: { value in
                Task { @MainActor in self.setActivity(fraction: value) }
            })
        }
        return error == nil ? local : nil
    }

    func delete(_ file: RemoteFile) async {
        await run("Deleting \(file.name)") { try await $0.shell("rm -rf \(Shell.quote(file.path))") }
        await loadFiles()
    }

    func createFolder(_ name: String) async {
        guard RemoteFile.validName(name) else { error = OperationError(title: "New folder", message: "Enter a valid folder name."); return }
        await run("Creating folder") { [self] in try await $0.shell("mkdir -p \(Shell.quote(RemoteFile.join(currentPath, name)))") }
        await loadFiles()
    }

    // MARK: Plumbing

    /// Splits shell fragments so each command fits the device's packet size (old Fire OS uses 4 KB).
    private func commandBatches(_ parts: [String], separator: String = "; ") async -> [String] {
        let limit = await connection.maxPayload - 200
        var batches: [String] = []
        var current = ""
        for part in parts {
            if !current.isEmpty, current.utf8.count + separator.utf8.count + part.utf8.count > limit {
                batches.append(current)
                current = ""
            }
            current += current.isEmpty ? part : separator + part
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    /// Runs one user action with a progress banner. Overlapping actions keep the banner until the last one ends.
    private func run(_ title: String, detail: String = "", fraction: Double? = nil, _ body: (ADBClient) async throws -> Void) async {
        error = nil
        runningActions += 1
        withAnimation(.smooth) { activity = Activity(title: title, detail: detail, fraction: fraction) }
        defer {
            runningActions -= 1
            if runningActions == 0 { withAnimation(.smooth) { activity = nil } }
        }
        do { try await body(client) } catch { report(error, title) }
    }

    /// Updates the banner of the running action; late progress callbacks after it ended are ignored.
    private func setActivity(title: String? = nil, detail: String? = nil, fraction: Double? = nil) {
        guard var current = activity else { return }
        if let title { current.title = title }
        if let detail { current.detail = detail }
        if let fraction { current.fraction = max(current.fraction ?? 0, fraction) }
        activity = current
    }

    private func report(_ error: Error, _ title: String) {
        guard !(error is CancellationError) else { return }
        self.error = OperationError(title: title, message: error.localizedDescription)
        handleConnectionError(error)
    }

    private func handleConnectionError(_ error: Error) {
        Task {
            if !(await connection.isConnected) { store?.connectionLost(device.id) }
        }
    }

    func showToast(_ message: String) {
        withAnimation(.snappy) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if toast == message { withAnimation(.snappy) { toast = nil } }
        }
    }
}
