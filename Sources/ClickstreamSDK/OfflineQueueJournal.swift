import Foundation

/**
 Хранит подтвержденное состояние очереди и последовательный журнал его изменений.
 */
internal final class OfflineQueueJournal {
    static let fileName = "queue_journal.log"
    private static let corruptionBackupPrefix = "queue_journal_"
    private static let corruptionBackupLimit = 3

    struct State {
        var uuids: [String]
        var deletedUUIDs: Set<String>
        var nextSequence: Int64
        var changes = 0
    }

    private struct Record: Codable {
        let version: Int
        let kind: String
        let uuids: [String]
        let deletedUUIDs: [String]
        let nextSequence: Int64
    }

    private let url: URL
    private let fileManager: FileManager
    private let checkpointWriter: (Data, URL) throws -> Void
    private var corruptionBackupURL: URL?
    private(set) var requiresRecovery = false

    /**
     Привязывает журнал к каталогу offline-очереди без файловых операций.
     */
    init(
        eventsDirectory: URL,
        fileManager: FileManager = .default,
        checkpointWriter: ((Data, URL) throws -> Void)? = nil
    ) {
        url = eventsDirectory.appendingPathComponent(Self.fileName)
        self.fileManager = fileManager
        self.checkpointWriter = checkpointWriter ?? { data, url in
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /**
     Проверяет допустимость идентификатора перед обращением к event-файлу.
     */
    static func isSafeIdentifier(_ uuid: String) -> Bool {
        !uuid.isEmpty && uuid != "." && uuid != ".." && uuid != "queue_index"
            && !uuid.contains("/") && !uuid.contains("\\")
    }

    /**
     Восстанавливает завершенные операции, пропуская поврежденные строки журнала.
     */
    func restore(fileReader: ((URL) throws -> Data)? = nil) throws -> State? {
        let handle: FileHandle?
        var suppliedData: Data?
        do {
            if let fileReader {
                suppliedData = try fileReader(url)
                handle = nil
            } else {
                handle = try FileHandle(forReadingFrom: url)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        defer { try? handle?.close() }
        var state: State?
        var buffer = Data()
        var validOffset: UInt64 = 0
        var suppliedOffset = 0
        var hasCorruption = false
        while true {
            let chunk: Data
            if let suppliedData {
                let end = min(suppliedData.count, suppliedOffset + 65_536)
                let startIndex = suppliedData.index(suppliedData.startIndex, offsetBy: suppliedOffset)
                let endIndex = suppliedData.index(suppliedData.startIndex, offsetBy: end)
                chunk = suppliedData.subdata(in: startIndex..<endIndex)
                suppliedOffset = end
            } else {
                chunk = try handle?.read(upToCount: 65_536) ?? Data()
            }
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let recordData = buffer.subdata(in: buffer.startIndex..<end)
                do {
                    state = try applying(recordData, to: state)
                } catch {
                    hasCorruption = true
                    requiresRecovery = true
                    if state == nil {
                        state = State(uuids: [], deletedUUIDs: [], nextSequence: 0)
                    }
                }
                let consumed = buffer.distance(from: buffer.startIndex, to: end) + 1
                validOffset += UInt64(consumed)
                buffer.removeFirst(consumed)
            }
        }
        if state == nil {
            hasCorruption = true
            requiresRecovery = true
        }
        var restored = state ?? State(uuids: [], deletedUUIDs: [], nextSequence: 0)
        if hasCorruption {
            try preserveCorruptedJournal()
            restored.changes = 0
            try checkpoint(restored)
            ClickstreamLogger.log("OfflineEventStore: recovered journal using valid records; original journal preserved.")
        } else if !buffer.isEmpty {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: validOffset)
            try handle.synchronize()
        }
        requiresRecovery = false
        return restored
    }

    /**
     Проверяет одну запись в памяти и применяет ее без изменения исходного состояния при ошибке.
     */
    private func applying(_ data: Data, to state: State?) throws -> State {
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard record.version == 1,
              record.nextSequence >= 0,
              Set(record.uuids).count == record.uuids.count,
              record.uuids.allSatisfy(Self.isSafeIdentifier),
              record.deletedUUIDs.allSatisfy(Self.isSafeIdentifier) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard var current = state else {
            guard record.kind == "checkpoint",
                  Set(record.uuids).isDisjoint(with: record.deletedUUIDs) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return State(uuids: record.uuids, deletedUUIDs: Set(record.deletedUUIDs), nextSequence: record.nextSequence)
        }
        guard record.kind == "add" || record.kind == "remove",
              record.kind != "add" || record.uuids.count == 1,
              record.kind != "remove" || record.uuids.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let deleted = Set(record.deletedUUIDs)
        current.uuids.removeAll { deleted.contains($0) }
        current.deletedUUIDs.formUnion(deleted)
        if record.kind == "add", let uuid = record.uuids.first {
            guard !current.deletedUUIDs.contains(uuid) else { throw CocoaError(.fileReadCorruptFile) }
            if !current.uuids.contains(uuid) { current.uuids.append(uuid) }
        }
        current.nextSequence = max(current.nextSequence, record.nextSequence)
        current.changes = min(64, current.changes + min(64, record.uuids.count + record.deletedUUIDs.count))
        return current
    }

    /**
     Сохраняет поврежденный журнал перед заменой, переиспользуя копию при повторе неудачного восстановления.
     */
    private func preserveCorruptedJournal() throws {
        if let corruptionBackupURL {
            pruneCorruptionBackups(keeping: corruptionBackupURL)
            return
        }
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("\(Self.corruptionBackupPrefix)\(UUID().uuidString).corrupt")
        do {
            try fileManager.copyItem(at: url, to: backup)
            corruptionBackupURL = backup
        } catch {
            if fileManager.fileExists(atPath: backup.path) {
                do {
                    try fileManager.removeItem(at: backup)
                } catch {
                    ClickstreamLogger.log("OfflineEventStore: failed to clean incomplete journal backup: \(error)")
                }
            }
            throw error
        }
        pruneCorruptionBackups(keeping: backup)
    }

    /**
     Ограничивает число диагностических копий, сохраняя исходник текущего восстановления.
     */
    private func pruneCorruptionBackups(keeping backup: URL) {
        do {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            let files = try fileManager.contentsOfDirectory(
                at: backup.deletingLastPathComponent(),
                includingPropertiesForKeys: Array(keys)
            )
            let previous = try files.compactMap { file -> (url: URL, modifiedAt: Date)? in
                guard file.lastPathComponent != backup.lastPathComponent, file.pathExtension == "corrupt" else { return nil }
                let name = file.deletingPathExtension().lastPathComponent
                guard name.hasPrefix(Self.corruptionBackupPrefix),
                      UUID(uuidString: String(name.dropFirst(Self.corruptionBackupPrefix.count))) != nil else { return nil }
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return (file, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.modifiedAt > $1.modifiedAt }
            for item in previous.dropFirst(Self.corruptionBackupLimit - 1) {
                do {
                    try fileManager.removeItem(at: item.url)
                } catch {
                    ClickstreamLogger.log("OfflineEventStore: failed to remove old journal backup: \(error)")
                }
            }
        } catch {
            ClickstreamLogger.log("OfflineEventStore: failed to list journal backups: \(error)")
        }
    }

    /**
     Атомарно заменяет журнал полным базовым состоянием очереди.
     */
    func checkpoint(_ state: State) throws {
        let data = try encodedRecord(kind: "checkpoint", uuids: state.uuids, deletedUUIDs: state.deletedUUIDs, nextSequence: state.nextSequence)
        try checkpointWriter(data, url)
        corruptionBackupURL = nil
        requiresRecovery = false
    }

    /**
     Фиксирует добавление и вытесненные события одной записью до изменения очереди в памяти.
     */
    func appendAddition(uuid: String, deletedUUIDs: Set<String>, nextSequence: Int64) throws {
        try append(encodedRecord(kind: "add", uuids: [uuid], deletedUUIDs: deletedUUIDs, nextSequence: nextSequence))
    }

    /**
     Фиксирует все подтвержденные удаления batch одной записью журнала.
     */
    func appendDeletion(uuids: Set<String>, nextSequence: Int64) throws {
        try append(encodedRecord(kind: "remove", uuids: [], deletedUUIDs: uuids, nextSequence: nextSequence))
    }

    /**
     Кодирует ограниченную операцию одной строкой JSON с маркером завершения.
     */
    private func encodedRecord(kind: String, uuids: [String], deletedUUIDs: Set<String>, nextSequence: Int64) throws -> Data {
        var data = try JSONEncoder().encode(Record(version: 1, kind: kind, uuids: uuids, deletedUUIDs: deletedUUIDs.sorted(), nextSequence: nextSequence))
        data.append(10)
        return data
    }

    /**
     Дописывает и синхронизирует операцию, откатывая неполную запись при ошибке.
     */
    private func append(_ data: Data) throws {
        guard !requiresRecovery else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let offset = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            let writeError = error
            do {
                try handle.truncate(atOffset: offset)
                try handle.synchronize()
            } catch {
                requiresRecovery = true
                ClickstreamLogger.log("OfflineEventStore: failed to roll back journal write: \(error)")
            }
            throw writeError
        }
    }
}
