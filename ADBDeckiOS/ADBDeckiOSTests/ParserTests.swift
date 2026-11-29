import XCTest
@testable import ADB_Deck

final class ParserTests: XCTestCase {
    func testEndpointParsing() throws {
        let plain = try XCTUnwrap(ADBEndpoint("192.168.1.20"))
        XCTAssertEqual(plain.host, "192.168.1.20")
        XCTAssertEqual(plain.port, 5555)
        XCTAssertEqual(plain.id, "192.168.1.20")

        let custom = try XCTUnwrap(ADBEndpoint(" 10.0.0.7:5037 \n"))
        XCTAssertEqual(custom.port, 5037)
        XCTAssertEqual(custom.id, "10.0.0.7:5037")

        XCTAssertEqual(ADBEndpoint("Living-Room.local")?.host, "living-room.local")
        XCTAssertEqual(ADBEndpoint("tv", defaultPort: 6000)?.port, 6000)
        XCTAssertEqual(ADBEndpoint(host: "1.2.3.4", port: 5555).id, "1.2.3.4")

        for invalid in ["", ":5555", "1.2.3.4:0", "1.2.3.4:70000", "1.2.3.4:abc", "999.1.1.1", "a:b:c", "::1", "my_host", "host name", "tv;rm -rf"] {
            XCTAssertNil(ADBEndpoint(invalid), invalid)
        }
    }

    func testStorageParsing() throws {
        let storage = try XCTUnwrap(DeviceStorage.parse(df: """
        Filesystem       1K-blocks    Used Available Use% Mounted on
        /dev/block/dm-36  25000000 21500000   3500000  86% /data
        """))
        XCTAssertEqual(storage.total, 25_000_000 * 1024)
        XCTAssertEqual(storage.used, 21_500_000 * 1024)
        XCTAssertEqual(storage.free, 3_500_000 * 1024)
        XCTAssertEqual(storage.usedFraction, 0.86, accuracy: 0.0001)
        XCTAssertTrue(storage.isLow)
        XCTAssertNil(DeviceStorage.parse(df: "df: /data: Permission denied"))
        XCTAssertNil(DeviceStorage.parse(df: ""))
    }

    func testPerformanceParsingAndCPUDelta() throws {
        let first = try XCTUnwrap(DevicePerformance.parse("""
        cpu  100 0 100 700 100 0 0 0 0 0
        MemTotal:        2000000 kB
        MemFree:          100000 kB
        MemAvailable:     500000 kB
        """, previous: nil))
        XCTAssertNil(first.cpuFraction)
        XCTAssertEqual(first.ticks, CPUTicks(total: 1000, idle: 800))
        XCTAssertEqual(first.memoryTotal, 2_000_000 * 1024)
        XCTAssertEqual(first.memoryUsed, 1_500_000 * 1024)
        XCTAssertEqual(first.memoryFraction, 0.75, accuracy: 0.0001)

        let second = try XCTUnwrap(DevicePerformance.parse("""
        cpu  200 0 200 1300 200 0 0 0 0 0
        MemTotal:        2000000 kB
        MemFree:          200000 kB
        Buffers:           50000 kB
        Cached:           250000 kB
        """, previous: first.ticks))
        XCTAssertEqual(try XCTUnwrap(second.cpuFraction), 200.0 / 900.0, accuracy: 0.0001)
        XCTAssertEqual(second.memoryUsed, 1_500_000 * 1024, "falls back to MemFree + Buffers + Cached")

        let stale = try XCTUnwrap(DevicePerformance.parse("cpu 1 1 1 1 1\nMemTotal: 10 kB\nMemAvailable: 20 kB", previous: second.ticks))
        XCTAssertNil(stale.cpuFraction)
        XCTAssertEqual(stale.memoryUsed, 0)
        XCTAssertNil(DevicePerformance.parse("MemTotal: 10 kB", previous: nil))
        XCTAssertNil(DevicePerformance.parse("cpu 1 2 3 4 5", previous: nil))
    }

    func testPowerStateParsing() {
        XCTAssertEqual(PowerState.parse("  mWakefulness=Awake\n  Display Power: state=ON"), .awake)
        XCTAssertEqual(PowerState.parse("  mWakefulness=Asleep\n  Display Power: state=OFF"), .asleep)
        XCTAssertEqual(PowerState.parse("Display Power: state=OFF"), .asleep)
        XCTAssertEqual(PowerState.parse("mWakefulness=Dozing"), .dozing)
        XCTAssertEqual(PowerState.parse("mWakefulness=Dreaming"), .dozing)
        XCTAssertEqual(PowerState.parse(""), .unknown)
    }

    func testLauncherParser() {
        let resolved = LauncherParser.components("""
        priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
        com.amazon.tv.launcher/.ui.HomeActivity_vNext
        """)
        XCTAssertEqual(resolved, ["com.amazon.tv.launcher/.ui.HomeActivity_vNext"])

        let choices = LauncherParser.components("""
        3 activities found:
          Activity #0:
            com.spocky.projengmenu/.ui.home.MainActivity
          Activity #1:
            com.android.tv.settings/com.android.tv.settings.FallbackHome
          Activity #2:
            com.spocky.projengmenu/.ui.home.MainActivity
            me.efesser.flauncher/me.efesser.flauncher.MainActivity$Alias
        """)
        XCTAssertEqual(choices, ["com.spocky.projengmenu/.ui.home.MainActivity",
                                 "com.android.tv.settings/com.android.tv.settings.FallbackHome",
                                 "me.efesser.flauncher/me.efesser.flauncher.MainActivity$Alias"])
        XCTAssertTrue(DeviceLauncher(component: choices[1], name: "Settings").isFallback)
        XCTAssertEqual(DeviceLauncher(component: choices[0], name: "Projectivy").packageName, "com.spocky.projengmenu")
        XCTAssertTrue(LauncherParser.components("No activity found").isEmpty)
    }

    func testActivityParser() {
        XCTAssertEqual(ActivityParser.foreground("""
          topResumedActivity=ActivityRecord{1a2b3c u0 com.netflix.ninja/.MainActivity t42}
          mResumedActivity: ActivityRecord{1a2b3c u0 com.netflix.ninja/.MainActivity t42}
        """), "com.netflix.ninja")
        XCTAssertEqual(ActivityParser.foreground("mResumedActivity: ActivityRecord{9 u0 org.xbmc.kodi/org.xbmc.kodi.Splash t3}"), "org.xbmc.kodi")
        XCTAssertNil(ActivityParser.foreground("mFocusedApp=null"))
        XCTAssertNil(ActivityParser.foreground(""))
    }

    func testRemoteFileParsing() {
        let files = RemoteFile.parse("""
        total 48
        drwxrwx--x  4 root sdcard_rw  4096 2024-01-02 10:00 .
        drwx--x--x  4 root sdcard_rw  4096 2024-01-02 10:00 ..
        drwxrwx--x  2 root sdcard_rw  4096 2024-01-03 11:22 Download
        -rw-rw----  1 root sdcard_rw 12345 2024-01-04 12:00 My Movie (2024).mp4
        lrwxrwxrwx  1 root root         21 2024-01-05 09:00 sdcard -> /storage/self/primary
        drwxrwx--x  2 root sdcard_rw  4096 2024-01-03 11:22 alpha
        -rw-rw----  1 root sdcard_rw     0 2024-01-06 08:00 app.apk
        ls: ./secret: Permission denied
        """, in: "/sdcard/")

        XCTAssertEqual(files.map(\.name), ["alpha", "Download", "sdcard", "app.apk", "My Movie (2024).mp4"])
        let movie = files[4]
        XCTAssertEqual(movie.path, "/sdcard/My Movie (2024).mp4")
        XCTAssertEqual(movie.size, 12345)
        XCTAssertEqual(movie.modified, "2024-01-04 12:00")
        XCTAssertFalse(movie.isDirectory)
        XCTAssertEqual(movie.symbol, "film.fill")
        let link = files[2]
        XCTAssertTrue(link.isLink)
        XCTAssertTrue(link.isDirectory)
        XCTAssertEqual(link.path, "/sdcard/sdcard")
        XCTAssertEqual(files[3].symbol, "shippingbox.fill")

        XCTAssertEqual(RemoteFile.parse("drwx------ 2 root root 4096 2024-01-01 00:00 data", in: "/").first?.path, "/data")
        XCTAssertEqual(RemoteFile.join("/sdcard", "a"), "/sdcard/a")
        XCTAssertEqual(RemoteFile.parent(of: "/sdcard/Download"), "/sdcard")
        XCTAssertEqual(RemoteFile.parent(of: "/sdcard"), "/")
        XCTAssertEqual(RemoteFile.parent(of: "/"), "/")
        XCTAssertTrue(RemoteFile.validName("New Folder"))
        for invalid in ["", ".", "..", "a/b", "a\nb"] { XCTAssertFalse(RemoteFile.validName(invalid), invalid) }
    }

    func testAppInspectionParsing() {
        let inspection = AppInspection.parse("""
        Packages:
          Package [com.example.app] (5e1d2a):
            userId=10123
            versionCode=42 minSdk=21 targetSdk=33
            versionName=1.2.3
            firstInstallTime=2024-01-01 10:00:00
            install permissions:
              android.permission.INTERNET: granted=true
            User 0: ceDataInode=123 installed=true hidden=false suspended=false stopped=true notLaunched=false enabled=0
              runtime permissions:
                android.permission.RECORD_AUDIO: granted=false, flags=[ USER_SET ]
                android.permission.CAMERA: granted=true, flags=[ USER_SET ]
            User 10: ceDataInode=456 installed=true stopped=false
              runtime permissions:
                android.permission.READ_CONTACTS: granted=true
        """)
        XCTAssertEqual(inspection.version, AppVersion(code: 42, name: "1.2.3"))
        XCTAssertEqual(inspection.minSDK, "21")
        XCTAssertEqual(inspection.targetSDK, "33")
        XCTAssertEqual(inspection.installedAt, "2024-01-01 10:00:00")
        XCTAssertTrue(inspection.isStopped)
        XCTAssertEqual(inspection.permissions, [
            AppPermission(name: "android.permission.CAMERA", granted: true),
            AppPermission(name: "android.permission.RECORD_AUDIO", granted: false)
        ])
        XCTAssertEqual(inspection.permissions[1].shortName, "Record Audio")
    }

    func testAppVersionParsing() {
        XCTAssertEqual(AppVersion.parse(dumpsys: "    versionCode=1234 minSdk=21\n    versionName=null"), AppVersion(code: 1234, name: nil))
        XCTAssertEqual(AppVersion(code: 5, name: "1.0").display, "1.0 (build 5)")
        XCTAssertEqual(AppVersion(code: nil, name: nil).display, "Unknown")
    }

    func testTextInputCommands() throws {
        XCTAssertEqual(try TextInput.command(for: "hello world"),
                       "input text 'hello'; input keyevent KEYCODE_SPACE; input text 'world'")
        XCTAssertEqual(try TextInput.command(for: "it's\n"), #"input text 'it'\''s'; input keyevent KEYCODE_ENTER"#)
        XCTAssertEqual(try TextInput.command(for: "a;b&&c$(x)"), "input text 'a;b&&c$(x)'")
        XCTAssertEqual(try TextInput.command(for: "  "), "input keyevent KEYCODE_SPACE; input keyevent KEYCODE_SPACE")
        XCTAssertThrowsError(try TextInput.command(for: ""))
        XCTAssertThrowsError(try TextInput.command(for: "hi 👋"))
        XCTAssertThrowsError(try TextInput.command(for: "café"))
        XCTAssertThrowsError(try TextInput.command(for: "tab\there"))
        XCTAssertThrowsError(try TextInput.command(for: String(repeating: "a", count: 501)))
        XCTAssertNoThrow(try TextInput.command(for: String(repeating: "a", count: 500)))
    }

    func testInstallOutput() {
        XCTAssertNoThrow(try InstallOutput.requireSuccess("Success"))
        XCTAssertNoThrow(try InstallOutput.requireSuccess("Performing Streamed Install\r\nSuccess\r\n"))
        XCTAssertThrowsError(try InstallOutput.requireSuccess("Successfully failed"))
        XCTAssertThrowsError(try InstallOutput.requireSuccess(""))
        XCTAssertThrowsError(try InstallOutput.requireSuccess("Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]")) { error in
            XCTAssertTrue(error.localizedDescription.contains("enough free storage"))
            XCTAssertTrue(error.localizedDescription.contains("INSTALL_FAILED_INSUFFICIENT_STORAGE"))
        }
        XCTAssertTrue(InstallOutput.details(for: "Failure [INSTALL_FAILED_VERSION_DOWNGRADE]").contains("Replace to downgrade"))
        XCTAssertTrue(InstallOutput.details(for: "Failure [INSTALL_FAILED_NO_MATCHING_ABIS: ...]").contains("processor architecture"))
        XCTAssertTrue(InstallOutput.details(for: "  ").hasSuffix("No details returned."))
        XCTAssertTrue(InstallOutput.details(for: "weird").hasPrefix("Android rejected the app package."))
    }

    func testDeviceKind() {
        func record(name: String = "Device", manufacturer: String = "", model: String = "", characteristics: String? = nil, castName: String? = nil) -> DeviceRecord {
            DeviceRecord(endpoint: ADBEndpoint(host: "10.0.0.2"), name: name, manufacturer: manufacturer, model: model,
                         characteristics: characteristics, castName: castName)
        }
        XCTAssertEqual(record(model: "AFTMM").kind, .fireTV)
        XCTAssertEqual(record(model: "AFTMM").typeLabel, "Fire TV")
        XCTAssertEqual(record(manufacturer: "Xiaomi", model: "MiBOX4", characteristics: "tv").kind, .television)
        XCTAssertEqual(record(manufacturer: "Xiaomi", model: "MiBOX4", characteristics: "tv").typeLabel, "Xiaomi TV")
        XCTAssertEqual(record(manufacturer: "NVIDIA", model: "SHIELD Android TV").typeLabel, "NVIDIA Shield")
        XCTAssertEqual(record(manufacturer: "Google", model: "Pixel 8", characteristics: "nosdcard,phone").kind, .phone)
        XCTAssertEqual(record(manufacturer: "Samsung", model: "SM-X710", characteristics: "tablet").kind, .tablet)
        XCTAssertEqual(record(characteristics: "automotive").kind, .automotive)
        XCTAssertEqual(record(characteristics: "nosdcard,watch").kind, .watch)
        XCTAssertEqual(record(castName: "Bedroom").kind, .television)
        XCTAssertEqual(record(manufacturer: "Samsung").kind, .android)
        XCTAssertTrue(record(model: "AFTKA").kind.supportsPersistentHome)
    }

    /// Amazon also makes Fire tablets (model "KF…", characteristics "tablet"); the brand alone must not make them Fire TVs.
    func testAmazonTabletIsNotFireTV() {
        let tablet = DeviceRecord(endpoint: ADBEndpoint(host: "10.0.0.3"), name: "KFTRWI", manufacturer: "Amazon", model: "KFTRWI", characteristics: "tablet")
        XCTAssertEqual(tablet.kind, .tablet)
    }

    func testDeviceRecordLabels() {
        var device = DeviceRecord(endpoint: ADBEndpoint(host: "10.0.0.2", port: 5556), name: "", manufacturer: "Google", model: "Google Pixel 8")
        XCTAssertEqual(device.displayName, "10.0.0.2")
        XCTAssertEqual(device.subtitle, "Google Pixel 8")
        device.abis = "arm64-v8a,armeabi-v7a"
        XCTAssertEqual(device.architectureLabel, "ARM64 (64-bit)")
        device.castName = "Kitchen"
        XCTAssertEqual(device.displayName, "Kitchen")
    }

    func testHomeHelperAccessibilityServices() {
        let service = HomeHelper.service
        XCTAssertEqual(HomeHelper.accessibilityServices("null\n", enabling: true), service)
        XCTAssertEqual(HomeHelper.accessibilityServices("", enabling: true), service)
        XCTAssertEqual(HomeHelper.accessibilityServices("com.a/.Talk", enabling: true), "com.a/.Talk:\(service)")
        XCTAssertEqual(HomeHelper.accessibilityServices("com.a/.Talk:\(service)", enabling: true), "com.a/.Talk:\(service)")
        XCTAssertEqual(HomeHelper.accessibilityServices("com.a/.Talk:\(service):com.b/.X", enabling: false), "com.a/.Talk:com.b/.X")
        XCTAssertEqual(HomeHelper.accessibilityServices(service, enabling: false), "")
        XCTAssertEqual(HomeHelper.accessibilityServices("null", enabling: false), "")
    }

    func testAppSafety() {
        XCTAssertNotNil(AppSafety.disableReason(for: "com.android.systemui", currentLauncherPackage: nil))
        XCTAssertNotNil(AppSafety.disableReason(for: HomeHelper.packageName, currentLauncherPackage: nil))
        XCTAssertNotNil(AppSafety.disableReason(for: "com.spocky.projengmenu", currentLauncherPackage: "com.spocky.projengmenu"))
        XCTAssertNil(AppSafety.disableReason(for: "com.netflix.ninja", currentLauncherPackage: "com.spocky.projengmenu"))
        XCTAssertEqual(DeviceApp(packageName: "com.netflix.ninja", isSystem: false).displayName, "Netflix")
        XCTAssertEqual(DeviceApp(packageName: "com.example.my_app", isSystem: false).displayName, "My App")
    }

    func testShellQuoting() {
        XCTAssertEqual(Shell.quote("plain"), "'plain'")
        XCTAssertEqual(Shell.quote("it's"), #"'it'\''s'"#)
    }

    func testScreenshotTapMapping() throws {
        let pixels = CGSize(width: 1920, height: 1080)
        let container = CGSize(width: 400, height: 400)
        let center = try XCTUnwrap(RemoteView.pixelPoint(for: CGPoint(x: 200, y: 200), in: container, imagePixels: pixels))
        XCTAssertEqual(center, CGPoint(x: 960, y: 540))
        XCTAssertEqual(RemoteView.pixelPoint(for: CGPoint(x: 0, y: 87.5), in: container, imagePixels: pixels), .zero)
        XCTAssertNil(RemoteView.pixelPoint(for: CGPoint(x: 200, y: 50), in: container, imagePixels: pixels))
        XCTAssertNil(RemoteView.pixelPoint(for: CGPoint(x: 200, y: 320), in: container, imagePixels: pixels))

        let pillarbox = try XCTUnwrap(RemoteView.pixelPoint(for: CGPoint(x: 150, y: 99.9), in: CGSize(width: 300, height: 100), imagePixels: CGSize(width: 1080, height: 1920)))
        XCTAssertEqual(pillarbox.x, 540, accuracy: 1)
        XCTAssertEqual(pillarbox.y, 1919, accuracy: 1)
        XCTAssertNil(RemoteView.pixelPoint(for: CGPoint(x: 10, y: 50), in: CGSize(width: 300, height: 100), imagePixels: CGSize(width: 1080, height: 1920)))
        XCTAssertNil(RemoteView.pixelPoint(for: .zero, in: .zero, imagePixels: pixels))
    }
}
