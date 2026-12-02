import XCTest
@testable import MolanziVoice

final class LegacyDataTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("molanzi-legacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testTheOldFolderMovesWhenTheNewOneIsMissing() throws {
        let old = root.appendingPathComponent("Olanzi"), new = root.appendingPathComponent("Molanzi")
        try FileManager.default.createDirectory(at: old.appendingPathComponent("Models"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: old.appendingPathComponent("host-keymap.json"))
        LegacyData.moveFolder(from: old, to: new)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.appendingPathComponent("host-keymap.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.appendingPathComponent("Models").path))
    }

    func testItemsAlreadyInTheNewFolderAreKept() throws {
        let old = root.appendingPathComponent("Olanzi"), new = root.appendingPathComponent("Molanzi")
        for folder in [old, new] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("old".utf8).write(to: old.appendingPathComponent("meetings.json"))
        try Data("old".utf8).write(to: old.appendingPathComponent("dictation-history.json"))
        try Data("new".utf8).write(to: new.appendingPathComponent("meetings.json"))
        LegacyData.moveFolder(from: old, to: new)
        XCTAssertEqual(try String(contentsOf: new.appendingPathComponent("meetings.json"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: new.appendingPathComponent("dictation-history.json"), encoding: .utf8), "old")
    }

    func testPreferencesCopyOnceWithoutOverwritingNewSettings() throws {
        let suite = "molanzi-legacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "localModelsOnAir")
        LegacyData.copyPreferences(from: ["localModelsOnAir": false, "meetingOffersDisabled": true], into: defaults)
        XCTAssertTrue(defaults.bool(forKey: "localModelsOnAir"))
        XCTAssertTrue(defaults.bool(forKey: "meetingOffersDisabled"))
    }
}
