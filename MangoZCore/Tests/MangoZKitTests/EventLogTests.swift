import XCTest
@testable import MangoZKit

final class EventLogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-eventlog-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func line(_ text: String) -> Data { Data(text.utf8) }

    func testAppendCreatesFirstVolumeAndReadsBack() throws {
        let log = EventLog(directory: root)
        let outcome = try log.appendLine(line(#"{"seq":1}"#))
        XCTAssertEqual(outcome.volume, 1)
        XCTAssertEqual(outcome.bytes, 10)
        XCTAssertEqual(log.volumeIndexes(), [1])
        XCTAssertEqual(try log.readAllLines(), [line(#"{"seq":1}"#)])
        let text = try String(contentsOf: log.volumeURL(1), encoding: .utf8)
        XCTAssertEqual(text, "{\"seq\":1}\n")
    }

    func testAppendRejectsLineWithEmbeddedNewline() {
        let log = EventLog(directory: root)
        XCTAssertThrowsError(try log.appendLine(line("a\nb"))) { error in
            XCTAssertEqual(error as? EventLogError, .lineNotSingleLine)
        }
        XCTAssertTrue(log.volumeIndexes().isEmpty)
    }

    func testAppendAcrossVolumesKeepsOrder() throws {
        let log = EventLog(directory: root, maxVolumeBytes: 6)
        XCTAssertEqual(try log.appendLine(line("aaaa")).volume, 1)
        XCTAssertEqual(try log.appendLine(line("bbbb")).volume, 1)
        XCTAssertEqual(try log.appendLine(line("cccc")).volume, 2)
        XCTAssertEqual(log.volumeIndexes(), [1, 2])
        XCTAssertEqual(try log.readAllLines(), [line("aaaa"), line("bbbb"), line("cccc")])
        XCTAssertEqual(try log.readVolume(1), [line("aaaa"), line("bbbb")])
        XCTAssertEqual(try log.readVolume(99), [])
    }

    func testAppendSealsUnterminatedTailBeforeNewLine() throws {
        let log = EventLog(directory: root)
        let url = log.volumeURL(1)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{\"half\":".utf8).write(to: url)
        try log.appendLine(line("{\"seq\":2}"))
        XCTAssertEqual(try log.readVolume(1), [line("{\"half\":"), line("{\"seq\":2}")])
    }

    func testRepairTailDropsHalfLineAndKeepsValidLines() throws {
        let log = EventLog(directory: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = "good1\ngood2\n{\"half\":"
        try Data(original.utf8).write(to: log.volumeURL(1))

        let repair = try log.repairTail { String(decoding: $0, as: UTF8.self).hasPrefix("good") }
        XCTAssertEqual(repair.volume, 1)
        XCTAssertEqual(repair.removedLines, 1)
        XCTAssertEqual(String(decoding: repair.removed, as: UTF8.self), "{\"half\":")
        XCTAssertEqual(try String(contentsOf: log.volumeURL(1), encoding: .utf8), "good1\ngood2\n")
    }

    func testRepairTailDropsMultipleBadTailLines() throws {
        let log = EventLog(directory: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("good1\nbad1\nbad2\n".utf8).write(to: log.volumeURL(1))

        let repair = try log.repairTail { String(decoding: $0, as: UTF8.self).hasPrefix("good") }
        XCTAssertEqual(repair.removedLines, 2)
        XCTAssertEqual(String(decoding: repair.removed, as: UTF8.self), "bad1\nbad2\n")
        XCTAssertEqual(try log.readAllLines(), [line("good1")])
    }

    func testRepairTailLeavesInteriorBadLineAndIsNoOpWhenTailValid() throws {
        let log = EventLog(directory: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let body = "good1\nBAD\ngood2\n"
        try Data(body.utf8).write(to: log.volumeURL(1))

        let repair = try log.repairTail { String(decoding: $0, as: UTF8.self).hasPrefix("good") }
        XCTAssertEqual(repair.removed, Data())
        XCTAssertEqual(repair.removedLines, 0)
        XCTAssertEqual(try String(contentsOf: log.volumeURL(1), encoding: .utf8), body)
    }

    func testRepairTailOnEmptyLogIsNoOp() throws {
        let log = EventLog(directory: root)
        let repair = try log.repairTail { _ in true }
        XCTAssertEqual(repair, EventLog.TailRepair(volume: nil, removed: Data(), removedLines: 0))
    }

    func testRepairTailOnlyTouchesLastVolume() throws {
        let log = EventLog(directory: root, maxVolumeBytes: 5)
        try log.appendLine(line("aaaa"))
        try log.appendLine(line("bbbb"))
        let handle = try FileHandle(forWritingTo: log.volumeURL(2))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"half\":".utf8))
        try handle.close()

        let repair = try log.repairTail { String(decoding: $0, as: UTF8.self).count == 4 }
        XCTAssertEqual(repair.volume, 2)
        XCTAssertEqual(try log.readVolume(1), [line("aaaa")])
        XCTAssertEqual(try log.readVolume(2), [line("bbbb")])
    }
}
