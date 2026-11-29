import XCTest
@testable import ADB_Deck

final class FeatureTests: XCTestCase {
    func testZipWriterRoundTripsThroughZipArchiveAndInstallsAsADBDeck() throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = folder.appendingPathComponent("base.apk")
        let split = folder.appendingPathComponent("split_config.arm64_v8a.apk")
        for url in [base, split] {
            var apk = ZipBuilder()
            apk.add("AndroidManifest.xml", AXMLBuilder.manifest(package: "com.example.clone"))
            try apk.build().write(to: url)
        }
        let manifest = folder.appendingPathComponent("manifest.json")
        try Data(#"{"displayName":"Clone Test","files":["base.apk","split_config.arm64_v8a.apk"]}"#.utf8).write(to: manifest)
        let bundle = folder.appendingPathComponent("Clone.adbdeck")
        try ZipWriter.write([("manifest.json", manifest), ("base.apk", base), ("split_config.arm64_v8a.apk", split)], to: bundle)

        let archive = try ZipArchive(url: bundle)
        XCTAssertEqual(archive.entries.map(\.name), ["manifest.json", "base.apk", "split_config.arm64_v8a.apk"])
        XCTAssertEqual(try archive.data(for: archive.entries[1]), try Data(contentsOf: base))

        let package = try AppPackage.open(bundle)
        defer { package.cleanUp() }
        XCTAssertEqual(package.metadata.packageName, "com.example.clone")
        XCTAssertEqual(package.displayName, "Clone Test")
        XCTAssertEqual(package.apks.count, 2)
        XCTAssertEqual(package.apks.first?.lastPathComponent, "base.apk")
    }

    func testCRC32MatchesKnownVectorAndChains() {
        let data = Data("123456789".utf8)
        XCTAssertEqual(ZipWriter.crc32(data), 0xCBF4_3926)
        XCTAssertEqual(ZipWriter.crc32(data.suffix(4), seed: ZipWriter.crc32(data.prefix(5))), 0xCBF4_3926)
    }

    func testDiskstatsParsing() {
        let output = """
        Latency: 2ms
        Package Names: ["com.a","com.b"]
        App Sizes: [100,200]
        App Data Sizes: [10,20]
        Cache Sizes: [1,2]
        """
        let sizes = AppStorageParser.diskstats(output)
        XCTAssertEqual(sizes["com.a"]?.total, 111)
        XCTAssertEqual(sizes["com.b"], AppStorage(code: 200, data: 20, cache: 2))
        XCTAssertTrue(AppStorageParser.diskstats("garbage").isEmpty)
        XCTAssertEqual(AppStorageParser.apkSizes("com.c\t4096\nbad line\ncom.d\t0")["com.c"]?.isEstimate, true)
        XCTAssertNil(AppStorageParser.apkSizes("com.d\t0")["com.d"])
    }

    func testPackageDatesUseLatestValue() throws {
        let output = """
          Package [com.example] (abc):
            firstInstallTime=2024-01-02 03:04:05
            lastUpdateTime=2024-03-01 00:00:00
            lastUpdateTime=2024-05-01 00:00:00
          Package [com.other] (def):
            firstInstallTime=2023-06-01 12:00:00
        """
        let dates = AppStorageParser.dates(output)
        let calendar = Calendar(identifier: .gregorian)
        XCTAssertEqual(calendar.component(.month, from: try XCTUnwrap(dates["com.example"]?.updated)), 5)
        XCTAssertEqual(calendar.component(.year, from: try XCTUnwrap(dates["com.other"]?.installed)), 2023)
        XCTAssertNil(dates["com.other"]?.updated)
    }

    func testAppSortOrders() {
        var big = DeviceApp(packageName: "com.big", isSystem: false)
        big.storage = AppStorage(code: 900, data: 0, cache: 0)
        big.installedAt = Date(timeIntervalSince1970: 10)
        var small = DeviceApp(packageName: "com.small", isSystem: false)
        small.storage = AppStorage(code: 10, data: 0, cache: 0)
        small.installedAt = Date(timeIntervalSince1970: 20)
        let unknown = DeviceApp(packageName: "com.alpha", isSystem: false)
        let apps = [small, unknown, big]
        XCTAssertEqual(AppSort.size.sorted(apps).map(\.packageName), ["com.big", "com.small", "com.alpha"])
        XCTAssertEqual(AppSort.installed.sorted(apps).map(\.packageName), ["com.small", "com.big", "com.alpha"])
        XCTAssertEqual(AppSort.name.sorted(apps).map(\.packageName), ["com.alpha", "com.big", "com.small"])
    }

    func testMediaSessionParsing() {
        let output = """
        Sessions Stack - have 2 sessions:
          ExoPlayer /com.netflix.ninja (userId=0)
            package=com.netflix.ninja
            state=PlaybackState {state=3, position=1000}
            metadata: size=3, description=Stranger Things, S1, null
          Other
            package=com.spotify.tv.android
            state=PlaybackState {state=2, position=0}
        Media button session is com.netflix.ninja/ExoPlayer (userId=0)
        """
        let session = MediaSessionInfo.parse(output)
        XCTAssertEqual(session?.packageName, "com.netflix.ninja")
        XCTAssertEqual(session?.state, "Playing")
        XCTAssertEqual(session?.title, "Stranger Things")
        XCTAssertNil(MediaSessionInfo.parse("no sessions"))
    }

    func testRecentsParsingDeduplicates() {
        let output = """
          * Recent #0: Task{a #12 type=standard A=10123:com.netflix.ninja U=0}
          * Recent #1: Task{b #13 type=standard I=com.spocky.projengmenu/.ui.Home}
          * Recent #2: Task{c #14 type=standard A=10123:com.netflix.ninja U=0}
        """
        XCTAssertEqual(ActivityParser.recents(output), ["com.netflix.ninja", "com.spocky.projengmenu"])
    }

    func testDownloadModeOnlyForSamsung() {
        var device = DeviceRecord(endpoint: ADBEndpoint(host: "10.0.0.2"), name: "TV", manufacturer: "Amazon", model: "AFTMM")
        XCTAssertFalse(PowerAction.available(for: device).contains(.download))
        device.manufacturer = "Samsung"
        XCTAssertTrue(PowerAction.available(for: device).contains(.download))
    }

    func testADBDeckIsSupportedInstallType() {
        XCTAssertTrue(AppPackage.supportedExtensions.contains("adbdeck"))
    }
}
