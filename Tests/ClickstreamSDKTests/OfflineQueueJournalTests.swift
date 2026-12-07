import Foundation
import XCTest
@testable import ClickstreamSDK

/**
 Проверяет протокол журнала и совместимость восстановления со старым хранилищем.
 */
final class OfflineQueueJournalTests: XCTestCase {
    private var directory: URL!
    private var fileManager: JournalTestFileManager!

    /**
     Создает изолированное offline-хранилище для проверки перезапусков.
     */
    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        directory = base.appendingPathComponent("com.clickstream.sdk/events", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileManager = JournalTestFileManager(base: base)
    }

    /**
     Очищает изолированные файлы после проверки.
     */
    override func tearDownWithError() throws {
        if let fileManager { try FileManager.default.removeItem(at: fileManager.base) }
        directory = nil
        fileManager = nil
        try super.tearDownWithError()
    }

    /**
     Проверяет, что старый пустой индекс не возвращает подтвержденный файл с sequence в очередь.
     */
    func testLegacyEmptyIndexDoesNotResurrectAcknowledgedEvent() throws {
        try JSONSerialization.data(withJSONObject: [String]()).write(to: directory.appendingPathComponent("queue_index.json"))
        try JSONSerialization.data(withJSONObject: ["uuid": "old", "sequence": 100, "payload": ["value": 1]])
            .write(to: directory.appendingPathComponent("old.json"))
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager, fileReader: { url in
            if url.lastPathComponent == "old.json" { XCTFail("Orphan payload must not be read") }
            return try Data(contentsOf: url)
        })

        XCTAssertTrue(store.restore())
        XCTAssertTrue(store.isEmpty)
        XCTAssertTrue(store.addAndReport(payload: ["value": 2]))
        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("old.json").path))
    }

    /**
     Проверяет независимость старой валидной очереди от недоступного orphan-файла.
     */
    func testUnreadableLegacyOrphanDoesNotBlockDeliveryOrNewEvents() throws {
        try JSONSerialization.data(withJSONObject: ["retained"]).write(to: directory.appendingPathComponent("queue_index.json"))
        try JSONSerialization.data(withJSONObject: ["eventName": "retained"])
            .write(to: directory.appendingPathComponent("retained.json"))
        try Data("unreadable".utf8).write(to: directory.appendingPathComponent("orphan.json"))
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager, fileReader: { url in
            if url.lastPathComponent == "orphan.json" { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        })

        XCTAssertTrue(store.restore())
        XCTAssertTrue(store.addAndReport(payload: ["eventName": "new"]))
        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let payloads = try restored.batch(maxCount: 100).map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: $0.payloadData) as? [String: Any])
        }
        XCTAssertEqual(payloads.compactMap { $0["eventName"] as? String }, ["retained", "new"])
    }

    /**
     Проверяет перенос незавершенного добавления и монотонного номера старого SDK.
     */
    func testLegacyPendingAdditionAndSequenceWatermarkAreImported() throws {
        try JSONSerialization.data(withJSONObject: ["first"]).write(to: directory.appendingPathComponent("queue_index.json"))
        for uuid in ["first", "pending"] {
            try JSONSerialization.data(withJSONObject: ["eventName": uuid]).write(to: directory.appendingPathComponent("\(uuid).json"))
        }
        let future = Int64(Date().timeIntervalSince1970 * 1_000_000) + 1_000_000_000
        try JSONSerialization.data(withJSONObject: ["nextSequence": future]).write(to: directory.appendingPathComponent("queue_sequence"))
        try JSONSerialization.data(withJSONObject: ["eventIdentifier": "pending", "discardedEventIdentifiers": [String]()])
            .write(to: directory.appendingPathComponent("queue_pending"))
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager)

        XCTAssertTrue(store.restore())
        XCTAssertTrue(store.addAndReport(payload: ["eventName": "new"]))
        let events = store.batch(maxCount: 100)
        XCTAssertEqual(events.prefix(2).map(\.uuid), ["first", "pending"])
        XCTAssertEqual(events.last?.sequence, future)
        let reopened = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(reopened.batch(maxCount: 100).map(\.uuid), events.map(\.uuid))
    }

    /**
     Проверяет, что после импорта старый индекс не перезаписывается при checkpoint.
     */
    func testCheckpointDoesNotRewriteLegacyIndex() throws {
        let indexURL = directory.appendingPathComponent("queue_index.json")
        let oldIndex = Data("[ ]".utf8)
        try oldIndex.write(to: indexURL)
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        for value in 0..<64 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        let expected = store.batch(maxCount: 100).map(\.uuid)
        let state = try XCTUnwrap(OfflineQueueJournal(eventsDirectory: directory).restore())
        XCTAssertEqual(state.changes, 0)
        XCTAssertEqual(state.uuids, expected)
        XCTAssertEqual(try Data(contentsOf: indexURL), oldIndex)
        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager)

        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 100).map(\.uuid), expected)
        XCTAssertTrue(restored.addAndReport(payload: ["value": 64]))
        let reopened = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(reopened.count, 65)
    }

    /**
     Проверяет сохранение неочищенных подтверждений в базовом состоянии после checkpoint.
     */
    func testCheckpointRetainsFailedPhysicalDeletions() throws {
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        for value in 0..<64 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        let removed = Set(store.batch(maxCount: 100).map(\.uuid))
        fileManager.failingDeletions = removed

        XCTAssertTrue(store.remove(uuids: removed))
        let state = try XCTUnwrap(OfflineQueueJournal(eventsDirectory: directory).restore())
        XCTAssertTrue(state.uuids.isEmpty)
        XCTAssertEqual(state.deletedUUIDs, removed)
        XCTAssertEqual(state.changes, 0)
        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
        fileManager.failingDeletions = []
        let recovered = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(recovered.restore())
        XCTAssertTrue(recovered.isEmpty)
        for uuid in removed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(uuid).json").path))
        }
    }

    /**
     Проверяет, что поврежденный снимок не мешает восстановлению по исправному журналу.
     */
    func testJournalRestoresWithoutReadingDamagedSnapshot() throws {
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(store.addAndReport(payload: ["value": 1]))
        try Data("invalid".utf8).write(to: directory.appendingPathComponent("queue_index.json"))
        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager, fileReader: { url in
            if url.lastPathComponent == "queue_index.json" { XCTFail("Snapshot must not be read when journal is present") }
            return try Data(contentsOf: url)
        })

        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.count, 1)
    }

    /**
     Проверяет сохранение FIFO по обе стороны поврежденной строки и применение подтвержденных удалений.
     */
    func testCorruptedMiddleRecordRetainsValidPrefixAndSuffix() throws {
        let journal = OfflineQueueJournal(eventsDirectory: directory)
        try journal.checkpoint(.init(uuids: ["old-first", "old-second"], deletedUUIDs: ["acknowledged"], nextSequence: 10))
        try appendJournalData(Data("invalid\n".utf8))
        try journal.appendAddition(uuid: "new-first", deletedUUIDs: [], nextSequence: 11)
        try journal.appendAddition(uuid: "new-second", deletedUUIDs: [], nextSequence: 12)
        try journal.appendAddition(uuid: "new-third", deletedUUIDs: [], nextSequence: 13)
        try journal.appendDeletion(uuids: ["old-second", "new-second"], nextSequence: 13)
        let original = try Data(contentsOf: directory.appendingPathComponent(OfflineQueueJournal.fileName))

        let state = try XCTUnwrap(journal.restore())
        XCTAssertEqual(state.uuids, ["old-first", "new-first", "new-third"])
        XCTAssertEqual(state.deletedUUIDs, ["old-second", "acknowledged", "new-second"])
        XCTAssertEqual(state.nextSequence, 13)
        XCTAssertEqual(state.changes, 0)
        let backups = try journalBackups()
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), original)

        try journal.appendAddition(uuid: "after-recovery", deletedUUIDs: [], nextSequence: 14)
        let reopened = try XCTUnwrap(OfflineQueueJournal(eventsDirectory: directory).restore())
        XCTAssertEqual(reopened.uuids, ["old-first", "new-first", "new-third", "after-recovery"])
        XCTAssertEqual(reopened.nextSequence, 14)
        XCTAssertEqual(try journalBackups().count, 1)
    }

    /**
     Проверяет восстановление достоверных добавлений после поврежденного базового состояния.
     */
    func testCorruptedCheckpointRetainsValidSuffix() throws {
        try Data("invalid\n".utf8).write(to: directory.appendingPathComponent(OfflineQueueJournal.fileName))
        let journal = OfflineQueueJournal(eventsDirectory: directory)
        try journal.appendAddition(uuid: "first", deletedUUIDs: [], nextSequence: 2)
        try journal.appendAddition(uuid: "second", deletedUUIDs: [], nextSequence: 3)
        try journal.appendDeletion(uuids: ["first"], nextSequence: 3)

        let state = try XCTUnwrap(journal.restore())
        XCTAssertEqual(state.uuids, ["second"])
        XCTAssertEqual(state.deletedUUIDs, ["first"])
        XCTAssertEqual(state.nextSequence, 3)
    }

    /**
     Проверяет сохранение активных файлов и повтор только подтвержденных удалений после повреждения.
     */
    func testRecoveryKeepsActiveFilesAndRetriesConfirmedRemoval() throws {
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(store.addAndReport(payload: ["value": 1]))
        XCTAssertTrue(store.addAndReport(payload: ["value": 2]))
        let oldEvents = store.batch(maxCount: 100)
        let acknowledged = try XCTUnwrap(oldEvents.first?.uuid)
        fileManager.failingDeletions = [acknowledged]
        XCTAssertTrue(store.remove(uuids: [acknowledged]))
        try appendJournalData(Data("invalid\n".utf8))
        XCTAssertTrue(store.addAndReport(payload: ["value": 3]))
        XCTAssertTrue(store.addAndReport(payload: ["value": 4]))
        try JSONSerialization.data(withJSONObject: oldEvents.map(\.uuid))
            .write(to: directory.appendingPathComponent("queue_index.json"))
        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager, fileReader: { url in
            if url.lastPathComponent == "\(acknowledged).json" || url.lastPathComponent == "queue_index.json" {
                XCTFail("Acknowledged payload and stale index must not be read")
            }
            return try Data(contentsOf: url)
        })

        XCTAssertTrue(restored.restore())
        let events = restored.batch(maxCount: 100)
        XCTAssertEqual(try events.map {
            (try JSONSerialization.jsonObject(with: $0.payloadData) as? [String: Any])?["value"] as? Int
        }, [2, 3, 4])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(acknowledged).json").path))
        XCTAssertTrue(restored.addAndReport(payload: ["value": 5]))

        fileManager.failingDeletions = []
        let reopened = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(try reopened.batch(maxCount: 100).map {
            (try JSONSerialization.jsonObject(with: $0.payloadData) as? [String: Any])?["value"] as? Int
        }, [2, 3, 4, 5])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(acknowledged).json").path))
    }

    /**
     Проверяет сохранение валидных событий между несколькими поврежденными записями.
     */
    func testRepeatedCorruptionRetainsAllValidAdditions() throws {
        let journal = OfflineQueueJournal(eventsDirectory: directory)
        try journal.checkpoint(.init(uuids: ["old"], deletedUUIDs: [], nextSequence: 1))
        try appendJournalData(Data("invalid\n".utf8))
        try journal.appendAddition(uuid: "between", deletedUUIDs: [], nextSequence: 2)
        try appendJournalData(Data("null\n".utf8))
        try journal.appendAddition(uuid: "retained", deletedUUIDs: [], nextSequence: 3)

        let state = try XCTUnwrap(journal.restore())
        XCTAssertEqual(state.uuids, ["old", "between", "retained"])
        XCTAssertTrue(state.deletedUUIDs.isEmpty)
        XCTAssertEqual(try journalBackups().count, 1)
    }

    /**
     Проверяет, что нарушения схемы и состояния операции не меняют валидную очередь.
     */
    func testInvalidRecordFieldsLeaveQueueUnchanged() throws {
        let invalidRecords: [[String: Any]] = [
            ["version": 1, "kind": "add", "uuids": ["duplicate", "duplicate"], "deletedUUIDs": [], "nextSequence": 2],
            ["version": 1, "kind": "add", "uuids": ["../unsafe"], "deletedUUIDs": [], "nextSequence": 2],
            ["version": 1, "kind": "remove", "uuids": [], "deletedUUIDs": ["../unsafe"], "nextSequence": 2],
            ["version": 1, "kind": "unknown", "uuids": [], "deletedUUIDs": [], "nextSequence": 2],
            ["version": 1, "kind": "add", "uuids": ["new"], "deletedUUIDs": [], "nextSequence": -1],
            ["version": 1, "kind": "add", "uuids": ["deleted"], "deletedUUIDs": ["old"], "nextSequence": 2],
            ["version": 1, "kind": "remove", "uuids": ["old"], "deletedUUIDs": [], "nextSequence": 2],
            ["version": 1, "kind": "checkpoint", "uuids": ["old"], "deletedUUIDs": [], "nextSequence": 2]
        ]
        for record in invalidRecords {
            let journal = OfflineQueueJournal(eventsDirectory: directory)
            try journal.checkpoint(.init(uuids: ["old"], deletedUUIDs: ["deleted"], nextSequence: 1))
            var data = try JSONSerialization.data(withJSONObject: record)
            data.append(10)
            try appendJournalData(data)
            try journal.appendAddition(uuid: "retained", deletedUUIDs: [], nextSequence: 3)

            let state = try XCTUnwrap(journal.restore())
            XCTAssertEqual(state.uuids, ["old", "retained"])
            XCTAssertEqual(state.deletedUUIDs, ["deleted"])
        }
    }

    /**
     Проверяет возобновление работы после пустого журнала и незавершенного поврежденного checkpoint.
     */
    func testMissingCommittedCheckpointRecoversEmptyQueue() throws {
        for data in [Data(), Data("{\"kind\":\"checkpoint\"".utf8)] {
            try data.write(to: directory.appendingPathComponent(OfflineQueueJournal.fileName))
            let journal = OfflineQueueJournal(eventsDirectory: directory)

            let state = try XCTUnwrap(journal.restore())
            XCTAssertTrue(state.uuids.isEmpty)
            XCTAssertTrue(state.deletedUUIDs.isEmpty)
            try journal.appendAddition(uuid: "new", deletedUUIDs: [], nextSequence: 1)
            XCTAssertEqual(try journal.restore()?.uuids, ["new"])
        }
    }

    /**
     Проверяет потоковое чтение поврежденной строки через границу порций с сохранением исходной копии.
     */
    func testCorruptionAcrossReadChunksPreservesOriginalJournal() throws {
        let journal = OfflineQueueJournal(eventsDirectory: directory)
        try journal.checkpoint(.init(uuids: ["old"], deletedUUIDs: [], nextSequence: 1))
        var data = Data(repeating: 120, count: 70_000)
        data.append(10)
        try appendJournalData(data)
        try journal.appendAddition(uuid: "new", deletedUUIDs: [], nextSequence: 2)
        try appendJournalData(Data("{\"unfinished\":".utf8))
        let original = try Data(contentsOf: directory.appendingPathComponent(OfflineQueueJournal.fileName))

        XCTAssertEqual(try journal.restore()?.uuids, ["old", "new"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(journalBackups().first)), original)
        XCTAssertEqual(try OfflineQueueJournal(eventsDirectory: directory).restore()?.uuids, ["old", "new"])
    }

    /**
     Проверяет ротацию диагностических копий между перезапусками и сохранность постороннего файла.
     */
    func testCorruptionBackupRotationKeepsThreeLatestJournals() throws {
        let journalURL = directory.appendingPathComponent(OfflineQueueJournal.fileName)
        let unrelatedURL = directory.appendingPathComponent("queue_journal_unrelated.corrupt")
        let unrelatedData = Data("unrelated".utf8)
        try unrelatedData.write(to: unrelatedURL)

        for value in 1...5 {
            try Data("invalid-\(value)\n".utf8).write(to: journalURL)
            try fileManager.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(value))], ofItemAtPath: journalURL.path)
            let journal = OfflineQueueJournal(eventsDirectory: directory, fileManager: fileManager)
            XCTAssertTrue(try XCTUnwrap(journal.restore()).uuids.isEmpty)
        }

        let backups = try journalBackups().filter { $0.lastPathComponent != unrelatedURL.lastPathComponent }
        XCTAssertEqual(backups.count, 3)
        let contents = try backups.map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(Set(contents), ["invalid-3\n", "invalid-4\n", "invalid-5\n"])
        XCTAssertEqual(try Data(contentsOf: unrelatedURL), unrelatedData)
    }

    /**
     Проверяет, что временная ошибка чтения не приводит к изоляции или сбросу журнала.
     */
    func testReadFailureDoesNotResetJournal() throws {
        let journal = OfflineQueueJournal(eventsDirectory: directory)
        try journal.checkpoint(.init(uuids: ["retained"], deletedUUIDs: [], nextSequence: 1))
        let original = try Data(contentsOf: directory.appendingPathComponent(OfflineQueueJournal.fileName))

        XCTAssertThrowsError(try journal.restore(fileReader: { _ in throw CocoaError(.fileReadNoPermission) }))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(OfflineQueueJournal.fileName)), original)
        XCTAssertTrue(try journalBackups().isEmpty)
        XCTAssertEqual(try journal.restore()?.uuids, ["retained"])
    }

    /**
     Проверяет сохранение исходного журнала и отклонение записи при ошибке резервного копирования.
     */
    func testBackupFailureKeepsCorruptedJournalForRetry() throws {
        let original = Data("invalid\n".utf8)
        try original.write(to: directory.appendingPathComponent(OfflineQueueJournal.fileName))
        let journal = OfflineQueueJournal(eventsDirectory: directory, fileManager: fileManager)
        fileManager.failingJournalBackup = true

        XCTAssertThrowsError(try journal.restore())
        XCTAssertTrue(journal.requiresRecovery)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(OfflineQueueJournal.fileName)), original)
        XCTAssertTrue(try journalBackups().isEmpty)
        XCTAssertThrowsError(try journal.appendAddition(uuid: "rejected", deletedUUIDs: [], nextSequence: 1))

        fileManager.failingJournalBackup = false
        XCTAssertTrue(try XCTUnwrap(journal.restore()).uuids.isEmpty)
        XCTAssertFalse(journal.requiresRecovery)
        XCTAssertEqual(try journalBackups().count, 1)
    }

    /**
     Проверяет повтор атомарной замены после ошибки без повторного копирования поврежденного журнала.
     */
    func testRecoveryCheckpointFailureReusesBackupOnRetry() throws {
        let original = Data("invalid\n".utf8)
        try original.write(to: directory.appendingPathComponent(OfflineQueueJournal.fileName))
        let journal = OfflineQueueJournal(eventsDirectory: directory, fileManager: fileManager)
        fileManager.makeJournalDirectoryReadOnlyAfterBackup = true
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        XCTAssertThrowsError(try journal.restore())
        XCTAssertTrue(journal.requiresRecovery)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(OfflineQueueJournal.fileName)), original)
        XCTAssertEqual(fileManager.journalBackupCopies, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        XCTAssertTrue(try XCTUnwrap(journal.restore()).uuids.isEmpty)
        XCTAssertFalse(journal.requiresRecovery)
        XCTAssertEqual(fileManager.journalBackupCopies, 1)
        XCTAssertEqual(try journalBackups().count, 1)
    }

    /**
     Дописывает тестовые байты журнала без проверки структуры записи.
     */
    private func appendJournalData(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: directory.appendingPathComponent(OfflineQueueJournal.fileName))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /**
     Возвращает сохраненные копии поврежденного журнала в изолированном каталоге.
     */
    private func journalBackups() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "corrupt" }
    }
}

/**
 Изолирует файлы теста и моделирует отказ физической очистки подтвержденных событий.
 */
private final class JournalTestFileManager: FileManager, @unchecked Sendable {
    let base: URL
    var failingDeletions = Set<String>()
    var failingJournalBackup = false
    var makeJournalDirectoryReadOnlyAfterBackup = false
    var journalBackupCopies = 0

    /**
     Сохраняет корень изолированного контейнера.
     */
    init(base: URL) {
        self.base = base
        super.init()
    }

    /**
     Подменяет Application Support каталогом теста.
     */
    override func urls(for directory: SearchPathDirectory, in domainMask: SearchPathDomainMask) -> [URL] {
        directory == .applicationSupportDirectory ? [base] : super.urls(for: directory, in: domainMask)
    }

    /**
     Отклоняет удаление выбранных файлов без изменения записи подтверждения в журнале.
     */
    override func removeItem(at URL: URL) throws {
        if failingDeletions.contains(URL.deletingPathExtension().lastPathComponent) {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.removeItem(at: URL)
    }

    /**
     Моделирует неполную копию журнала и ошибку последующей атомарной замены.
     */
    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        if dstURL.pathExtension == "corrupt" {
            journalBackupCopies += 1
            if failingJournalBackup {
                try Data("partial".utf8).write(to: dstURL)
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        try super.copyItem(at: srcURL, to: dstURL)
        if makeJournalDirectoryReadOnlyAfterBackup, dstURL.pathExtension == "corrupt" {
            try super.setAttributes([.posixPermissions: 0o500], ofItemAtPath: srcURL.deletingLastPathComponent().path)
        }
    }
}
