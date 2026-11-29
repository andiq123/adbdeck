import XCTest
@testable import ADB_Deck

final class ZipArchiveTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws { folder = try temporaryDirectory() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// ~700 KB mixing compressible text and pseudo-random bytes, so inflate crosses several 256 KB buffers.
    private func largePayload() -> Data {
        var data = Data(String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 8000).utf8)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for _ in 0..<350_000 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            data.append(UInt8(truncatingIfNeeded: state >> 33))
        }
        return data
    }

    func testCRC32KnownValue() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testReadsStoredEntries() throws {
        var zip = ZipBuilder()
        zip.add("hello.txt", Data("Hello, ZIP!".utf8))
        zip.add("dir/empty.bin", Data())
        zip.add("info.json", Data(#"{"app_name":"Demo"}"#.utf8))
        zip.localExtra = Data([0xCA, 0xFE, 0x04, 0x00, 1, 2, 3, 4])
        zip.comment = "archive comment"
        let archive = try ZipArchive(url: try write(zip.build(), "stored.zip"))

        XCTAssertEqual(archive.entries.map(\.name), ["hello.txt", "dir/empty.bin", "info.json"])
        let hello = try XCTUnwrap(archive.entry(named: "hello.txt"))
        XCTAssertEqual(hello.method, 0)
        XCTAssertEqual(hello.uncompressedSize, 11)
        XCTAssertEqual(try archive.data(for: hello), Data("Hello, ZIP!".utf8))
        XCTAssertEqual(try archive.data(for: try XCTUnwrap(archive.entry(named: "dir/empty.bin"))), Data())
        XCTAssertNil(archive.entry(named: "missing"))
    }

    func testReadsDeflatedEntriesAndExtractsLargeOnes() throws {
        let large = largePayload()
        let small = Data(String(repeating: "abc", count: 100).utf8)
        var zip = ZipBuilder()
        zip.add("small.txt", small, deflate: true)
        zip.add("big.bin", large, deflate: true)
        zip.add("raw.bin", large.prefix(300_000))
        let archive = try ZipArchive(url: try write(zip.build(), "deflate.zip"))

        let smallEntry = try XCTUnwrap(archive.entry(named: "small.txt"))
        XCTAssertEqual(smallEntry.method, 8)
        XCTAssertLessThan(smallEntry.compressedSize, smallEntry.uncompressedSize)
        XCTAssertEqual(try archive.data(for: smallEntry), small)

        let bigEntry = try XCTUnwrap(archive.entry(named: "big.bin"))
        XCTAssertEqual(bigEntry.uncompressedSize, Int64(large.count))
        let destination = folder.appendingPathComponent("big.out")
        try archive.extract(bigEntry, to: destination)
        let extracted = try Data(contentsOf: destination)
        XCTAssertEqual(extracted.count, large.count)
        XCTAssertEqual(CRC32.checksum(extracted), CRC32.checksum(large))

        let rawDestination = folder.appendingPathComponent("raw.out")
        try archive.extract(try XCTUnwrap(archive.entry(named: "raw.bin")), to: rawDestination)
        XCTAssertEqual(try Data(contentsOf: rawDestination), large.prefix(300_000))

        XCTAssertThrowsError(try archive.data(for: bigEntry, limit: 1024))
    }

    func testRejectsNonZipAndDamagedData() throws {
        XCTAssertThrowsError(try ZipArchive(url: try write(Data("definitely not a zip file".utf8), "text.zip")))
        XCTAssertThrowsError(try ZipArchive(url: try write(Data(), "empty.zip")))

        var zip = ZipBuilder()
        zip.add("a.txt", Data("a".utf8))
        var damaged = zip.build()
        damaged[0] = 0
        let archive = try ZipArchive(url: try write(damaged, "damaged.zip"))
        XCTAssertThrowsError(try archive.data(for: archive.entries[0]))
    }
}

final class APKManifestTests: XCTestCase {
    func testParsesUTF8Manifest() throws {
        let metadata = try APKManifest.metadata(in: AXMLBuilder.manifest())
        XCTAssertEqual(metadata.packageName, "com.example.app")
        XCTAssertEqual(metadata.version.code, 42)
        XCTAssertEqual(metadata.version.name, "1.2.3")
    }

    func testParsesUTF16ManifestAndTypedStrings() throws {
        let metadata = try APKManifest.metadata(in: AXMLBuilder.manifest(versionCode: 1_000_007, versionName: "2.0 beta", utf8: false, rawVersionName: false))
        XCTAssertEqual(metadata.packageName, "com.example.app")
        XCTAssertEqual(metadata.version, AppVersion(code: 1_000_007, name: "2.0 beta"))
    }

    func testParsesLongStringsWithTwoByteLengths() throws {
        let package = "com." + String(repeating: "a", count: 200)
        XCTAssertEqual(try APKManifest.metadata(in: AXMLBuilder.manifest(package: package)).packageName, package)
        XCTAssertEqual(try APKManifest.metadata(in: AXMLBuilder.manifest(package: package, utf8: false)).packageName, package)
    }

    func testParsesFromNonZeroIndexedData() throws {
        let data = (Data([1, 2, 3]) + AXMLBuilder.manifest()).dropFirst(3)
        XCTAssertEqual(try APKManifest.metadata(in: data).packageName, "com.example.app")
    }

    func testRejectsInvalidManifests() {
        let valid = AXMLBuilder.manifest()
        XCTAssertThrowsError(try APKManifest.metadata(in: Data()))
        XCTAssertThrowsError(try APKManifest.metadata(in: Data("<manifest package=\"a.b\"/>".utf8)))
        XCTAssertThrowsError(try APKManifest.metadata(in: valid.prefix(valid.count - 10)))
        XCTAssertThrowsError(try APKManifest.metadata(in: AXMLBuilder.manifest(package: "nodots")))
        XCTAssertThrowsError(try APKManifest.metadata(in: AXMLBuilder.manifest(package: "com.bad name")))
        XCTAssertThrowsError(try APKManifest.metadata(in: AXMLBuilder.document([AXMLBuilder.stringPool(["manifest"], utf8: true)])))
        var corrupt = valid
        corrupt[15] = 0x7F
        XCTAssertThrowsError(try APKManifest.metadata(in: corrupt))
    }

    func testValidPackageName() {
        XCTAssertTrue(APKManifest.validPackageName("com.example.app"))
        XCTAssertTrue(APKManifest.validPackageName("org.my_app2.x"))
        for invalid in ["", "com", "com.", ".com", "com..app", "com.ex ample", "com.ex-ample", "com.app;rm"] {
            XCTAssertFalse(APKManifest.validPackageName(invalid), invalid)
        }
    }
}

final class AppPackageTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws { folder = try temporaryDirectory() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func apk(package: String = "com.example.app") -> Data {
        var zip = ZipBuilder()
        zip.add("AndroidManifest.xml", AXMLBuilder.manifest(package: package), deflate: true)
        zip.add("classes.dex", Data(repeating: 7, count: 512))
        return zip.build()
    }

    func testOpensPlainAPK() throws {
        let url = folder.appendingPathComponent("Example.apk")
        try apk().write(to: url)
        let package = try AppPackage.open(url)
        defer { package.cleanUp() }
        XCTAssertEqual(package.metadata.packageName, "com.example.app")
        XCTAssertEqual(package.displayName, "Example")
        XCTAssertEqual(package.apks.count, 1)
        XCTAssertEqual(try package.selectedAPKs(supportedABIs: nil, density: nil).count, 1)
    }

    func testOpensAPKMAndSelectsSplits() throws {
        var bundle = ZipBuilder()
        bundle.add("info.json", Data(#"{"app_name":"Example App"}"#.utf8))
        for name in ["split_config.armeabi_v7a.apk", "base.apk", "split_config.arm64_v8a.apk", "split_config.xxhdpi.apk", "split_config.mdpi.apk"] {
            bundle.add(name, apk())
        }
        let url = folder.appendingPathComponent("example.apkm")
        try bundle.build().write(to: url)
        let package = try AppPackage.open(url)
        defer { package.cleanUp() }
        XCTAssertEqual(package.displayName, "Example App")
        XCTAssertEqual(package.apks.first?.lastPathComponent, "base.apk")
        XCTAssertEqual(package.apks.count, 5)
        XCTAssertTrue(package.isSplit)
        let selected = try package.selectedAPKs(supportedABIs: "arm64-v8a,armeabi-v7a", density: 440).map(\.lastPathComponent)
        XCTAssertEqual(Set(selected), ["base.apk", "split_config.arm64_v8a.apk", "split_config.xxhdpi.apk"])
    }

    func testRejectsSplitsFromAnotherApp() throws {
        var bundle = ZipBuilder()
        bundle.add("base.apk", apk())
        bundle.add("split_config.arm64_v8a.apk", apk(package: "com.other.app"))
        let url = folder.appendingPathComponent("mixed.apks")
        try bundle.build().write(to: url)
        XCTAssertThrowsError(try AppPackage.open(url))
    }

    func testRejectsUnsupportedExtensions() throws {
        let url = folder.appendingPathComponent("archive.zip")
        try apk().write(to: url)
        XCTAssertThrowsError(try AppPackage.open(url))
    }
}

final class SplitSelectionTests: XCTestCase {
    private let apkm = ["base.apk", "split_config.arm64_v8a.apk", "split_config.armeabi_v7a.apk",
                        "split_config.xxhdpi.apk", "split_config.mdpi.apk", "split_config.en.apk"]

    func testAPKMSelectsArchitectureAndDensity() throws {
        XCTAssertEqual(try SplitSelection.select(apkm, supportedABIs: "arm64-v8a,armeabi-v7a,armeabi", density: 420),
                       ["base.apk", "split_config.arm64_v8a.apk", "split_config.xxhdpi.apk", "split_config.en.apk"])
        XCTAssertEqual(try SplitSelection.select(apkm, supportedABIs: "armeabi-v7a,armeabi", density: 160),
                       ["base.apk", "split_config.armeabi_v7a.apk", "split_config.mdpi.apk", "split_config.en.apk"])
        XCTAssertEqual(try SplitSelection.select(apkm, supportedABIs: "armeabi-v7a", density: nil).count, 4)
    }

    func testXAPKNaming() throws {
        let xapk = ["com.example.app.apk", "config.arm64_v8a.apk", "config.x86_64.apk", "config.xhdpi.apk", "config.hdpi.apk", "config.tvdpi.apk"]
        XCTAssertEqual(try SplitSelection.select(xapk, supportedABIs: "x86_64,x86", density: 213),
                       ["com.example.app.apk", "config.x86_64.apk", "config.tvdpi.apk"])
        XCTAssertEqual(try SplitSelection.select(xapk, supportedABIs: "arm64-v8a", density: 300),
                       ["com.example.app.apk", "config.arm64_v8a.apk", "config.xhdpi.apk"])
    }

    func testABIMismatchThrows() {
        XCTAssertThrowsError(try SplitSelection.select(apkm, supportedABIs: "x86_64,x86", density: 320))
        XCTAssertThrowsError(try SplitSelection.select(apkm, supportedABIs: nil, density: 320))
        XCTAssertEqual(try SplitSelection.select(["base.apk", "split_config.en.apk"], supportedABIs: nil, density: nil),
                       ["base.apk", "split_config.en.apk"])
    }

    func testDensityParsing() {
        XCTAssertEqual(SplitSelection.density(from: "Physical density: 320\nOverride density: 240"), 240)
        XCTAssertEqual(SplitSelection.density(from: "Physical density: 480\n"), 480)
        XCTAssertNil(SplitSelection.density(from: ""))
    }
}
