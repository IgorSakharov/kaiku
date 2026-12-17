import XCTest
import KaikuCore

final class StorageProfileTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private var registry: ProfileRegistry!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaiku-profiles-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        source = root.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        registry = ProfileRegistry(fileURL: root.appendingPathComponent("config/profiles.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func library(_ name: String = "work") throws -> LocalLibrary {
        try LocalLibrary.create(at: root.appendingPathComponent(name, isDirectory: true))
    }

    @discardableResult
    private func call(_ name: String, title: String = "Standup", date: TimeInterval = 1_800_000_000,
                      status: RecordingStatus = .done, files: [String: String] = [:]) throws -> RecordingFolder {
        let folder = RecordingFolder(url: source.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try folder.saveMeta(RecordingMeta(title: title, date: Date(timeIntervalSince1970: date), durationSeconds: 60,
                                          language: "auto", status: status, tags: ["team"], source: "Zoom"))
        for (file, body) in files {
            try Data(body.utf8).write(to: folder.url.appendingPathComponent(file))
        }
        return folder
    }

    // MARK: Profiles

    func testNoProfilesBeforeAnyIsCreated() throws {
        XCTAssertEqual(try registry.profiles(), [])
        XCTAssertNil(try registry.activeProfile())
    }

    func testFirstProfileBecomesActiveAndSecondDoesNot() throws {
        let work = try registry.createLocal(name: "Work", directory: root.appendingPathComponent("work"))
        try registry.createLocal(name: "Home", directory: root.appendingPathComponent("home"))
        XCTAssertEqual(try registry.activeProfile()?.id, work.id)
        XCTAssertEqual(try registry.profiles().map(\.name), ["Work", "Home"])
    }

    func testActiveProfileSurvivesReload() throws {
        try registry.createLocal(name: "Work", directory: root.appendingPathComponent("work"))
        let home = try registry.createLocal(name: "Home", directory: root.appendingPathComponent("home"))
        try registry.activate(home.id)
        XCTAssertEqual(try ProfileRegistry(fileURL: registry.fileURL).activeProfile()?.id, home.id)
    }

    func testTwoProfilesCannotShareAFolder() throws {
        let dir = root.appendingPathComponent("work")
        try registry.createLocal(name: "Work", directory: dir)
        XCTAssertThrowsError(try registry.createLocal(name: "Again", directory: dir))
    }

    func testEmptyNameIsRefused() throws {
        XCTAssertThrowsError(try registry.createLocal(name: "  ", directory: root.appendingPathComponent("work")))
    }

    func testRename() throws {
        let p = try registry.createLocal(name: "Work", directory: root.appendingPathComponent("work"))
        try registry.rename(p.id, to: "Office")
        XCTAssertEqual(try registry.profiles().map(\.name), ["Office"])
    }

    func testRemoveKeepsTheLibraryOnDisk() throws {
        let dir = root.appendingPathComponent("work")
        let p = try registry.createLocal(name: "Work", directory: dir)
        try registry.remove(p.id)
        XCTAssertEqual(try registry.profiles(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(LocalLibrary.databaseName).path))
    }

    func testBrokenRegistryFileIsNotOverwritten() throws {
        try FileManager.default.createDirectory(at: registry.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: registry.fileURL)
        XCTAssertThrowsError(try registry.createLocal(name: "Work", directory: root.appendingPathComponent("work")))
        XCTAssertEqual(try String(contentsOf: registry.fileURL, encoding: .utf8), "not json")
    }

    func testOpeningAMissingLibraryDoesNotCreateOne() throws {
        let dir = root.appendingPathComponent("gone")
        let profile = Profile(name: "Gone", storage: .local(path: dir.path))
        XCTAssertThrowsError(try profile.openMeetings())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    // MARK: Reading what was imported

    func testProfileReadsImportedMeeting() throws {
        let folder = try call("2027-01-15_1000_standup", files: [
            "transcript.md": "# Standup\n\nПривет",
            "summary.md": "Short summary",
            "live-summary.md": "- live bullet",
            "segments.json": #"[{"start":0,"end":2,"text":"Привет","speaker":"Me"}]"#,
            "action-items.json": #"[{"id":"a1","text":"Ship it","sentTo":[]}]"#,
        ])
        let dir = root.appendingPathComponent("work")
        let profile = try registry.createLocal(name: "Work", directory: dir)
        _ = try LegacyImport.run(from: source, into: LocalLibrary.open(at: dir))

        let reader = try profile.openMeetings()
        let meeting = try XCTUnwrap(try reader.meetings().first)
        XCTAssertEqual(meeting.meta.title, "Standup")
        XCTAssertEqual(meeting.meta.tags, ["team"])
        XCTAssertEqual(meeting.meta.source, "Zoom")
        XCTAssertEqual(meeting.ref, CallLibrary.id(for: folder))
        let content = try XCTUnwrap(try reader.content(of: meeting.id))
        XCTAssertEqual(content.transcript, "# Standup\n\nПривет")
        XCTAssertEqual(content.summary, "Short summary")
        XCTAssertEqual(content.liveSummary, "- live bullet")
        XCTAssertEqual(content.segments?.map(\.text), ["Привет"])
        XCTAssertEqual(content.actionItems.map(\.text), ["Ship it"])
    }

    func testMeetingsAreLatestFirst() throws {
        try call("old", title: "Old", date: 1_700_000_000)
        try call("new", title: "New", date: 1_800_000_000)
        let lib = try library()
        _ = try LegacyImport.run(from: source, into: lib)
        XCTAssertEqual(try lib.meetings().map(\.meta.title), ["New", "Old"])
    }

    func testLookupByIdAndShortId() throws {
        let folder = try call("one")
        let lib = try library()
        _ = try LegacyImport.run(from: source, into: lib)
        let meeting = try XCTUnwrap(try lib.meetings().first)
        XCTAssertEqual(try lib.meeting(id: meeting.id), meeting)
        XCTAssertEqual(try lib.meetings(ref: CallLibrary.id(for: folder)), [meeting])
        XCTAssertNil(try lib.meeting(id: UUID()))
        XCTAssertNil(try lib.content(of: UUID()))
    }

    func testProfilesDoNotSeeEachOthersMeetings() throws {
        try call("one")
        let work = try library("work")
        let home = try library("home")
        _ = try LegacyImport.run(from: source, into: work)
        XCTAssertEqual(try work.meetings().count, 1)
        XCTAssertEqual(try home.meetings().count, 0)
    }

    // MARK: Import

    func testAudioIsCopiedUnderGeneratedNames() throws {
        let folder = try call("one", files: ["mic.m4a": "mic-bytes", "system.m4a": "system-bytes", "mixed.m4a": "mixed-bytes"])
        let lib = try library()
        _ = try LegacyImport.run(from: source, into: lib)
        let meeting = try XCTUnwrap(try lib.meetings().first)
        let audio = try XCTUnwrap(try lib.content(of: meeting.id)).audio
        XCTAssertEqual(audio.map(\.originalName), ["mic.m4a", "mixed.m4a", "system.m4a"])
        XCTAssertEqual(audio.map(\.track), [.mic, .mixed, .system])
        XCTAssertEqual(try audio.map { try String(contentsOf: $0.url, encoding: .utf8) }, ["mic-bytes", "mixed-bytes", "system-bytes"])
        XCTAssertFalse(audio.contains { $0.url.lastPathComponent == $0.originalName })
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.micURL.path))
    }

    func testUnconvertedAudioOfARecoveredCallIsKept() throws {
        try call("crashed", status: .recovered, files: ["mic.caf": "raw"])
        let lib = try library()
        _ = try LegacyImport.run(from: source, into: lib)
        let meeting = try XCTUnwrap(try lib.meetings().first)
        XCTAssertEqual(try lib.content(of: meeting.id)?.audio.map(\.originalName), ["mic.caf"])
    }

    func testRunningTwiceDoesNotDuplicate() throws {
        try call("one")
        let lib = try library()
        XCTAssertEqual(try LegacyImport.run(from: source, into: lib).imported, 1)
        let second = try LegacyImport.run(from: source, into: lib)
        XCTAssertEqual(second.imported, 0)
        XCTAssertEqual(second.alreadyImported, 1)
        XCTAssertEqual(try lib.meetings().count, 1)
    }

    func testCallInProgressIsReportedAndImportedLater() throws {
        let folder = try call("live", status: .recording)
        let lib = try library()
        let first = try LegacyImport.run(from: source, into: lib)
        XCTAssertEqual(first.imported, 0)
        XCTAssertEqual(first.failures.map(\.folderName), ["live"])
        folder.updateMeta { $0.status = .done }
        XCTAssertEqual(try LegacyImport.run(from: source, into: lib).imported, 1)
    }

    func testOneBrokenCallDoesNotStopTheOthers() throws {
        try call("bad-meta")
        try Data("{".utf8).write(to: source.appendingPathComponent("bad-meta/meta.json"))
        try call("bad-segments", files: ["segments.json": "nope", "mic.m4a": "bytes"])
        try call("good", title: "Good")
        let lib = try library()
        let report = try LegacyImport.run(from: source, into: lib)
        XCTAssertEqual(report.imported, 1)
        XCTAssertEqual(report.failures.map(\.folderName), ["bad-meta", "bad-segments"])
        XCTAssertEqual(try lib.meetings().map(\.meta.title), ["Good"])
    }

    func testFailedCopyLeavesNothingBehind() throws {
        let folder = try call("locked", files: ["mic.m4a": "ok", "system.m4a": "secret"])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.systemURL.path)
        let lib = try library()
        let report = try LegacyImport.run(from: source, into: lib)
        XCTAssertEqual(report.failures.map(\.folderName), ["locked"])
        XCTAssertEqual(try lib.meetings().count, 0)
        let audioRoot = lib.directory.appendingPathComponent(LocalLibrary.audioDirectoryName)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: audioRoot.path), [])
    }

    func testMissingSourceFolderIsAnError() throws {
        let lib = try library()
        XCTAssertThrowsError(try LegacyImport.run(from: root.appendingPathComponent("nope"), into: lib))
    }
}
