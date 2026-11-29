import XCTest
@testable import ADBDeck

final class ParserTests: XCTestCase {
    @MainActor
    func testUpdateRelaunchWaitsForAllDeviceWindowsExactlyOnce() {
        let updater = AppUpdater(startAutomatically: false)
        XCTAssertTrue(updater.responds(to: NSSelectorFromString("updater:shouldPostponeRelaunchForUpdate:untilInvokingBlock:")))
        let first = UUID()
        let second = UUID()
        var installs = 0
        XCTAssertFalse(updater.postponeRelaunchIfBusy { installs += 1 })
        updater.setDeviceBusy(true, window: first)
        updater.setDeviceBusy(true, window: first)
        updater.setDeviceBusy(true, window: second)
        XCTAssertTrue(updater.postponeRelaunchIfBusy { installs += 1 })
        XCTAssertTrue(updater.isWaitingForDeviceOperations)
        updater.setDeviceBusy(false, window: first)
        XCTAssertEqual(installs, 0)
        updater.setDeviceBusy(false, window: second)
        XCTAssertEqual(installs, 1)
        XCTAssertFalse(updater.isWaitingForDeviceOperations)
        updater.setDeviceBusy(false, window: second)
        XCTAssertEqual(installs, 1)
    }

    func testCommandProcessDrainsPipesAndHonorsTimeoutAndCancellation() async throws {
        let shell = URL(fileURLWithPath: "/bin/sh")
        let (stdout, stderr) = try await CommandProcess().run(binary: shell, arguments: ["-c", "head -c 131072 /dev/zero; printf diagnostic >&2"], timeout: 5)
        XCTAssertEqual(stdout.count, 131_072)
        XCTAssertEqual(String(decoding: stderr, as: UTF8.self), "diagnostic")
        do {
            _ = try await CommandProcess().run(binary: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], timeout: 0.1)
            XCTFail("Timeout must terminate the command")
        } catch { XCTAssertTrue(error.localizedDescription.contains("did not respond")) }
        let task = Task { try await CommandProcess().run(binary: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], timeout: 5) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must reach the subprocess") }
        catch is CancellationError { }
        do {
            _ = try await CommandProcess().run(binary: URL(fileURLWithPath: "/usr/bin/false"), arguments: ["pair", "host:1234", "123456"], timeout: 5)
            XCTFail("Nonzero status must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("<redacted>"))
            XCTAssertFalse(error.localizedDescription.contains("123456"))
        }
    }

    func testNetworkEndpointsAndTransportSerials() throws {
        XCTAssertEqual(ADBEndpoint(" 192.168.1.2 ")?.serial, "192.168.1.2:5555")
        XCTAssertEqual(ADBEndpoint("Android.local:37123")?.serial, "android.local:37123")
        XCTAssertEqual(ADBEndpoint("[fe80::1%en0]:37123")?.serial, "[fe80::1%en0]:37123")
        XCTAssertNil(ADBEndpoint("android.local", defaultPort: nil))
        for invalid in ["", "192.168.1.2:0", "192.168.1.2:65536", "192.168.1.bad!.2", "999.1.1.1", "a..b", "-host", "host;reboot", "host/path", "host:abc", "[nope]:5555", "2001:db8::1"] {
            XCTAssertNil(ADBEndpoint(invalid), invalid)
        }
        let devices = ADBDeviceList.parse("""
        List of devices attached
        R58M123 device product:phone model:Galaxy_S24 device:phone transport_id:1
        emulator-5554 device product:sdk model:sdk_gphone64_arm64 transport_id:2
        192.168.1.2:37123 unauthorized transport_id:3
        [::1]:5555 offline transport_id:4
        recovery-device recovery transport_id:5
        * daemon started successfully
        """)
        XCTAssertEqual(devices.map(\.serial), ["R58M123", "emulator-5554", "192.168.1.2:37123", "[::1]:5555", "recovery-device"])
        XCTAssertEqual(devices.map(\.adbState), [.connected, .connected, .unauthorized, .offline, .unavailable])
        XCTAssertEqual(devices.first?.model, "Galaxy S24")
        XCTAssertEqual(devices[2].id, "192.168.1.2:37123")
        XCTAssertFalse(devices[4].adbState.isUsable)
    }

    func testDeviceBrandsDoNotOverrideFormFactor() {
        for brand in ["Samsung", "Google", "Xiaomi", "Sony", "Amazon"] {
            var device = AndroidDevice(id: "test", name: "Device", manufacturer: brand, model: "Device", adbState: .connected, isAndroidLikely: true, hasCast: false)
            XCTAssertEqual(device.kind, .androidDevice, brand)
            XCTAssertEqual(device.typeLabel, "Android Device", brand)
            device.androidCharacteristics = "phone"
            XCTAssertEqual(device.kind, .phone, brand)
            XCTAssertEqual(device.typeLabel, "Android Phone", brand)
            device.androidCharacteristics = "tablet"
            XCTAssertEqual(device.kind, .tablet, brand)
            XCTAssertEqual(device.typeLabel, "Android Tablet", brand)
        }
    }

    func testMDNSSupportsIPv6AndRejectsInvalidPorts() {
        let endpoints = NetworkDiscovery.parseADBMDNS("""
        ipv6 _adb-tls-connect._tcp [fe80::1%en0]:39001
        invalid _adb._tcp 192.168.1.4:0
        pairing _adb-tls-pairing._tcp 192.168.1.4:39002
        """)
        XCTAssertEqual(endpoints.count, 1)
        XCTAssertEqual(endpoints.first?.ip, "fe80::1%en0")
        XCTAssertEqual(endpoints.first?.port, 39001)
    }

    func testOlderKernelMemoryFallback() throws {
        let sample = try XCTUnwrap(PerformanceParser.sample("""
        cpu 100 0 50 850 0 0 0 0
        MemTotal: 1000 kB
        MemFree: 100 kB
        Buffers: 50 kB
        Cached: 250 kB
        """))
        XCTAssertEqual(sample.memoryAvailable, 409_600)
        XCTAssertEqual(PerformanceParser.performance(sample, after: nil).memoryUsed, 614_400)
    }

    func testUploadUses64BitSizesAndChecksDestinationLimits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("movie '日本語'.mkv")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 5_368_709_120)
        try handle.close()
        let item = try XCTUnwrap(UploadItem.prepare([file]).first)
        XCTAssertEqual(item.bytes, 5_368_709_120)
        XCTAssertEqual(item.largestFile, item.bytes)
        XCTAssertFalse(item.isDirectory)
        XCTAssertNoThrow(try UploadItem.validateCapacity(total: item.bytes, largestFile: item.bytes, free: 8_000_000_000, fileSystem: "ext4"))
        XCTAssertThrowsError(try UploadItem.validateCapacity(total: item.bytes, largestFile: item.bytes, free: 3_340_000_000, fileSystem: "ext4"))
        XCTAssertThrowsError(try UploadItem.validateCapacity(total: item.bytes, largestFile: item.bytes, free: 8_000_000_000, fileSystem: "vfat"))
        XCTAssertNoThrow(try UploadItem.validateCapacity(total: item.bytes, largestFile: item.bytes, free: 8_000_000_000, fileSystem: "exfat"))
        XCTAssertThrowsError(try UploadItem.prepare([file, file]))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try UploadItem.prepare([link]))
        XCTAssertEqual(UploadProcess.fraction(in: "[ 12%] path: 99%\r[ 42%] path: 10%"), 0.42)
    }

    func testUploadTerminalProgressAndCancellation() async throws {
        let progress = expectation(description: "Native terminal progress")
        let runner = UploadProcess()
        try await runner.run(binary: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "test -t 1 && printf '[ 42%%] fixture\\r'" ]) { value in
            XCTAssertEqual(value, 0.42)
            progress.fulfill()
        }
        await fulfillment(of: [progress], timeout: 2)
        let sleeper = UploadProcess()
        let task = Task { try await sleeper.run(binary: URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"]) { _ in } }
        try await Task.sleep(for: .milliseconds(150))
        sleeper.cancel()
        do { try await task.value; XCTFail("Cancellation should throw") } catch is CancellationError { }
        let cancelled = UploadProcess()
        cancelled.cancel()
        do { try await cancelled.run(binary: URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"]) { _ in }; XCTFail("Pre-start cancellation should throw") } catch is CancellationError { }
    }

    @MainActor
    func testLiveUploadWhenExplicitlyRequested() async throws {
        guard let serial = ProcessInfo.processInfo.environment["ADBDECK_UPLOAD_SERIAL"] else {
            throw XCTSkip("Set TEST_RUNNER_ADBDECK_UPLOAD_SERIAL to opt into a real-device upload test.")
        }
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("adbdeck-test-\(id)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("test '日本語'.bin")
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        let contents = try XCTUnwrap(random.read(upToCount: 32 * 1024 * 1024))
        try random.close()
        try contents.write(to: file)
        let empty = root.appendingPathComponent("empty file.txt")
        try Data().write(to: empty)
        let folder = root.appendingPathComponent("Nested folder")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try Data("Nested content".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let adb = ADBClient()
        let remote = "/sdcard/Download/adbdeck-test-\(id)"
        _ = try await adb.run(["-s", serial, "shell", "mkdir \(RemoteFiles.shellQuote(remote))"])
        do {
            let manager = DeviceManager()
            let device = AndroidDevice(id: serial.replacingOccurrences(of: ":5555", with: ""), name: "Upload test", manufacturer: "Unknown", model: "Unknown", adbState: .connected, isAndroidLikely: true, hasCast: false)
            manager.devices = [device]
            manager.selection = device.id
            manager.currentPath = remote
            manager.currentPathAccess = .readWrite
            manager.upload([file, empty, folder])
            var sawProgress = false
            while manager.isUploading {
                if let value = manager.transfer?.fraction, value > 0, value < 1 { sawProgress = true }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertNil(manager.lastError, manager.lastError?.details ?? "")
            XCTAssertTrue(sawProgress, "Expected intermediate progress from native ADB")
            let received = try await adb.runData(["-s", serial, "exec-out", "cat \(RemoteFiles.shellQuote(RemoteFiles.joined(remote, file.lastPathComponent)))"])
            XCTAssertEqual(received, contents)
            XCTAssertEqual(manager.files.count, 3)
            let nested = try await adb.run(["-s", serial, "shell", "cat \(RemoteFiles.shellQuote(remote + "/Nested folder/child.txt"))"])
            XCTAssertEqual(nested, "Nested content")
            manager.upload([empty])
            while manager.isUploading { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertNotNil(manager.lastError, "Existing files must be protected")
            let cancelFile = root.appendingPathComponent("cancel.bin")
            try FileManager.default.copyItem(at: file, to: cancelFile)
            manager.upload([cancelFile])
            while manager.isUploading {
                if let fraction = manager.transfer?.fraction, fraction > 0 { manager.cancelUpload(); break }
                try await Task.sleep(for: .milliseconds(20))
            }
            while manager.isUploading { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertNil(manager.lastError, manager.lastError?.details ?? "")
            XCTAssertEqual(manager.files.count, 3, "Cancellation must clean up only the incomplete item")
            await manager.loadFiles(at: "/sdcard")
            XCTAssertTrue(manager.files.contains { $0.name == "Download" && $0.isDirectory }, "Storage aliases must show their contents, not the symlink itself")
        } catch {
            _ = try? await adb.run(["-s", serial, "shell", "rm -rf \(RemoteFiles.shellQuote(remote))"])
            throw error
        }
        _ = try await adb.run(["-s", serial, "shell", "rm -rf \(RemoteFiles.shellQuote(remote))"])
    }

    func testARPParserIgnoresIncompleteEntries() {
        let output = """
        ? (192.168.1.50) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]
        ? (192.168.1.51) at (incomplete) on en0 ifscope [ethernet]
        ? (192.168.1.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]
        mdns.mcast.net (224.0.0.251) at 1:0:5e:0:0:fb on en0 ifscope permanent [ethernet]
        """
        XCTAssertEqual(NetworkDiscovery.parseARP(output), ["192.168.1.50": "aa:bb:cc:dd:ee:ff"])
    }

    func testConnectedIdentifiedDevicesSortFirst() {
        let generic = AndroidDevice(id: "192.168.1.1", name: "Router", manufacturer: "Unknown", model: "Unknown", adbState: .disabled, isAndroidLikely: false, hasCast: false)
        let cast = AndroidDevice(id: "192.168.1.20", name: "Mi TV", manufacturer: "Xiaomi", model: "TV", adbState: .disabled, isAndroidLikely: true, hasCast: true)
        let connected = AndroidDevice(id: "192.168.1.50", name: "Fire TV", manufacturer: "Amazon", model: "AFTKRT", adbState: .connected, isAndroidLikely: true, hasCast: false)
        XCTAssertEqual([generic, cast, connected].sorted(by: AndroidDevice.sidebarOrder).map(\.id), [connected.id, cast.id, generic.id])
    }

    func testADBProgressAndIconEstimation() {
        XCTAssertEqual(ADBProgress.fraction(in: "[ 42%] pushing base.apk"), 0.42)
        XCTAssertEqual(ADBProgress.fraction(in: "[ 12%] pushing base.apk\r[ 87%] pushing base.apk"), 0.87)
        XCTAssertEqual(DeviceApp(packageName: "com.netflix.ninja", isSystem: false).symbol, "play.rectangle.fill")
    }

    func testStreamerTypeLabels() {
        let fire = AndroidDevice(id: "1", name: "AFTKRT", manufacturer: "Amazon", model: "AFTKRT", adbState: .connected, isAndroidLikely: true, hasCast: false)
        let onn = AndroidDevice(id: "2", name: "Living Room", manufacturer: "onn.", model: "onn. 4K Plus Streami", adbState: .disabled, isAndroidLikely: true, hasCast: true)
        let xiaomi = AndroidDevice(id: "3", name: "Mi TV Stick", manufacturer: "Xiaomi", model: "Mi TV Stick", adbState: .disabled, isAndroidLikely: true, hasCast: true)
        XCTAssertEqual([fire.typeLabel, onn.typeLabel, xiaomi.typeLabel], ["Fire TV", "onn. 4K Plus", "Xiaomi Mi TV Stick"])
        XCTAssertEqual(NetworkDiscovery.normalizedCastModel("onn. 4K Plus Streami"), "onn. 4K Plus Streaming")
    }

    func testDeviceTypeEstimationUsesStrongestAvailableSignal() {
        let car = AndroidDevice(id: "1", name: "Android", manufacturer: "Unknown", model: "Radio", adbState: .connected, isAndroidLikely: true, hasCast: false, androidCharacteristics: "automotive")
        let router = AndroidDevice(id: "2", name: "Device", manufacturer: "Unknown", model: "Unknown", adbState: .disabled, isAndroidLikely: false, hasCast: false, isGateway: true)
        let pi = AndroidDevice(id: "3", name: "Device", manufacturer: "Unknown", model: "Unknown", macAddress: "b8:27:eb:00:00:01", adbState: .disabled, isAndroidLikely: false, hasCast: false)
        let printer = AndroidDevice(id: "4", name: "Device", manufacturer: "Unknown", model: "Unknown", adbState: .disabled, isAndroidLikely: false, hasCast: false, openPorts: [9100])
        XCTAssertEqual([car.typeLabel, router.typeLabel, pi.typeLabel, printer.typeLabel], ["Android Automotive", "Likely Router", "Likely Raspberry Pi", "Likely Printer"])
        XCTAssertEqual(NetworkDiscovery.parseDefaultGateway("   gateway: 192.168.1.1\ninterface: en0"), "192.168.1.1")
    }

    func testRemoteFileParserPreservesNamesAndProtectsRoots() {
        let output = """
        total 12
        drwxrwx--- 2 root sdcard_rw 4096 2026-08-17 12:00 My Folder
        -rw-rw---- 1 root sdcard_rw 1536 2026-08-17 12:01 movie file.mkv
        lrwxrwxrwx 1 root root 21 2026-08-17 12:02 shortcut -> /storage/emulated/0
        """
        let files = RemoteFiles.parse(output, in: "/sdcard")
        XCTAssertEqual(files.map(\.name), ["My Folder", "movie file.mkv", "shortcut"])
        XCTAssertEqual(files[1].size, 1536)
        XCTAssertEqual(RemoteFiles.parent(of: "/sdcard/My Folder"), "/sdcard")
        XCTAssertEqual(RemoteFiles.locationName(for: "/sdcard/Download/Movies"), "Downloads")
        XCTAssertEqual(RemoteFiles.locationName(for: "/sdcard/Android/media/com.example"), "Android media")
        XCTAssertEqual(RemoteFiles.locationName(for: "/data/local/tmp/build.apk"), "ADB temporary files")
        XCTAssertEqual(RemoteFiles.locationName(for: "/system"), "system")
        XCTAssertTrue(RemoteFiles.shouldMeasureFolderSizes(in: "/sdcard/Download"))
        XCTAssertFalse(RemoteFiles.shouldMeasureFolderSizes(in: "/"))
        XCTAssertTrue(RemoteFiles.protectedRoots.contains("/system"))
        XCTAssertFalse(RemoteFiles.validName("../bad"))
        XCTAssertEqual(RemoteFiles.shellQuote("Andi's TV"), "'Andi'\\''s TV'")
        XCTAssertEqual(RemoteFiles.directorySizes("12\t/sdcard/My Folder\n2048 /sdcard/Movies"), [
            "/sdcard/My Folder": 12_288,
            "/sdcard/Movies": 2_097_152
        ])
    }

    func testStorageAndPerAppSizeParsing() {
        let df = """
        Filesystem 1K-blocks Used Available Use% Mounted on
        /dev/block/dm-1 1000000 750000 250000 75% /data
        """
        let stats = """
        Package Names: ["com.example.one","com.example.two"]
        App Sizes: [100,200]
        App Data Sizes: [30,40]
        Cache Sizes: [5,6]
        """
        let apps = StorageParser.appStorage(stats)
        XCTAssertEqual(apps["com.example.one"]?.total, 135)
        let capacity = StorageParser.capacity(df, appBytes: apps.values.reduce(0) { $0 + $1.total })
        XCTAssertEqual(capacity?.used, 768_000_000)
        XCTAssertEqual(capacity?.free, 256_000_000)
        XCTAssertEqual(capacity?.apps, 381)
        XCTAssertEqual(StorageParser.apkStorage("com.example.fresh\t55476224\ninvalid\n")["com.example.fresh"]?.total, 55_476_224)
        XCTAssertEqual(StorageParser.apkStorage("com.example.fresh\t55476224")["com.example.fresh"]?.isEstimate, true)
    }

    func testPerformanceParsingAndCPUDelta() {
        let first = PerformanceParser.sample("""
        cpu 100 0 50 850 0 0 0 0
        MemTotal: 1000 kB
        MemAvailable: 400 kB
        """)
        let second = PerformanceParser.sample("""
        cpu 140 0 70 890 0 0 0 0
        MemTotal: 1000 kB
        MemAvailable: 300 kB
        """)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        let performance = PerformanceParser.performance(second!, after: first!.cpu)
        XCTAssertEqual(performance.cpuFraction!, 0.6, accuracy: 0.001)
        XCTAssertEqual(performance.memoryTotal, 1_024_000)
        XCTAssertEqual(performance.memoryUsed, 716_800)
    }

    func testPowerStateAndContextualCommands() {
        XCTAssertEqual(DevicePowerState.parse("mWakefulness=Awake"), .awake)
        XCTAssertEqual(DevicePowerState.parse("mWakefulness=Asleep"), .asleep)
        XCTAssertEqual(DevicePowerState.parse("Display Power: state=OFF"), .asleep)
        XCTAssertEqual(DevicePowerAction.bootloader.arguments(serial: "tv:5555"), ["-s", "tv:5555", "reboot", "bootloader"])
        XCTAssertEqual(DevicePowerAction.shutdown.arguments(serial: "tv:5555"), ["-s", "tv:5555", "shell", "reboot -p"])
        XCTAssertTrue(AndroidDevice(id: "1", name: "Samsung TV", manufacturer: "Samsung", model: "TV", adbState: .connected, isAndroidLikely: true, hasCast: false).supportsDownloadMode)
        XCTAssertFalse(AndroidDevice(id: "2", name: "Fire TV", manufacturer: "Amazon", model: "AFTKRT", adbState: .connected, isAndroidLikely: true, hasCast: false).supportsDownloadMode)
    }

    func testADBMDNSDiscoveryIncludesClassicAndTLSDevices() {
        let output = """
        List of discovered mdns services
        adb-radio _adb._tcp 192.168.1.40:5555
        adb-phone _adb-tls-connect._tcp 192.168.1.41:37123
        adb-pair _adb-tls-pairing._tcp 192.168.1.41:39001
        """
        let endpoints = NetworkDiscovery.parseADBMDNS(output)
        XCTAssertEqual(endpoints.map(\.ip), ["192.168.1.40", "192.168.1.41"])
        XCTAssertEqual(endpoints.map(\.port), [5555, 37123])
    }

    func testADBDeckAppPackageValidation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([1]).write(to: directory.appendingPathComponent("base.apk"))
        try Data([2]).write(to: directory.appendingPathComponent("split_config.en.apk"))
        let manifest = AppBackup.Manifest(formatVersion: 1, packageName: "com.example.app", displayName: "Example", files: ["base.apk", "split_config.en.apk"])
        XCTAssertEqual(try AppBackup.apkURLs(for: manifest, in: directory).map(\.lastPathComponent), manifest.files)
        XCTAssertThrowsError(try AppBackup.apkURLs(for: .init(formatVersion: 1, packageName: "com.example.app", displayName: "Example", files: ["../base.apk"]), in: directory))
        XCTAssertThrowsError(try AppBackup.apkURLs(for: .init(formatVersion: 1, packageName: "bad; rm -rf", displayName: "Example", files: ["base.apk"]), in: directory))
        XCTAssertEqual(AppBackup.safeName("TV/App: Demo"), "TV-App- Demo")
    }

    func testAPKMSelectsCompatibleArchitectureAndDensity() throws {
        let files = ["base.apk", "split_config.arm64_v8a.apk", "split_config.armeabi_v7a.apk", "split_config.en.apk", "split_config.hdpi.apk", "split_config.xhdpi.apk"]
        XCTAssertEqual(try APKM.selectedFiles(from: files, supportedABIs: "armeabi-v7a,armeabi", density: 300),
                       ["base.apk", "split_config.armeabi_v7a.apk", "split_config.en.apk", "split_config.xhdpi.apk"])
        XCTAssertEqual(try APKM.selectedFiles(from: files, supportedABIs: "arm64-v8a,armeabi-v7a", density: 240),
                       ["base.apk", "split_config.arm64_v8a.apk", "split_config.en.apk", "split_config.hdpi.apk"])
        XCTAssertThrowsError(try APKM.selectedFiles(from: files, supportedABIs: "x86", density: 320))
        XCTAssertEqual(APKM.density(from: "Physical density: 240\nOverride density: 320"), 320)
    }

    func testAPKManifestPackageValidation() throws {
        let manifest = Data(base64Encoded: "AwAIAJQAAAABABwAVAAAAAMAAAAAAAAAAAEAACgAAAAAAAAAAAAAAAsAAAAVAAAACAhtYW5pZmVzdAAHB3BhY2thZ2UAEhJjb20uZXhhbXBsZS5wbGF5ZXIAAAACARAAOAAAAAEAAAD//////////wAAAAAUABQAAQAAAAAAAAD/////AQAAAAIAAAAIAAADAgAAAA==")!
        XCTAssertEqual(try APKManifest.packageName(in: manifest), "com.example.player")
        XCTAssertEqual(try APKManifest.metadata(in: manifest).version, AppVersion(code: nil, name: nil))
        XCTAssertThrowsError(try APKManifest.packageName(in: manifest.prefix(24)))
        XCTAssertFalse(APKManifest.validPackageName("bad; command"))
    }

    func testVersionComparisonChoosesSafeInstallAction() {
        let installed = AppVersion(code: 10, name: "1.0")
        let update = InstallRequest(url: URL(fileURLWithPath: "/new.apk"), packageName: "com.example.app", incoming: AppVersion(code: 11, name: "1.1"), installed: installed)
        XCTAssertEqual(update.mode, .update)
        XCTAssertEqual(update.actionTitle, "Update")
        XCTAssertTrue(update.summary.contains("keeps the app and its data"))

        let downgrade = InstallRequest(url: URL(fileURLWithPath: "/old.apk"), packageName: "com.example.app", incoming: AppVersion(code: 9, name: "0.9"), installed: installed)
        XCTAssertEqual(downgrade.mode, .replace)
        XCTAssertEqual(downgrade.actionTitle, "Replace")
        XCTAssertTrue(downgrade.summary.contains("older"))

        XCTAssertEqual(PackageVersionParser.version("versionCode=42 minSdk=23\nversionName=2.4.0"), AppVersion(code: 42, name: "2.4.0"))
    }

    func testInstallOutputRequiresExactSuccessAndExplainsFailures() throws {
        XCTAssertNoThrow(try InstallOutput.requireSuccess("Performing Streamed Install\nSuccess"))
        XCTAssertThrowsError(try InstallOutput.requireSuccess("Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]", removedExistingApp: true)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("enough free storage"))
            XCTAssertTrue(message.contains("already removed"))
            XCTAssertTrue(message.contains("INSTALL_FAILED_INSUFFICIENT_STORAGE"))
        }
        XCTAssertThrowsError(try InstallOutput.requireSuccess("Not successful"))
        let deprecated = InstallOutput.details(for: "Failure [INSTALL_FAILED_DEPRECATED_SDK_VERSION: App package must target at least SDK version 23, but found 22]")
        XCTAssertTrue(deprecated.contains("outdated Android API"))
        XCTAssertTrue(deprecated.contains("23, but found 22"))
    }

    func testPackageInstallAndUpdateDates() {
        let dates = PackageMetadataParser.dates("""
          Package [com.example.old] (abc):
            firstInstallTime=2025-01-02 03:04:05
            lastUpdateTime=2025-02-03 04:05:06
          Package [com.example.new] (def):
            firstInstallTime=2026-08-17 19:30:00
            lastUpdateTime=2026-08-17 19:31:00
              firstInstallTime=1970-01-01 00:00:00
          Package [com.example.unknown] (ghi):
            firstInstallTime=not-a-date
        """)
        XCTAssertEqual(dates.count, 2)
        XCTAssertNotNil(dates["com.example.old"]?.installed)
        XCTAssertGreaterThan(dates["com.example.new"]!.installed!, dates["com.example.old"]!.installed!)
        XCTAssertGreaterThan(dates["com.example.new"]!.updated!, dates["com.example.new"]!.installed!)
        XCTAssertEqual(Calendar.current.component(.year, from: dates["com.example.new"]!.installed!), 2026)
        XCTAssertNil(dates["com.example.unknown"]?.installed)
    }

    func testOptimizationReportsOnlyRecoveredResources() {
        let recovered = OptimizationResult(freeBefore: 1_000, freeAfter: 1_600, memoryBefore: 900, memoryAfter: 500)
        XCTAssertEqual(recovered.storageRecovered, 600)
        XCTAssertEqual(recovered.memoryReleased, 400)
        let unchanged = OptimizationResult(freeBefore: 1_000, freeAfter: 900, memoryBefore: 500, memoryAfter: 700)
        XCTAssertEqual(unchanged.storageRecovered, 0)
        XCTAssertEqual(unchanged.memoryReleased, 0)
    }

    func testRemoteInputBuildsSafeKeyboardCommands() throws {
        XCTAssertEqual(try RemoteInput.command(for: "Hello TV\n100%"), "input text 'Hello'; input keyevent KEYCODE_SPACE; input text 'TV'; input keyevent KEYCODE_ENTER; input text '100%'")
        XCTAssertEqual(try RemoteInput.command(for: "Andi's"), "input text 'Andi'\\''s'")
        XCTAssertThrowsError(try RemoteInput.command(for: "📺"))
        XCTAssertThrowsError(try RemoteInput.command(for: String(repeating: "a", count: 501)))
    }

    func testActivityParserFindsForegroundAndUniqueRecentApps() {
        let activities = """
          mResumedActivity: ActivityRecord{abc u0 com.netflix.ninja/.MainActivity t9}
          ResumedActivity: ActivityRecord{abc u0 com.netflix.ninja/.MainActivity t9}
        """
        let recents = """
          * Recent #0: Task{abc A=100:com.netflix.ninja U=0}
          * Recent #1: Task{def I=org.smarttube.stable/.MainActivity U=0}
          * Recent #2: Task{ghi A=101:com.netflix.ninja U=0}
        """
        XCTAssertEqual(ActivityParser.foreground(activities), "com.netflix.ninja")
        XCTAssertEqual(ActivityParser.recents(recents), ["com.netflix.ninja", "org.smarttube.stable"])
        XCTAssertNil(ActivityParser.foreground("mResumedActivity: null"))
    }

    func testLauncherParserFindsComponentsAndProtectsFallbacks() {
        let output = """
        3 activities found:
          Activity #0:
            priority=950 isDefault=true
            com.amazon.tv.launcher/.ui.HomeActivity_vNext
          Activity #1:
            com.example.launcher/com.example.launcher.HomeActivity
          Activity #2:
            com.amazon.tv.settings.v2/.system.FallbackHome
        """
        let components = LauncherParser.components(output)
        XCTAssertEqual(components, ["com.amazon.tv.launcher/.ui.HomeActivity_vNext", "com.example.launcher/com.example.launcher.HomeActivity", "com.amazon.tv.settings.v2/.system.FallbackHome"])
        XCTAssertFalse(DeviceLauncher(component: components[0], name: "Fire TV Home").isFallback)
        XCTAssertTrue(DeviceLauncher(component: components[0], name: "Fire TV Home").isPlatformHome)
        XCTAssertTrue(DeviceLauncher(component: components[2], name: "Fallback").isFallback)
    }

    func testAppLabelsAndDisableSafety() {
        XCTAssertEqual(DeviceApp(packageName: "com.example.browser", isSystem: false).category, "Browser")
        XCTAssertNil(AppControlSafety.disableReason(for: "com.vendor.telemetry", currentLauncher: nil))
        XCTAssertNotNil(AppControlSafety.disableReason(for: "com.android.systemui", currentLauncher: nil))
        XCTAssertNotNil(AppControlSafety.disableReason(for: "com.example.home", currentLauncher: "com.example.home"))
    }

    func testLauncherCompatibilityDetectsPlayProtectedBuilds() {
        XCTAssertTrue(LauncherCompatibility.requiresGooglePlayLicense("com.pairip.licensecheck.LicenseActivity"))
        XCTAssertFalse(LauncherCompatibility.requiresGooglePlayLicense("com.example.launcher.MainActivity"))
    }

    func testFireTVHelperPreservesOtherAccessibilityServices() {
        XCTAssertEqual(FireTVHomeHelper.service, "com.andi.adbdeck.helper/com.andi.adbdeck.helper.HomeRedirectService")
        let existing = "com.example.reader/.Service:com.example.remote/.Service"
        let enabled = FireTVHomeHelper.accessibilityServices(existing, enabling: true)
        XCTAssertTrue(enabled.contains(existing))
        XCTAssertTrue(enabled.contains(FireTVHomeHelper.service))
        XCTAssertEqual(FireTVHomeHelper.accessibilityServices(enabled, enabling: false), existing)
    }

    func testFireTVHelperTreatsUnsetOriginalHomeAsMissing() {
        XCTAssertNil(FireTVHomeHelper.storedComponent("null\n"))
        XCTAssertNil(FireTVHomeHelper.storedComponent("  \n"))
        XCTAssertEqual(FireTVHomeHelper.storedComponent("com.amazon.tv.launcher/.ui.HomeActivity_vNext\n"),
                       "com.amazon.tv.launcher/.ui.HomeActivity_vNext")
    }

    func testAppInspectionScreenMappingAndMediaParsing() {
        let inspection = AppInspectionParser.parse("""
          versionCode=2400 minSdk=17 targetSdk=34
          versionName=32.10
          User 0: installed=true suspended=false stopped=false enabled=0
            runtime permissions:
              android.permission.CAMERA: granted=true, flags=[ USER_SET]
              android.permission.RECORD_AUDIO: granted=false, flags=[]
          User 10: installed=false
        """, supportsCacheOnlyClear: true)
        XCTAssertEqual(inspection.versionName, "32.10")
        XCTAssertEqual(inspection.versionCode, "2400")
        XCTAssertEqual(inspection.permissions, [AppPermission(name: "android.permission.CAMERA", granted: true), AppPermission(name: "android.permission.RECORD_AUDIO", granted: false)])
        XCTAssertTrue(inspection.supportsCacheOnlyClear)

        let center = ScreenGeometry.devicePoint(at: CGPoint(x: 200, y: 150), in: CGSize(width: 400, height: 300), imageSize: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(center?.x ?? 0, 960, accuracy: 0.01)
        XCTAssertEqual(center?.y ?? 0, 540, accuracy: 0.01)
        XCTAssertNil(ScreenGeometry.devicePoint(at: CGPoint(x: 10, y: 10), in: CGSize(width: 400, height: 300), imageSize: CGSize(width: 1920, height: 1080)))

        let media = MediaSessionParser.parse("""
          Media button session is org.smarttube.stable/org.smarttube.stable (userId=0)
          Sessions Stack:
            package=org.smarttube.stable
            state=PlaybackState {state=PLAYING(3), position=0}
            metadata: size=6, description=Example Video, Example Channel, null
        """)
        XCTAssertEqual(media, MediaSessionInfo(packageName: "org.smarttube.stable", state: "Playing", title: "Example Video"))
    }

    func testDeviceArchitectureRecommendationAndErrorFormatting() {
        let device = AndroidDevice(id: "192.168.1.50", name: "Fire TV", manufacturer: "Amazon", model: "AFTKRT", adbState: .connected, isAndroidLikely: true, hasCast: false, supportedABIs: "armeabi-v7a,armeabi", androidVersion: "11", apiLevel: "30")
        XCTAssertEqual(device.recommendedAPKArchitecture, "ARMv7 · armeabi-v7a (32-bit)")
        let failure = OperationFailure(operation: "Install", details: "This app does not support the device architecture.\n\nDevice response:\nINSTALL_FAILED_NO_MATCHING_ABIS", device: device)
        XCTAssertEqual(failure.summary, "This app does not support the device architecture.")
        XCTAssertEqual(failure.technicalDetails, "INSTALL_FAILED_NO_MATCHING_ABIS")
        let commandFailure = OperationFailure(operation: "Browse", details: "Command: adb shell ls\nExit code: 1\n\nPermission denied", device: device)
        XCTAssertEqual(commandFailure.summary, "Permission denied")
        XCTAssertTrue(commandFailure.technicalDetails?.hasPrefix("Command:") == true)
    }

}
