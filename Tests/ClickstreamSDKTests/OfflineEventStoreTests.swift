import Foundation
import XCTest
@testable import ClickstreamSDK

/**
 Проверяет хранение offline-событий на диске.
 */
final class OfflineEventStoreTests: XCTestCase {
    private var tempDir: URL!
    private var fileManager: TestFileManager!

    /**
     Создает временный каталог и файловый менеджер перед каждым тестом.
     */
    override func setUpWithError() throws {
        try super.setUpWithError()
        let uniqueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clickstream-offline-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uniqueDir, withIntermediateDirectories: true)
        tempDir = uniqueDir
        fileManager = TestFileManager(applicationSupportDirectory: uniqueDir)
    }

    /**
     Удаляет временный каталог и очищает файловый менеджер после каждого теста.
     */
    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        fileManager = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    /**
     Проверяет добавление события и чтение первого элемента очереди.
     */
    func testAddAndPeekReturnsStoredEvent() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)

        let newCount = store.add(payload: ["eventName": "signup", "value": 1])
        let head = try XCTUnwrap(store.peek())

        XCTAssertEqual(newCount, 1)
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(head.attempts, 0)
        let json = try decodePayload(head.payloadData)
        XCTAssertEqual(json["eventName"] as? String, "signup")
        XCTAssertEqual(json["value"] as? Int, 1)
    }

    /**
     Проверяет удаление первого события в порядке FIFO.
     */
    func testRemoveFirstUsesFifoOrder() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)

        _ = store.add(payload: ["eventName": "first", "value": String(repeating: "x", count: 128)])
        _ = store.add(payload: ["eventName": "second"])

        store.removeFirst()
        let head = try XCTUnwrap(store.peek())
        let json = try decodePayload(head.payloadData)

        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(json["eventName"] as? String, "second")
    }

    /**
     Проверяет удаление старых событий при превышении максимального размера.
     */
    func testAddTrimsQueueWhenMaxReached() throws {
        let store = OfflineEventStore(maxEvents: 2, fileManager: fileManager)

        _ = store.add(payload: ["eventName": "one"])
        _ = store.add(payload: ["eventName": "two"])
        _ = store.add(payload: ["eventName": "three"])

        XCTAssertTrue(try deletionFileURLs().isEmpty)
        let first = try XCTUnwrap(store.peek())
        let firstJson = try decodePayload(first.payloadData)
        XCTAssertEqual(store.count, 2)
        XCTAssertEqual(firstJson["eventName"] as? String, "two")

        store.removeFirst()
        let second = try XCTUnwrap(store.peek())
        let secondJson = try decodePayload(second.payloadData)
        XCTAssertEqual(secondJson["eventName"] as? String, "three")
    }

    /**
     Проверяет сохранение нового количества попыток отправки.
     */
    func testUpdateAttemptsPersistsNewAttemptsValue() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "retry_me"])
        let head = try XCTUnwrap(store.peek())

        store.updateAttempts(uuid: head.uuid, newAttempts: 3)
        let updated = try XCTUnwrap(store.peek())

        XCTAssertEqual(updated.uuid, head.uuid)
        XCTAssertEqual(updated.attempts, 3)
    }

    /**
     Проверяет увеличение attempts без переполнения максимального значения Int.
     */
    func testUpdateAttemptsForBatchUsesSaturatingIncrement() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "retry_me"])
        let head = try XCTUnwrap(store.peek())
        store.updateAttempts(uuid: head.uuid, newAttempts: Int.max)
        let saturated = try XCTUnwrap(store.peek())

        let maxAttempts = store.updateAttempts(for: [saturated])
        let updated = try XCTUnwrap(store.peek())

        XCTAssertEqual(maxAttempts, Int.max)
        XCTAssertEqual(updated.attempts, Int.max)
    }

    /**
     Проверяет пропуск поврежденного первого файла события.
     */
    func testPeekSkipsCorruptedHeadFileAndReturnsNextEvent() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "broken"])
        _ = store.add(payload: ["eventName": "valid"])
        let first = try XCTUnwrap(store.peek())

        let firstPath = eventsDirectory()
            .appendingPathComponent("\(first.uuid).json")
        try Data("not-json".utf8).write(to: firstPath)

        let repairedHead = try XCTUnwrap(store.peek())
        let repairedJson = try decodePayload(repairedHead.payloadData)

        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(repairedJson["eventName"] as? String, "valid")
    }

    /**
     Проверяет восстановление очереди из индекса между экземплярами.
     */
    func testRestoreQueueFromIndexAcrossInstances() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "restored_one"])
        _ = store.add(payload: ["eventName": "restored_two"])

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let head = try XCTUnwrap(restored.peek())
        let json = try decodePayload(head.payloadData)

        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(json["eventName"] as? String, "restored_one")
    }

    /**
     Проверяет пакетную очистку поврежденных event-файлов без удаления каталогов и изменения FIFO.
     */
    func testRestoreDeletesCorruptedEventFilesAndKeepsRemainingOrder() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        for value in 0..<4 { _ = store.add(payload: ["value": value]) }
        let events = store.batch(maxCount: 10)
        let corruptedURLs = [events[0], events[2]].map {
            eventsDirectory().appendingPathComponent("\($0.uuid).json")
        }
        try Data("invalid".utf8).write(to: corruptedURLs[0])
        try Data("[]".utf8).write(to: corruptedURLs[1])
        let directory = eventsDirectory().appendingPathComponent("unrelated.json", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)

        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 10).map(\.uuid), [events[1].uuid, events[3].uuid])
        for url in corruptedURLs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(try deletionFileURLs().isEmpty)
    }

    /**
     Проверяет сохранение журнала при ошибке очистки поврежденного файла и завершение удаления после перезапуска.
     */
    func testRestoreRetriesFailedCorruptedEventDeletion() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let events = store.batch(maxCount: 10)
        let corruptedURL = eventsDirectory().appendingPathComponent("\(events[0].uuid).json")
        try Data("invalid".utf8).write(to: corruptedURL)
        fileManager.failingEventIdentifiers = [events[0].uuid]

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 10).map(\.uuid), [events[1].uuid])
        XCTAssertFalse(try journalState().deletedUUIDs.isEmpty)
        XCTAssertTrue(restored.remove(uuids: [events[1].uuid]))

        let restarted = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restarted.restore())
        XCTAssertTrue(restarted.isEmpty)
        XCTAssertFalse(try journalState().deletedUUIDs.isEmpty)

        fileManager.failingEventIdentifiers = []
        let recovered = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(recovered.restore())
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertTrue(try deletionFileURLs().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptedURL.path))
    }

    /**
     Проверяет отсутствие чтения payload при восстановлении и сохранении новых событий.
     */
    func testRestoreDoesNotReadPayloads() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let events = store.batch(maxCount: 10)
        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager, fileReader: { url in
            if url.pathExtension == "json" { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        })

        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.addAndReport(payload: ["value": 3]))
        XCTAssertNil(restored.peek())
        XCTAssertEqual(restored.count, 3)
        for event in events {
            XCTAssertTrue(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(event.uuid).json").path))
        }
    }


    /**
     Проверяет сохранение исходных байтов payload при чтении, восстановлении и обновлении attempts.
     */
    func testRawPayloadBytesSurviveReadRestoreAndAttemptUpdate() throws {
        let eventsDir = eventsDirectory()
        try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        let uuid = "raw-payload-event"
        let payload = Data(#"{ "escaped":"quote \" and braces } {,雪", "nested" : [{"value": "comma, colon: and ]"}] }"#.utf8)
        let envelope = Data(#"""
        { "attempts" : 1, "sequence": 44, "uuid":"\#(uuid)", "payload":{"old":true}, "\u0070ayload" : \#(String(decoding: payload, as: UTF8.self)) }
        """#.utf8)
        try envelope.write(to: eventsDir.appendingPathComponent("\(uuid).json"))
        try JSONSerialization.data(withJSONObject: [uuid]).write(
            to: eventsDir.appendingPathComponent("queue_index.json")
        )

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        restored.restore()
        let event = try XCTUnwrap(restored.peek())

        XCTAssertEqual(event.payloadData, payload)
        XCTAssertEqual(restored.batch(maxCount: 1).first?.payloadData, payload)
        restored.updateAttempts(uuid: uuid, newAttempts: 2)

        let reopened = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        reopened.restore()
        let updated = try XCTUnwrap(reopened.peek())

        XCTAssertEqual(updated.payloadData, payload)
        XCTAssertEqual(updated.attempts, 2)
    }

    /**
     Проверяет возврат исходных байтов для legacy-файла без envelope.
     */
    func testLegacyPayloadReturnsOriginalBytes() throws {
        let eventsDir = eventsDirectory()
        try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        let uuid = "legacy-payload-event"
        let payload = Data("{ \"eventName\" : \"legacy\", \"value\" : [1, 2] }".utf8)
        try payload.write(to: eventsDir.appendingPathComponent("\(uuid).json"))
        try JSONSerialization.data(withJSONObject: [uuid]).write(
            to: eventsDir.appendingPathComponent("queue_index.json")
        )

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        restored.restore()

        XCTAssertEqual(try XCTUnwrap(restored.peek()).payloadData, payload)
    }

    /**
     Проверяет восстановление legacy payload с пользовательскими полями uuid и attempts.
     */
    func testRestoreLegacyPayloadWithMetadataKeys() throws {
        let directory = eventsDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identifiers = ["legacy-uuid", "legacy-attempts"]
        let payloads = [
            Data(#"{ "eventName": "legacy", "uuid": "business-id" }"#.utf8),
            Data(#"{ "eventName": "legacy", "attempts": 7 }"#.utf8)
        ]
        for (identifier, payload) in zip(identifiers, payloads) {
            try payload.write(to: directory.appendingPathComponent("\(identifier).json"))
        }
        try JSONSerialization.data(withJSONObject: identifiers).write(to: directory.appendingPathComponent("queue_index.json"))

        let restored = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 2).map(\.uuid), identifiers)
        XCTAssertEqual(restored.batch(maxCount: 2).map(\.payloadData), payloads)

        _ = restored.updateAttempts(for: restored.batch(maxCount: 2))
        let reopened = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(reopened.batch(maxCount: 2).map(\.payloadData), payloads)
    }

    /**
     Проверяет fallback для индекса с дублями или небезопасными UUID без потери событий.
     */
    func testInvalidIndexDoesNotDuplicateOrDiscardEvents() throws {
        let store = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(store.addAndReport(payload: ["value": 1]))
        XCTAssertTrue(store.addAndReport(payload: ["value": 2]))
        let identifiers = store.batch(maxCount: 2).map(\.uuid)
        let invalidIndices = [
            [identifiers[0], identifiers[1], identifiers[1]],
            [identifiers[1], identifiers[0], "../outside"]
        ]
        for invalidIndex in invalidIndices {
            try JSONSerialization.data(withJSONObject: invalidIndex).write(to: eventsDirectory().appendingPathComponent("queue_index.json"))
            let restored = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
            XCTAssertTrue(restored.restore())
            XCTAssertEqual(restored.batch(maxCount: 2).map(\.uuid), identifiers)
            for identifier in identifiers {
                XCTAssertTrue(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(identifier).json").path))
            }
        }
    }

    /**
     Проверяет восстановление события из записи добавления после начального checkpoint.
     */
    func testAddRestoresWithoutAdditionalCheckpoint() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        XCTAssertTrue(store.addAndReport(payload: ["eventName": "durable"]))
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try journalState().changes, 1)

        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(try decodePayload(XCTUnwrap(restored.peek()).payloadData)["eventName"] as? String, "durable")
    }

    /**
     Проверяет пакетную запись checkpoint и отсутствие нового индекса.
     */
    func testJournalCheckpointsAreBatched() {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<130 {
            XCTAssertTrue(store.addAndReport(payload: ["value": value]))
        }
        XCTAssertEqual(writes, 3)
        for _ in 0..<62 {
            store.removeFirst()
        }
        XCTAssertEqual(writes, 4)
        XCTAssertEqual(store.count, 68)
        let indexURL = eventsDirectory().appendingPathComponent("queue_index.json")
        XCTAssertFalse(fileManager.fileExists(atPath: indexURL.path))
    }

    /**
     Проверяет сохранность событий и повтор checkpoint только после нового пакета изменений.
     */
    func testFailedCheckpointKeepsEventsAndRetries() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            if writes == 2 { throw TestCheckpointWriteError.failed }
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<64 {
            XCTAssertTrue(store.addAndReport(payload: ["value": value]))
        }
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(store.count, 64)
        let recoveredAfterFailure = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(recoveredAfterFailure.restore())
        XCTAssertEqual(recoveredAfterFailure.count, 64)
        for value in 64..<127 {
            XCTAssertTrue(store.addAndReport(payload: ["value": value]))
            XCTAssertEqual(writes, 2)
        }
        let recoveredBeforeRetry = OfflineEventStore(maxEvents: 200, fileManager: fileManager)
        XCTAssertTrue(recoveredBeforeRetry.restore())
        XCTAssertEqual(recoveredBeforeRetry.count, 127)
        XCTAssertTrue(store.addAndReport(payload: ["value": 127]))
        XCTAssertEqual(writes, 3)

        let restored = OfflineEventStore(maxEvents: 200, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.count, 128)
        let values = try restored.batch(maxCount: 200).map { try decodePayload($0.payloadData)["value"] as? Int }
        XCTAssertEqual(values, Array(0..<128).map { Optional($0) })
    }

    /**
     Проверяет пакетные повторы при устойчивом отказе checkpoint и большом удалении.
     */
    func testPersistentCheckpointFailureUsesBatchedRetries() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 300, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            if writes > 1 { throw TestCheckpointWriteError.failed }
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<200 {
            XCTAssertTrue(store.addAndReport(payload: ["value": value]))
            XCTAssertEqual(writes, 1 + (value + 1) / 64)
        }
        let events = store.batch(maxCount: 300)
        XCTAssertTrue(store.remove(uuids: Set(events.map(\.uuid))))
        XCTAssertEqual(writes, 5)
        XCTAssertTrue(store.isEmpty)
        for value in 200..<263 {
            XCTAssertTrue(store.addAndReport(payload: ["value": value]))
            XCTAssertEqual(writes, 5)
        }
        XCTAssertTrue(store.addAndReport(payload: ["value": 263]))
        XCTAssertEqual(writes, 6)

        let restored = OfflineEventStore(maxEvents: 300, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let values = try restored.batch(maxCount: 300).map { try decodePayload($0.payloadData)["value"] as? Int }
        XCTAssertEqual(values, Array(200..<264).map { Optional($0) })
    }

    /**
     Проверяет сохранение базового checkpoint при повторных отказах и восстановление FIFO после смешанных операций.
     */
    func testFailedCheckpointsKeepBaseAndRecoverFifo() throws {
        var writes = 0
        var shouldFail = false
        let store = OfflineEventStore(maxEvents: 300, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            if shouldFail { throw TestCheckpointWriteError.failed }
            try data.write(to: url, options: .atomic)
        })
        XCTAssertTrue(store.restore())
        let journalURL = eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName)
        let initialCheckpoint = try Data(contentsOf: journalURL)
        shouldFail = true
        for value in 0..<130 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        XCTAssertEqual(writes, 3)
        for _ in 0..<30 { store.removeFirst() }
        for value in 130..<161 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        XCTAssertEqual(writes, 3)
        XCTAssertTrue(try Data(contentsOf: journalURL).starts(with: initialCheckpoint))
        let restoredBeforeRetry = OfflineEventStore(maxEvents: 300, fileManager: fileManager)
        XCTAssertTrue(restoredBeforeRetry.restore())
        XCTAssertEqual(try restoredBeforeRetry.batch(maxCount: 300).map { try decodePayload($0.payloadData)["value"] as? Int }, Array(30..<161).map { Optional($0) })
        XCTAssertTrue(store.addAndReport(payload: ["value": 161]))
        XCTAssertEqual(writes, 4)

        shouldFail = false
        for value in 162..<226 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        XCTAssertEqual(writes, 5)
        XCTAssertEqual(try journalState().changes, 0)
        XCTAssertTrue(store.addAndReport(payload: ["value": 226]))
        XCTAssertEqual(writes, 5)
        let restored = OfflineEventStore(maxEvents: 300, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(try restored.batch(maxCount: 300).map { try decodePayload($0.payloadData)["value"] as? Int }, Array(30..<227).map { Optional($0) })
    }

    /**
     Проверяет пакетный повтор при отказе атомарной замены журнала из-за прав каталога.
     */
    func testJournalCheckpointWriteFailureKeepsDeletionRetriesBatched() throws {
        var writes = 0
        var shouldBlockCheckpoint = false
        let directory = eventsDirectory()
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            if shouldBlockCheckpoint {
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            }
            try data.write(to: url, options: .atomic)
        })
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        for value in 0..<128 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        XCTAssertEqual(writes, 3)
        let events = store.batch(maxCount: 200)
        shouldBlockCheckpoint = true
        XCTAssertTrue(store.remove(uuids: Set(events.prefix(64).map(\.uuid))))
        XCTAssertEqual(writes, 4)
        for _ in 0..<63 {
            store.removeFirst()
            XCTAssertEqual(writes, 4)
        }
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(try journalState().uuids, events.suffix(1).map(\.uuid))

        shouldBlockCheckpoint = false
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        store.removeFirst()
        XCTAssertEqual(writes, 5)
        XCTAssertTrue(store.isEmpty)
        XCTAssertTrue(try journalState().uuids.isEmpty)
        XCTAssertTrue(try journalState().deletedUUIDs.isEmpty)
        XCTAssertEqual(try journalState().changes, 0)
        let restored = OfflineEventStore(maxEvents: 200, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
        for event in events {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(event.uuid).json").path))
        }
    }

    /**
     Проверяет удаление подтвержденных файлов и восстановление оставшегося FIFO.
     */
    func testBatchRemovalDeletesFilesBeforeCheckpoint() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<70 {
            _ = store.add(payload: ["value": value])
        }
        let events = store.batch(maxCount: 70)
        let removedEvents = Array(events.prefix(30)) + [events[40], events[65]]
        let removedUUIDs = Set(removedEvents.map(\.uuid))

        store.remove(uuids: removedUUIDs)

        XCTAssertEqual(writes, 2)
        for event in removedEvents {
            let eventUrl = eventsDirectory().appendingPathComponent("\(event.uuid).json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: eventUrl.path))
        }
        let restored = OfflineEventStore(maxEvents: 200, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let remainingUUIDs = events.filter { !removedUUIDs.contains($0.uuid) }.map(\.uuid)
        XCTAssertEqual(restored.batch(maxCount: 70).map(\.uuid), remainingUUIDs)
    }

    /**
     Проверяет единственную контрольную точку при большом пакетном удалении.
     */
    func testLargeBatchRemovalWritesAtMostOneCheckpoint() {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 300, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<200 {
            _ = store.add(payload: ["value": value])
        }
        let events = store.batch(maxCount: 200)
        let previousWrites = writes
        store.remove(uuids: Set(events.map(\.uuid)))
        XCTAssertEqual(writes - previousWrites, 1)
        XCTAssertEqual(store.count, 0)
    }

    /**
     Проверяет групповое удаление поврежденных файлов при чтении очереди.
     */
    func testCorruptedEventsUseBoundedCheckpoints() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<130 {
            _ = store.add(payload: ["value": value])
        }
        let events = store.batch(maxCount: 130)
        for event in events.prefix(100) {
            try Data("invalid".utf8).write(to: eventsDirectory().appendingPathComponent("\(event.uuid).json"))
        }
        let previousWrites = writes
        let batch = store.batch(maxCount: 130)
        XCTAssertEqual(writes - previousWrites, 1)
        XCTAssertEqual(batch.count, 30)
        XCTAssertEqual(try decodePayload(XCTUnwrap(batch.first).payloadData)["value"] as? Int, 100)
    }

    /**
     Проверяет групповую обработку поврежденных файлов в начале очереди.
     */
    func testCorruptedHeadsUseOneCheckpoint() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<130 {
            _ = store.add(payload: ["value": value])
        }
        let events = store.batch(maxCount: 130)
        for event in events.prefix(100) {
            try Data("invalid".utf8).write(to: eventsDirectory().appendingPathComponent("\(event.uuid).json"))
        }
        let previousWrites = writes
        let head = try XCTUnwrap(store.peek())
        XCTAssertEqual(writes - previousWrites, 1)
        XCTAssertEqual(try decodePayload(head.payloadData)["value"] as? Int, 100)
    }

    /**
     Проверяет единственный checkpoint при удалении поврежденных событий во время обновления attempts.
     */
    func testBatchAttemptUpdatesCheckpointCorruptedEventsOnce() throws {
        var writes = 0
        let store = OfflineEventStore(maxEvents: 200, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        for value in 0..<130 {
            _ = store.add(payload: ["value": value])
        }
        let events = store.batch(maxCount: 130)
        for event in events.prefix(100) {
            try Data("invalid".utf8).write(to: eventsDirectory().appendingPathComponent("\(event.uuid).json"))
        }
        let previousWrites = writes

        XCTAssertEqual(store.updateAttempts(for: events), 1)

        XCTAssertEqual(writes - previousWrites, 1)
        let remainingEvents = store.batch(maxCount: 130)
        XCTAssertEqual(remainingEvents.map(\.uuid), events.suffix(30).map(\.uuid))
        XCTAssertTrue(remainingEvents.allSatisfy { $0.attempts == 1 })
    }

    /**
     Проверяет восстановление после вытеснения событий при устаревшем индексе.
     */
    func testRestoreAfterTrimWithStaleIndex() throws {
        let store = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let checkpoint = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(checkpoint.restore())
        _ = checkpoint.add(payload: ["value": 3])
        _ = checkpoint.add(payload: ["value": 4])
        let restored = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let events = restored.batch(maxCount: 2)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(try decodePayload(events[0].payloadData)["value"] as? Int, 3)
        XCTAssertEqual(try decodePayload(events[1].payloadData)["value"] as? Int, 4)
    }

    /**
     Проверяет порядок и вытеснение после многократного сдвига начала очереди и перезапуска.
     */
    func testRepeatedEvictionsPreserveFifoAcrossCheckpoints() throws {
        let limit = 17
        let store = OfflineEventStore(maxEvents: limit, fileManager: fileManager)
        var identifiers: [String] = []
        for value in 0..<90 {
            let addition = try XCTUnwrap(store.addAndReportDiscarded(payload: ["value": value]))
            let discarded: Set<String> = value < limit ? [] : [identifiers[value - limit]]
            XCTAssertEqual(addition.discardedEventIdentifiers, discarded)
            XCTAssertEqual(store.count, min(value + 1, limit))
            identifiers.append(addition.eventIdentifier)
        }

        let retained = Array(identifiers.suffix(limit))
        XCTAssertEqual(store.batch(maxCount: limit).map(\.uuid), retained)
        let middle = retained[5]
        XCTAssertTrue(store.remove(uuids: [middle]))
        let addition = try XCTUnwrap(store.addAndReportDiscarded(payload: ["value": 90]))
        XCTAssertTrue(addition.discardedEventIdentifiers.isEmpty)
        let expected = retained.filter { $0 != middle } + [addition.eventIdentifier]
        XCTAssertEqual(store.batch(maxCount: limit).map(\.uuid), expected)

        let reopened = OfflineEventStore(maxEvents: limit, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(reopened.batch(maxCount: limit).map(\.uuid), expected)
    }

    /**
     Проверяет, что отказ записи добавления в журнал сохраняет событие в заполненной очереди.
     */
    func testFailedAdditionDoesNotEvictEventFromFullQueue() throws {
        let store = OfflineEventStore(maxEvents: 1, fileManager: fileManager)
        let saved = try XCTUnwrap(store.addAndReturnIdentifier(payload: ["value": 1]))
        let journalURL = eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName)
        let heldJournal = tempDir.appendingPathComponent("held-journal")
        try fileManager.moveItem(at: journalURL, to: heldJournal)

        XCTAssertNil(store.addAndReportDiscarded(payload: ["value": 2]))
        XCTAssertEqual(store.peek()?.uuid, saved)
        XCTAssertEqual(store.count, 1)

        try fileManager.moveItem(at: heldJournal, to: journalURL)
        let addition = try XCTUnwrap(store.addAndReportDiscarded(payload: ["value": 3]))
        XCTAssertEqual(addition.discardedEventIdentifiers, [saved])
        let reopened = OfflineEventStore(maxEvents: 1, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(reopened.peek()?.uuid, addition.eventIdentifier)
    }

    /**
     Проверяет, что неудаленный вытесненный файл не возвращается после подтверждения оставшейся очереди.
     */
    func testFailedTrimDeletionDoesNotRestoreEvictedEventAfterAcknowledgement() throws {
        let store = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let evicted = try XCTUnwrap(store.peek()).uuid
        var writes = 0
        let checkpoint = OfflineEventStore(maxEvents: 2, fileManager: fileManager, checkpointWriter: { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        })
        XCTAssertTrue(checkpoint.restore())
        let indexUrl = eventsDirectory().appendingPathComponent("queue_index.json")
        let indexData = try? Data(contentsOf: indexUrl)
        fileManager.failingEventIdentifiers = [evicted]

        let addition = try XCTUnwrap(checkpoint.addAndReportDiscarded(payload: ["value": 3]))

        XCTAssertEqual(addition.discardedEventIdentifiers, [evicted])
        XCTAssertFalse(try journalState().deletedUUIDs.isEmpty)
        let pending = checkpoint.batch(maxCount: 2)
        XCTAssertEqual(try pending.map { try decodePayload($0.payloadData)["value"] as? Int }, [2, 3])
        XCTAssertTrue(checkpoint.remove(uuids: Set(pending.map(\.uuid))))
        XCTAssertTrue(checkpoint.isEmpty)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(try? Data(contentsOf: indexUrl), indexData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(evicted).json").path))

        let restored = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
        XCTAssertFalse(try journalState().deletedUUIDs.isEmpty)

        fileManager.failingEventIdentifiers = []
        let recovered = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(recovered.restore())
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertTrue(try deletionFileURLs().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(evicted).json").path))
    }

    /**
     Проверяет журнал вытеснения при восстановлении из event-файлов до записи контрольной точки.
     */
    func testFailedTrimDuringRestoreDoesNotRestoreEvictedEventAfterAcknowledgement() throws {
        let store = OfflineEventStore(maxEvents: 3, fileManager: fileManager)
        for value in 1...3 { _ = store.add(payload: ["value": value]) }
        let evicted = try XCTUnwrap(store.peek()).uuid
        fileManager.failingEventIdentifiers = [evicted]
        let restored = OfflineEventStore(maxEvents: 2, fileManager: fileManager)

        XCTAssertTrue(restored.restore())
        XCTAssertFalse(try journalState().deletedUUIDs.isEmpty)
        let pending = restored.batch(maxCount: 2)
        XCTAssertEqual(try pending.map { try decodePayload($0.payloadData)["value"] as? Int }, [2, 3])
        XCTAssertTrue(restored.remove(uuids: Set(pending.map(\.uuid))))

        let restarted = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(restarted.restore())
        XCTAssertTrue(restarted.isEmpty)
        fileManager.failingEventIdentifiers = []
        let recovered = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(recovered.restore())
        XCTAssertTrue(recovered.isEmpty)
        XCTAssertTrue(try deletionFileURLs().isEmpty)
    }

    /**
     Проверяет удаление добавляемого события без оставшегося журнала при нулевой вместимости очереди.
     */
    func testAddWithZeroCapacityDoesNotLeaveEventsOrDeletionJournal() throws {
        let store = OfflineEventStore(maxEvents: 0, fileManager: fileManager)

        XCTAssertNil(store.addAndReportDiscarded(payload: ["value": 1]))
        XCTAssertTrue(store.isEmpty)
        XCTAssertTrue(try deletionFileURLs().isEmpty)
        let eventFiles = try FileManager.default.contentsOfDirectory(at: eventsDirectory(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && $0.lastPathComponent != "queue_index.json" }
        XCTAssertTrue(eventFiles.isEmpty)
        let restored = OfflineEventStore(maxEvents: 0, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
    }

    /**
     Проверяет сохранность индекса и FIFO после временной ошибки чтения события при восстановлении.
     */
    func testRestoreRetriesEventReadFailureWithoutChangingIndex() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let events = store.batch(maxCount: 10)
        let identifiers = events.map(\.uuid)
        let indexUrl = eventsDirectory().appendingPathComponent("queue_index.json")
        let indexData = try JSONSerialization.data(withJSONObject: identifiers)
        try indexData.write(to: indexUrl, options: .atomic)
        var shouldFail = true
        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager, fileReader: { url in
            if shouldFail, url.deletingPathExtension().lastPathComponent == identifiers.first {
                throw CocoaError(.fileReadNoPermission)
            }
            return try Data(contentsOf: url)
        })

        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isRestored)
        XCTAssertNil(restored.peek())
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(try? Data(contentsOf: indexUrl), indexData)
        for identifier in identifiers {
            XCTAssertTrue(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(identifier).json").path))
        }

        shouldFail = false
        XCTAssertTrue(restored.addAndReport(payload: ["value": 3]))
        XCTAssertEqual(try restored.batch(maxCount: 10).map { try decodePayload($0.payloadData)["value"] as? Int }, [1, 2, 3])
        let restarted = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restarted.restore())
        XCTAssertEqual(try restarted.batch(maxCount: 10).map { try decodePayload($0.payloadData)["value"] as? Int }, [1, 2, 3])
    }

    /**
     Проверяет, что временно недоступный журнал не заменяется восстановлением из файлов.
     */
    func testRestoreRetriesJournalReadFailureWithoutChangingFiles() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        let identifier = try XCTUnwrap(store.peek()).uuid
        let journalUrl = eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName)
        let journalData = try Data(contentsOf: journalUrl)
        var shouldFail = true
        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager, fileReader: { url in
            if shouldFail, url.lastPathComponent == OfflineQueueJournal.fileName {
                throw CocoaError(.fileReadNoPermission)
            }
            return try Data(contentsOf: url)
        })

        XCTAssertFalse(restored.restore())
        XCTAssertEqual(try Data(contentsOf: journalUrl), journalData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(identifier).json").path))
        shouldFail = false
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.peek()?.uuid, identifier)
    }

    /**
     Проверяет отказ добавления при некорректном payload и ошибке записи файла.
     */
    func testAddRejectsInvalidPayloadAndFileWriteError() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertFalse(store.addAndReport(payload: ["invalid": Date()]))
        XCTAssertEqual(store.count, 0)

        let invalidDirectory = tempDir.appendingPathComponent("not-a-directory")
        try Data().write(to: invalidDirectory)
        let invalidFileManager = TestFileManager(applicationSupportDirectory: invalidDirectory)
        let inaccessibleStore = OfflineEventStore(maxEvents: 10, fileManager: invalidFileManager)
        XCTAssertFalse(inaccessibleStore.addAndReport(payload: ["value": 1]))
        XCTAssertEqual(inaccessibleStore.count, 0)
    }

    /**
     Проверяет исключение event-файла без подтвержденной записи добавления.
     */
    func testRestoreIgnoresOrphanWithoutJournalAddition() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "indexed"])
        let indexed = try XCTUnwrap(store.peek())
        let indexedSequence = try XCTUnwrap(indexed.sequence)
        let orphanUUID = "orphan-event"
        let orphanData = try JSONSerialization.data(withJSONObject: [
            "uuid": orphanUUID,
            "payload": ["eventName": "orphan"],
            "attempts": 0,
            "sequence": indexedSequence + 1
        ])
        try orphanData.write(to: eventsDirectory().appendingPathComponent("\(orphanUUID).json"), options: .atomic)

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())

        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(try decodePayload(XCTUnwrap(restored.peek()).payloadData)["eventName"] as? String, "indexed")
        restored.removeFirst()
        XCTAssertTrue(restored.isEmpty)
    }

    /**
     Проверяет очистку незавершенного нового добавления без удаления legacy-файлов.
     */
    func testRestoreRemovesUncommittedPendingAdditionOnly() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(store.addAndReport(payload: ["value": 1]))
        let retained = try XCTUnwrap(store.peek())
        let uuid = UUID().uuidString
        let pending = eventsDirectory().appendingPathComponent("queue_addition_\(uuid).pending")
        let legacy = eventsDirectory().appendingPathComponent("\(UUID().uuidString).json")
        try Data("uncommitted".utf8).write(to: pending)
        try Data("legacy".utf8).write(to: legacy)

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 10).map(\.uuid), [retained.uuid])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    /**
     Проверяет публикацию подтвержденного файла после прерывания до переименования.
     */
    func testRestorePublishesCommittedPendingAdditionInFifoOrder() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        for value in 0..<3 { XCTAssertTrue(store.addAndReport(payload: ["value": value])) }
        let events = store.batch(maxCount: 10)
        let uuid = try XCTUnwrap(events.last).uuid
        let event = eventsDirectory().appendingPathComponent("\(uuid).json")
        let pending = eventsDirectory().appendingPathComponent("queue_addition_\(uuid).pending")
        try FileManager.default.moveItem(at: event, to: pending)

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 10).map(\.uuid), events.map(\.uuid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: event.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
    }

    /**
     Проверяет доступность и пакетное удаление события при временной ошибке публикации.
     */
    func testFailedPendingPublicationKeepsEventReadableAndRemovable() throws {
        fileManager.failingPendingAdditionMoves = true
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(store.addAndReport(payload: ["value": 1]))
        let uuid = try XCTUnwrap(store.peek()).uuid
        let pending = eventsDirectory().appendingPathComponent("queue_addition_\(uuid).pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.peek()?.uuid, uuid)
        restored.updateAttempts(uuid: uuid, newAttempts: 2)
        XCTAssertEqual(restored.peek()?.attempts, 2)
        XCTAssertTrue(restored.remove(uuids: [uuid]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        let reopened = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertTrue(reopened.isEmpty)
    }

    /**
     Проверяет повторную очистку неподтвержденного временного файла после ошибки удаления.
     */
    func testRestoreRetriesUncommittedPendingAdditionCleanup() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(store.restore())
        let uuid = UUID().uuidString
        let pending = eventsDirectory().appendingPathComponent("queue_addition_\(uuid).pending")
        try Data("uncommitted".utf8).write(to: pending)
        fileManager.failingEventIdentifiers = [uuid]

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
        fileManager.failingEventIdentifiers = []
        let reopened = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
    }

    /**
     Проверяет отсутствие очистки временного файла при ошибке изоляции поврежденного журнала.
     */
    func testFailedCorruptedJournalBackupKeepsPendingAdditionUntouched() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(store.restore())
        let pending = eventsDirectory().appendingPathComponent("queue_addition_\(UUID().uuidString).pending")
        let data = Data("uncommitted".utf8)
        try data.write(to: pending)
        try Data("invalid\n".utf8).write(to: eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName))
        fileManager.failingJournalBackup = true

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertFalse(restored.restore())
        XCTAssertEqual(try Data(contentsOf: pending), data)
    }

    /**
     Проверяет восстановление очереди из файлов при отсутствии индекса.
     */
    func testRestoreQueueWithoutIndexBuildsQueueFromEventFiles() throws {
        let eventsDir = eventsDirectory()
        try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        try payloadData(eventName: "a").write(to: eventsDir.appendingPathComponent("a.json"))
        try payloadData(eventName: "b").write(to: eventsDir.appendingPathComponent("b.json"))
        try payloadData(eventName: "c").write(to: eventsDir.appendingPathComponent("c.json"))

        let restored = OfflineEventStore(maxEvents: 2, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let head = try XCTUnwrap(restored.peek())
        let json = try decodePayload(head.payloadData)

        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(json["eventName"] as? String, "b")
    }

    /**
     Проверяет FIFO-выборку batch по максимальному количеству событий.
     */
    func testBatchRespectsCountLimit() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "first"])
        _ = store.add(payload: ["eventName": "second"])
        _ = store.add(payload: ["eventName": "third"])

        let batch = store.batch(maxCount: 2)

        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(try decodePayload(batch[0].payloadData)["eventName"] as? String, "first")
        XCTAssertEqual(try decodePayload(batch[1].payloadData)["eventName"] as? String, "second")
    }

    /**
     Проверяет удаление подтвержденных UUID без изменения порядка остальных событий.
     */
    func testRemoveUUIDsKeepsUnconfirmedEventsInOrder() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["eventName": "first"])
        _ = store.add(payload: ["eventName": "second"])
        _ = store.add(payload: ["eventName": "third"])
        let events = store.batch(maxCount: 3)

        store.remove(uuids: [events[0].uuid, events[2].uuid])

        let remaining = try XCTUnwrap(store.peek())
        XCTAssertEqual(store.count, 1)
        XCTAssertEqual(try decodePayload(remaining.payloadData)["eventName"] as? String, "second")
    }

    /**
     Проверяет отсутствие файловых операций при создании хранилища.
     */
    func testInitializationDoesNotCreateEventsDirectory() {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)

        XCTAssertFalse(store.isRestored)
        XCTAssertFalse(FileManager.default.fileExists(atPath: eventsDirectory().path))
    }

    /**
     Проверяет единый журнал batch и исключение неудаленных подтвержденных файлов после перезапуска.
     */
    func testFailedBatchDeletionIsExcludedFromRestoredQueue() throws {
        let store = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        for value in 0..<70 {
            _ = store.add(payload: ["value": value])
        }
        let events = store.batch(maxCount: 70)
        let removed = Set([events[0].uuid, events[65].uuid, events[69].uuid])
        fileManager.failingEventIdentifiers = removed

        XCTAssertTrue(store.remove(uuids: removed))
        XCTAssertTrue(try journalState().deletedUUIDs.isSuperset(of: removed))

        let restored = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        let remaining = events.filter { !removed.contains($0.uuid) }.map(\.uuid)
        XCTAssertEqual(restored.batch(maxCount: 100).map(\.uuid), remaining)
        XCTAssertFalse(try journalState().deletedUUIDs.isEmpty)

        fileManager.failingEventIdentifiers = []
        let recovered = OfflineEventStore(maxEvents: 100, fileManager: fileManager)
        XCTAssertTrue(recovered.restore())
        XCTAssertEqual(recovered.batch(maxCount: 100).map(\.uuid), remaining)
        XCTAssertTrue(try deletionFileURLs().isEmpty)
        for uuid in removed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(uuid).json").path))
        }
    }

    /**
     Проверяет восстановление после фиксации удаления до очистки event-файлов.
     */
    func testRestoreReplaysPartiallyCompletedBatchDeletion() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        for value in 0..<3 { _ = store.add(payload: ["value": value]) }
        let events = store.batch(maxCount: 3)
        let journal = OfflineQueueJournal(eventsDirectory: eventsDirectory())
        try journal.appendDeletion(uuids: Set(events.prefix(2).map(\.uuid)), nextSequence: try journalState().nextSequence)
        try FileManager.default.removeItem(at: eventsDirectory().appendingPathComponent("\(events[0].uuid).json"))

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 10).map(\.uuid), [events[2].uuid])
        XCTAssertFalse(FileManager.default.fileExists(atPath: eventsDirectory().appendingPathComponent("\(events[1].uuid).json").path))
    }


    /**
     Проверяет сохранение очереди при ошибке записи журнала и повторное пакетное удаление.
     */
    func testFailedDeletionJournalWriteKeepsBatchForLocalRetry() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let events = store.batch(maxCount: 10)
        let removed = Set(events.map(\.uuid))
        let backup = tempDir.appendingPathComponent("held-events", isDirectory: true)
        try FileManager.default.moveItem(at: eventsDirectory(), to: backup)

        XCTAssertFalse(store.remove(uuids: removed))
        XCTAssertEqual(store.count, 2)

        try FileManager.default.moveItem(at: backup, to: eventsDirectory())
        XCTAssertEqual(store.batch(maxCount: 10).map(\.uuid), events.map(\.uuid))
        XCTAssertTrue(store.remove(uuids: removed))
        XCTAssertEqual(store.count, 0)
        XCTAssertTrue(try deletionFileURLs().isEmpty)
        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
    }

    /**
     Проверяет восстановление после повреждения базы без возврата orphan-файлов в очередь.
     */
    func testCorruptedJournalRecoversWithoutFallingBackToEventFiles() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        let journal = eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName)
        let corrupted = Data("invalid\n".utf8)
        try corrupted.write(to: journal)

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager, fileReader: { url in
            if url.pathExtension == "json" { XCTFail("Old snapshot and event files must not be read") }
            return try Data(contentsOf: url)
        })
        XCTAssertTrue(restored.restore())
        XCTAssertTrue(restored.isEmpty)
        let backups = try FileManager.default.contentsOfDirectory(at: eventsDirectory(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "corrupt" }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), corrupted)
        XCTAssertTrue(restored.addAndReport(payload: ["value": 2]))
        let reopened = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(try reopened.batch(maxCount: 10).map { try decodePayload($0.payloadData)["value"] as? Int }, [2])
    }


    /**
     Проверяет восстановление полного префикса журнала и очистку незавершенного хвоста.
     */
    func testIncompleteJournalTailKeepsCommittedPrefix() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        let identifier = try XCTUnwrap(store.peek()).uuid
        let url = eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName)
        let committed = try Data(contentsOf: url)
        var incomplete = committed
        incomplete.append(Data("{\"kind\":\"remove\"".utf8))
        try incomplete.write(to: url)

        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.peek()?.uuid, identifier)
        XCTAssertEqual(try Data(contentsOf: url), committed)
        XCTAssertTrue(restored.addAndReport(payload: ["value": 2]))
        let reopened = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        XCTAssertTrue(reopened.restore())
        XCTAssertEqual(try reopened.batch(maxCount: 10).map { try decodePayload($0.payloadData)["value"] as? Int }, [1, 2])
    }


    /**
     Проверяет повтор восстановления недоступного журнала без потери подтверждений.
     */
    func testJournalReadFailureIsRetriedWithoutIsolation() throws {
        let store = OfflineEventStore(maxEvents: 10, fileManager: fileManager)
        _ = store.add(payload: ["value": 1])
        _ = store.add(payload: ["value": 2])
        let events = store.batch(maxCount: 10)
        fileManager.failingEventIdentifiers = [events[0].uuid]
        XCTAssertTrue(store.remove(uuids: [events[0].uuid]))
        let url = eventsDirectory().appendingPathComponent(OfflineQueueJournal.fileName)
        let saved = try Data(contentsOf: url)
        var shouldFail = true
        let restored = OfflineEventStore(maxEvents: 10, fileManager: fileManager, fileReader: { path in
            if shouldFail, path == url { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: path)
        })

        XCTAssertFalse(restored.restore())
        XCTAssertEqual(try Data(contentsOf: url), saved)
        shouldFail = false
        XCTAssertTrue(restored.restore())
        XCTAssertEqual(restored.batch(maxCount: 10).map(\.uuid), [events[1].uuid])
    }


    /**
     Читает подтвержденное дисковое состояние независимо от экземпляра хранилища.
     */
    private func journalState() throws -> OfflineQueueJournal.State {
        try XCTUnwrap(OfflineQueueJournal(eventsDirectory: eventsDirectory()).restore(fileReader: { try Data(contentsOf: $0) }))
    }

    /**
     Возвращает записи журнала пакетных удалений.
     */
    private func deletionFileURLs() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: eventsDirectory(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("queue_deletion_") && $0.pathExtension == "pending" }
    }

    /**
     Декодирует JSON-данные payload в словарь.
     - Parameters:
       - data: JSON-данные payload.
     - Returns: Словарь payload.
     */
    private func decodePayload(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /**
     Возвращает каталог файлов offline-событий.
     - Returns: URL каталога событий.
     */
    private func eventsDirectory() -> URL {
        tempDir.appendingPathComponent("com.clickstream.sdk/events", isDirectory: true)
    }

    /**
     Создает JSON-данные payload с именем события.
     - Parameters:
       - eventName: Имя события.
     - Returns: JSON-данные payload.
     */
    private func payloadData(eventName: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["eventName": eventName])
    }
}

private enum TestCheckpointWriteError: Error {
    case failed
}

/**
 Подменяет каталог Application Support для тестов.
 */
private final class TestFileManager: FileManager, @unchecked Sendable {
    private let applicationSupportDirectory: URL
    var failingEventIdentifiers = Set<String>()
    var failingPendingAdditionMoves = false
    var failingJournalBackup = false

    /**
     Создает файловый менеджер с тестовым каталогом Application Support.
     - Parameters:
       - applicationSupportDirectory: Тестовый каталог Application Support.
     */
    init(applicationSupportDirectory: URL) {
        self.applicationSupportDirectory = applicationSupportDirectory
        super.init()
    }

    /**
     Возвращает тестовый каталог для Application Support.
     - Parameters:
       - directory: Запрашиваемый системный каталог.
       - domainMask: Область поиска системного каталога.
     - Returns: Массив URL для запрошенного каталога.
     */
    override func urls(for directory: SearchPathDirectory, in domainMask: SearchPathDomainMask) -> [URL] {
        if directory == .applicationSupportDirectory {
            return [applicationSupportDirectory]
        }
        return super.urls(for: directory, in: domainMask)
    }

    /**
     Моделирует отказ удаления выбранных event-файлов без изменения записей журнала.
     */
    override func removeItem(at URL: URL) throws {
        if URL.pathExtension == "json", failingEventIdentifiers.contains(URL.deletingPathExtension().lastPathComponent) {
            throw CocoaError(.fileWriteNoPermission)
        }
        if URL.lastPathComponent.hasPrefix("queue_addition_"), URL.pathExtension == "pending",
           failingEventIdentifiers.contains(String(URL.deletingPathExtension().lastPathComponent.dropFirst("queue_addition_".count))) {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.removeItem(at: URL)
    }

    /**
     Моделирует временную ошибку публикации уже подтвержденного добавления.
     */
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if failingPendingAdditionMoves, srcURL.lastPathComponent.hasPrefix("queue_addition_") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }

    /**
     Моделирует отказ сохранения копии поврежденного журнала до изменения состояния очереди.
     */
    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        if failingJournalBackup, dstURL.pathExtension == "corrupt" {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.copyItem(at: srcURL, to: dstURL)
    }
}
