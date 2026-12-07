import Foundation

/**
 Хранит offline-события на диске.
 */
internal final class OfflineEventStore {

    struct AddResult {
        let eventIdentifier: String
        let discardedEventIdentifiers: Set<String>
    }

    struct BatchResult {
        let events: [StoredEvent]
        let discardedEventIdentifiers: Set<String>
    }

    private static let indexFileName = "queue_index.json"
    private static let checkpointBatchSize = 64
    private static let deletionFilePrefix = "queue_deletion_"
    private static let additionFilePrefix = "queue_addition_"

    private struct EventFileRecord {
        let uuid: String
        let sequence: Int64?
        let modifiedAt: Date
    }

    private let maxEvents: Int
    private let fileManager: FileManager
    private let eventsDirectory: URL
    private let fileReader: (URL) throws -> Data
    private let journalReader: ((URL) throws -> Data)?
    private let journal: OfflineQueueJournal

    private var queue: ArraySlice<String> = []
    private var nextSequence: Int64
    private var changesSinceLastCheckpoint = 0
    private var pendingDeletions = Set<String>()
    private var pendingAdditions = Set<String>()
    private(set) var isRestored = false

    /**
     Создает хранилище offline-событий без чтения состояния с диска.
     - Parameters:
       - maxEvents: Максимальное количество событий в хранилище.
       - fileManager: Файловый менеджер для работы с диском.
       - checkpointWriter: Функция атомарной замены журнала контрольной точкой.
       - fileReader: Функция чтения файлов при восстановлении очереди.
     */
    init(
        maxEvents: Int,
        fileManager: FileManager = .default,
        checkpointWriter: ((Data, URL) throws -> Void)? = nil,
        fileReader: ((URL) throws -> Data)? = nil
    ) {
        self.maxEvents = maxEvents
        self.fileManager = fileManager
        let directory = Self.makeEventsDirectory(fileManager: fileManager)
        self.eventsDirectory = directory
        self.journal = OfflineQueueJournal(eventsDirectory: directory, fileManager: fileManager, checkpointWriter: checkpointWriter)
        self.fileReader = fileReader ?? { try Data(contentsOf: $0) }
        self.journalReader = fileReader
        self.nextSequence = Self.initialSequence()
    }

    /**
     Восстанавливает очередь и незавершенные удаления в вызывающем потоке.
     - Returns: Флаг успешного восстановления состояния.
     */
    @discardableResult
    func restore() -> Bool {
        guard !isRestored else { return true }
        do {
            try Self.prepareEventsDirectory(eventsDirectory, fileManager: fileManager)
            let restored: OfflineQueueJournal.State
            if let saved = try journal.restore(fileReader: journalReader) {
                restored = saved
            } else {
                restored = try Self.restoreLegacyQueue(
                    fileManager: fileManager,
                    eventsDirectory: eventsDirectory,
                    maxEvents: maxEvents,
                    fileReader: fileReader
                )
                try journal.checkpoint(restored)
            }
            queue = restored.uuids[...]
            nextSequence = restored.nextSequence
            pendingDeletions = restored.deletedUUIDs
            changesSinceLastCheckpoint = restored.changes
            restorePendingAdditions()
            completeDeletion(uuids: pendingDeletions)
            isRestored = true
            let excess = queue.count - max(0, maxEvents)
            if excess > 0, !remove(uuids: Set(queue.prefix(excess))) {
                isRestored = false
                return false
            }
            return true
        } catch {
            ClickstreamLogger.log("OfflineEventStore: failed to restore queue: \(error)")
            return false
        }
    }

    /**
     Возвращает URL файла события по его UUID.
     - Parameters:
       - uuid: Уникальный идентификатор события.
     - Returns: URL файла события.
     */
    private func eventUrl(uuid: String) -> URL {
        eventsDirectory.appendingPathComponent("\(uuid).json")
    }

    /**
     Возвращает временный файл добавления, которое еще не опубликовано после записи журнала.
     */
    private func pendingAdditionUrl(uuid: String) -> URL {
        eventsDirectory.appendingPathComponent("\(Self.additionFilePrefix)\(uuid).pending")
    }

    /**
     Добавляет событие в хранилище и возвращает новый размер очереди.
     - Parameters:
       - payload: Данные события для сохранения.
     - Returns: Текущий размер очереди.
     */
    func add(payload: [String: Any]) -> Int {
        _ = addAndReport(payload: payload)
        return queue.count
    }

    /**
     Добавляет событие и сообщает, удалось ли сохранить его на диске.
     - Parameters:
       - payload: Данные события для сохранения.
     - Returns: Флаг успешной записи события.
     */
    func addAndReport(payload: [String: Any]) -> Bool {
        addAndReturnIdentifier(payload: payload) != nil
    }

    /**
     Добавляет событие и возвращает его идентификатор после успешного сохранения.
     - Parameters:
       - payload: Данные события для сохранения.
     - Returns: Идентификатор сохраненного события или nil при ошибке.
     */
    func addAndReturnIdentifier(payload: [String: Any]) -> String? {
        addAndReportDiscarded(payload: payload)?.eventIdentifier
    }

    /**
     Добавляет событие и возвращает его идентификатор вместе с вытесненными элементами очереди.
     - Parameters:
       - payload: Данные события для сохранения.
     - Returns: Результат добавления или nil при ошибке.
     */
    func addAndReportDiscarded(payload: [String: Any]) -> AddResult? {
        guard isRestored || restore(), maxEvents > 0 else { return nil }
        let uuid = UUID().uuidString
        let sequence = nextSequence
        guard JSONSerialization.isValidJSONObject(payload),
              let payloadData = try? JSONSerialization.data(withJSONObject: payload),
              let data = serialize(StoredEvent(uuid: uuid, payloadData: payloadData, attempts: 0, sequence: sequence)) else {
            ClickstreamLogger.log("Failed to serialize event payload.")
            return nil
        }
        let overflow = max(0, queue.count - (maxEvents - 1))
        let trimmedUUIDs = Set(queue.prefix(overflow))
        do {
            try data.write(to: pendingAdditionUrl(uuid: uuid), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let followingSequence = sequence == Int64.max ? Int64.max : sequence + 1
            try journal.appendAddition(uuid: uuid, deletedUUIDs: trimmedUUIDs, nextSequence: followingSequence)
            queue.removeFirst(overflow)
            queue.append(uuid)
            if queue.startIndex >= queue.count {
                queue = Array(queue)[...]
            }
            nextSequence = followingSequence
            pendingAdditions.insert(uuid)
            publishPendingAddition(uuid: uuid)
            pendingDeletions.formUnion(trimmedUUIDs)
            completeDeletion(uuids: trimmedUUIDs)
            recordQueueChanges(1 + trimmedUUIDs.count)
            return AddResult(eventIdentifier: uuid, discardedEventIdentifiers: trimmedUUIDs)
        } catch {
            if journal.requiresRecovery {
                isRestored = false
            } else {
                do {
                    try fileManager.removeItem(at: pendingAdditionUrl(uuid: uuid))
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                } catch {
                    ClickstreamLogger.log("OfflineEventStore: failed to clean up pending addition: \(error)")
                }
            }
            ClickstreamLogger.log("OfflineEventStore: failed to add event: \(error)")
            return nil
        }
    }

    /**
     Возвращает количество событий в очереди.
     */
    var count: Int { queue.count }

    /**
     Проверяет, пуста ли очередь событий.
     */
    var isEmpty: Bool { queue.isEmpty }

    /**
     Возвращает первое событие из очереди без удаления.
     - Returns: Первое событие очереди или nil.
     */
    func peek() -> StoredEvent? {
        while let uuid = queue.first {
            do {
                if let stored = try readEvent(uuid: uuid) { return stored }
                guard remove(uuids: [uuid]) else { return nil }
            } catch {
                ClickstreamLogger.log("OfflineEventStore: failed to read event: \(error)")
                return nil
            }
        }
        return nil
    }

    /**
     Возвращает FIFO-подмножество событий в пределах заданного количества.
     - Parameters:
       - maxCount: Максимальное количество событий в batch.
     - Returns: Выбранные события без удаления из хранилища.
     */
    func batch(maxCount: Int) -> [StoredEvent] {
        batchAndReportDiscarded(maxCount: maxCount).events
    }

    /**
     Возвращает FIFO batch вместе с идентификаторами удаленных поврежденных событий.
     - Parameters:
       - maxCount: Максимальное количество событий в batch.
     - Returns: Выбранные и удаленные поврежденные события.
     */
    func batchAndReportDiscarded(maxCount: Int) -> BatchResult {
        let countLimit = max(1, maxCount)
        var selected: [StoredEvent] = []
        var discardedEventIdentifiers = Set<String>()
        var index = queue.startIndex

        while index < queue.endIndex, selected.count < countLimit {
            let uuid = queue[index]
            do {
                if let event = try readEvent(uuid: uuid) {
                    selected.append(event)
                } else {
                    discardedEventIdentifiers.insert(uuid)
                }
            } catch {
                ClickstreamLogger.log("OfflineEventStore: failed to read batch event: \(error)")
                break
            }
            index += 1
        }
        guard remove(uuids: discardedEventIdentifiers) else {
            return BatchResult(events: [], discardedEventIdentifiers: [])
        }
        return BatchResult(
            events: selected,
            discardedEventIdentifiers: discardedEventIdentifiers
        )
    }

    /**
     Удаляет первое событие из очереди и с диска.
     */
    func removeFirst() {
        guard let uuid = queue.first else { return }
        remove(uuids: [uuid])
    }

    /**
     Удаляет указанные события из очереди и с диска, сохраняя порядок остальных.
     - Parameters:
       - uuids: Идентификаторы событий для удаления.
     - Returns: Флаг сохранения подтверждения удаления на диске.
     */
    @discardableResult
    func remove(uuids: Set<String>) -> Bool {
        guard !uuids.isEmpty else { return true }
        guard isRestored || restore() else { return false }
        let removed = queue.filter { uuids.contains($0) }
        guard !removed.isEmpty else { return true }
        do {
            try journal.appendDeletion(uuids: Set(removed), nextSequence: nextSequence)
        } catch {
            if journal.requiresRecovery { isRestored = false }
            ClickstreamLogger.log("OfflineEventStore: failed to persist batch deletion: \(error)")
            return false
        }
        queue.removeAll { uuids.contains($0) }
        pendingDeletions.formUnion(removed)
        completeDeletion(uuids: Set(removed))
        recordQueueChanges(removed.count)
        return true
    }

    /**
     Обновляет количество попыток отправки сразу для нескольких событий.
     - Parameters:
       - events: События, для которых нужно увеличить счетчик попыток.
     - Returns: Максимальное обновленное количество попыток.
     */
    func updateAttempts(for events: [StoredEvent]) -> Int {
        var maxAttempts = 0
        var discardedUUIDs = Set<String>()
        for event in events {
            let nextAttempts = event.attempts == Int.max ? Int.max : event.attempts + 1
            if updateAttemptsAndReportDiscarded(uuid: event.uuid, newAttempts: nextAttempts) {
                discardedUUIDs.insert(event.uuid)
            }
            maxAttempts = max(maxAttempts, nextAttempts)
        }
        remove(uuids: discardedUUIDs)
        return maxAttempts
    }

    /**
     Обновляет количество попыток отправки события.
     - Parameters:
       - uuid: Уникальный идентификатор события.
       - newAttempts: Новое количество попыток отправки.
     */
    func updateAttempts(uuid: String, newAttempts: Int) {
        if updateAttemptsAndReportDiscarded(uuid: uuid, newAttempts: newAttempts) {
            remove(uuids: [uuid])
        }
    }

    /**
     Обновляет попытки и сообщает об удалении поврежденного события.
     */
    private func updateAttemptsAndReportDiscarded(uuid: String, newAttempts: Int) -> Bool {
        guard queue.contains(uuid) else { return false }
        let url = eventUrl(uuid: uuid)
        let event: StoredEvent?
        do {
            event = try readEvent(uuid: uuid)
        } catch {
            ClickstreamLogger.log("OfflineEventStore: failed to read event attempts: \(error)")
            return false
        }
        guard var stored = event else { return true }
        stored = StoredEvent(
            uuid: uuid,
            payloadData: stored.payloadData,
            attempts: newAttempts,
            sequence: stored.sequence
        )
        if let out = serialize(stored) {
            do {
                try out.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                ClickstreamLogger.log("OfflineEventStore: failed to update event attempts: \(error)")
            }
        }
        return false
    }

    /**
     Сериализует сохраненное событие в JSON.
     - Parameters:
       - event: Событие для сериализации.
     - Returns: Данные JSON или nil.
     */
    private func serialize(_ event: StoredEvent) -> Data? {
        var dict: [String: Any] = [
            "uuid": event.uuid,
            "attempts": event.attempts
        ]
        if let sequence = event.sequence {
            dict["sequence"] = sequence
        }
        guard let metadataData = try? JSONSerialization.data(withJSONObject: dict),
              metadataData.count >= 2 else { return nil }
        var data = Data(metadataData.dropLast())
        if data.count > 1 {
            data.append(contentsOf: ",".utf8)
        }
        data.append(contentsOf: "\"payload\":".utf8)
        data.append(event.payloadData)
        data.append(contentsOf: "}".utf8)
        return data
    }

    /**
     Преобразует JSON события в модель StoredEvent.
     - Parameters:
       - uuid: Уникальный идентификатор события.
       - json: JSON-словарь сохраненного события.
       - rawData: Исходные данные события.
     - Returns: Сохраненное событие или nil.
     */
    private func parseStoredEvent(uuid: String, json: [String: Any], rawData: Data) -> StoredEvent? {
        if json["payload"] is [String: Any] {
            var scanner = RawJSONScanner(data: rawData)
            guard let payloadData = scanner.payloadData() else { return nil }
            let attempts = (json["attempts"] as? Int) ?? 0
            let sequence = (json["sequence"] as? NSNumber)?.int64Value
            return StoredEvent(uuid: uuid, payloadData: payloadData, attempts: attempts, sequence: sequence)
        }
        let attempts = (json["attempts"] as? Int) ?? 0
        return StoredEvent(uuid: uuid, payloadData: rawData, attempts: attempts)
    }

    /**
     Читает и валидирует событие по UUID, удаляя некорректные записи вызывающим методом.
     - Parameters:
       - uuid: Идентификатор события.
     - Returns: Сохраненное событие или nil при ошибке чтения/декодирования.
     */
    private func readEvent(uuid: String) throws -> StoredEvent? {
        let data: Data
        do {
            data = try fileReader(eventUrl(uuid: uuid))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            do {
                data = try fileReader(pendingAdditionUrl(uuid: uuid))
                pendingAdditions.insert(uuid)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stored = parseStoredEvent(uuid: uuid, json: json, rawData: data) else {
            return nil
        }
        return stored
    }

    /**
     Пакетно записывает контрольную точку, ограничивая повторы после ошибок.
     */
    private func recordQueueChanges(_ count: Int) {
        guard count > 0 else { return }
        changesSinceLastCheckpoint += min(count, Self.checkpointBatchSize)
        guard changesSinceLastCheckpoint >= Self.checkpointBatchSize else { return }
        changesSinceLastCheckpoint = 0
        completeDeletion(uuids: pendingDeletions)
        do {
            try journal.checkpoint(OfflineQueueJournal.State(uuids: Array(queue), deletedUUIDs: pendingDeletions, nextSequence: nextSequence))
        } catch {
            ClickstreamLogger.log("OfflineEventStore: failed to write journal checkpoint: \(error)")
        }
    }

    /**
     Возвращает путь к каталогу файлов событий без файловых операций.
     - Parameters:
       - fileManager: Файловый менеджер для поиска Application Support.
     - Returns: URL каталога событий.
     */
    private static func makeEventsDirectory(fileManager: FileManager) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("com.clickstream.sdk/events", isDirectory: true)
    }

    /**
     Создает каталог событий и применяет защиту файлов и исключение из backup.
     */
    private static func prepareEventsDirectory(_ dir: URL, fileManager: FileManager) throws {
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: dir.path
        )
        var mutableDir = dir
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(resourceValues)
    }

    /**
     Повторяет физическую очистку, сохраняя неудачные удаления в состоянии журнала.
     */
    private func completeDeletion(uuids: Set<String>) {
        for uuid in uuids {
            do {
                var urls = [eventUrl(uuid: uuid)]
                if pendingAdditions.contains(uuid) { urls.append(pendingAdditionUrl(uuid: uuid)) }
                for url in urls {
                    do {
                        try fileManager.removeItem(at: url)
                    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                        continue
                    }
                }
                pendingAdditions.remove(uuid)
                pendingDeletions.remove(uuid)
            } catch {
                ClickstreamLogger.log("OfflineEventStore: failed to delete event file: \(error)")
            }
        }
    }

    /**
     Завершает публикацию подтвержденного события, сохраняя временный файл при ошибке.
     */
    private func publishPendingAddition(uuid: String) {
        do {
            let destination = eventUrl(uuid: uuid)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: pendingAdditionUrl(uuid: uuid))
            } else {
                try fileManager.moveItem(at: pendingAdditionUrl(uuid: uuid), to: destination)
            }
            pendingAdditions.remove(uuid)
        } catch {
            ClickstreamLogger.log("OfflineEventStore: failed to publish pending addition: \(error)")
        }
    }

    /**
     Восстанавливает только временные добавления нового протокола по подтвержденному журналу.
     */
    private func restorePendingAdditions() {
        pendingAdditions.removeAll()
        let queued = Set(queue)
        guard let files = fileManager.enumerator(
            at: eventsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants],
            errorHandler: { _, error in
                ClickstreamLogger.log("OfflineEventStore: failed to enumerate pending additions: \(error)")
                return true
            }
        ) else { return }
        for case let file as URL in files {
            guard file.lastPathComponent.hasPrefix(Self.additionFilePrefix), file.pathExtension == "pending" else { continue }
            let uuid = String(file.deletingPathExtension().lastPathComponent.dropFirst(Self.additionFilePrefix.count))
            guard UUID(uuidString: uuid) != nil else { continue }
            do {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                if queued.contains(uuid) {
                    pendingAdditions.insert(uuid)
                    publishPendingAddition(uuid: uuid)
                } else {
                    try fileManager.removeItem(at: file)
                }
            } catch {
                ClickstreamLogger.log("OfflineEventStore: failed to recover pending addition: \(error)")
            }
        }
    }

    /**
     Импортирует старый индекс и незавершенные операции; сканирует события только без пригодного индекса.
     */
    private static func restoreLegacyQueue(
        fileManager: FileManager,
        eventsDirectory: URL,
        maxEvents: Int,
        fileReader: (URL) throws -> Data
    ) throws -> OfflineQueueJournal.State {
        let indexData = try readOptionalFile(eventsDirectory.appendingPathComponent(indexFileName), fileReader: fileReader)
        let indexed = indexData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String] }
        let validIndex = indexed.flatMap { identifiers -> [String]? in
            Set(identifiers).count == identifiers.count && identifiers.allSatisfy(isSafeEventIdentifier) ? identifiers : nil
        }
        let files = try fileManager.contentsOfDirectory(
            at: eventsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]
        )
        var deletedUUIDs = Set<String>()
        for file in files where file.lastPathComponent.hasPrefix(deletionFilePrefix) && file.pathExtension == "pending" {
            let data = try fileReader(file)
            guard let identifiers = try? JSONSerialization.jsonObject(with: data) as? [String],
                  identifiers.allSatisfy(isSafeEventIdentifier) else { throw CocoaError(.fileReadCorruptFile) }
            deletedUUIDs.formUnion(identifiers)
        }
        var records: [EventFileRecord] = []
        var candidates: [String]
        if let validIndex {
            candidates = validIndex.filter { !deletedUUIDs.contains($0) }
        } else {
            for file in files where file.pathExtension == "json" && file.lastPathComponent != indexFileName {
                let uuid = file.deletingPathExtension().lastPathComponent
                guard isSafeEventIdentifier(uuid), !deletedUUIDs.contains(uuid) else { continue }
                let attributes = try file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard attributes.isRegularFile == true else { continue }
                let data = try fileReader(file)
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    deletedUUIDs.insert(uuid)
                    continue
                }
                records.append(EventFileRecord(
                    uuid: uuid,
                    sequence: (json["sequence"] as? NSNumber)?.int64Value,
                    modifiedAt: attributes.contentModificationDate ?? .distantPast
                ))
            }
            candidates = sortedRecords(records).map(\.uuid)
        }
        var pendingSequence: Int64?
        let pendingData = try readOptionalFile(eventsDirectory.appendingPathComponent("queue_pending"), fileReader: fileReader)
        if let pendingData,
           let pending = try? JSONSerialization.jsonObject(with: pendingData) as? [String: Any],
           let uuid = pending["eventIdentifier"] as? String,
           let discarded = pending["discardedEventIdentifiers"] as? [String],
           isSafeEventIdentifier(uuid), discarded.allSatisfy(isSafeEventIdentifier) {
            pendingSequence = (pending["sequence"] as? NSNumber)?.int64Value
            if !candidates.contains(uuid), !deletedUUIDs.contains(uuid),
               fileManager.fileExists(atPath: eventsDirectory.appendingPathComponent("\(uuid).json").path) {
                candidates.append(uuid)
            }
            if validIndex?.contains(uuid) == true {
                deletedUUIDs.formUnion(discarded.filter { !candidates.contains($0) })
            }
        }
        let retained = Array(candidates.suffix(max(0, maxEvents)))
        deletedUUIDs.formUnion(candidates.dropLast(retained.count))
        let sequenceData = try readOptionalFile(eventsDirectory.appendingPathComponent("queue_sequence"), fileReader: fileReader)
        let sequenceObject = sequenceData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let watermark = (sequenceObject?["nextSequence"] as? NSNumber)?.int64Value ?? 0
        var lastSequence = records.compactMap(\.sequence).max() ?? 0
        if watermark == 0, let tail = candidates.last {
            do {
                let data = try fileReader(eventsDirectory.appendingPathComponent("\(tail).json"))
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                lastSequence = max(lastSequence, (object?["sequence"] as? NSNumber)?.int64Value ?? 0)
            } catch {
                ClickstreamLogger.log("OfflineEventStore: legacy tail sequence is unavailable: \(error)")
            }
        }
        lastSequence = max(lastSequence, pendingSequence ?? 0)
        let followingSequence = lastSequence == Int64.max ? lastSequence : lastSequence + 1
        return OfflineQueueJournal.State(
            uuids: retained,
            deletedUUIDs: deletedUUIDs,
            nextSequence: max(initialSequence(), max(watermark, followingSequence))
        )
    }

    /**
     Отличает отсутствие служебного файла от временной ошибки его чтения.
     */
    private static func readOptionalFile(_ url: URL, fileReader: (URL) throws -> Data) throws -> Data? {
        do {
            return try fileReader(url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    /**
     Проверяет, что идентификатор события не может обратиться за пределы каталога очереди.
     - Parameter uuid: Проверяемый идентификатор.
     - Returns: Флаг безопасного имени файла.
     */
    private static func isSafeEventIdentifier(_ uuid: String) -> Bool {
        !uuid.isEmpty && uuid != "." && uuid != ".." && uuid != "queue_index" && !uuid.contains("/") && !uuid.contains("\\")
    }

    /**
     Сортирует восстановленные event-файлы по устойчивому FIFO-порядку.
     - Parameter records: Восстановленные записи событий.
     - Returns: Записи в порядке добавления в очередь.
     */
    private static func sortedRecords(_ records: [EventFileRecord]) -> [EventFileRecord] {
        records.sorted { lhs, rhs in
            switch (lhs.sequence, rhs.sequence) {
            case let (left?, right?) where left != right:
                return left < right
            case (_?, nil):
                return false
            case (nil, _?):
                return true
            default:
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt < rhs.modifiedAt }
                return lhs.uuid < rhs.uuid
            }
        }
    }

    /**
     Возвращает начальный порядковый номер на основе текущего времени.
     - Returns: Начальный порядковый номер события.
     */
    private static func initialSequence() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000_000)
    }
}

/**
 Извлекает исходный JSON payload из envelope без повторной сериализации значения.
 */
private struct RawJSONScanner {
    private let data: Data
    private let startIndex: Data.Index
    private var offset = 0

    /**
     Создает сканер для уже проверенных Foundation JSON-данных.
     - Parameter data: Исходные данные JSON envelope.
     */
    init(data: Data) {
        self.data = data
        self.startIndex = data.startIndex
    }

    /**
     Возвращает исходные байты последнего верхнеуровневого ключа payload.
     - Returns: JSON-данные payload или nil, если envelope не содержит такой ключ.
     */
    mutating func payloadData() -> Data? {
        skipWhitespace()
        guard consume(123) else { return nil }
        skipWhitespace()
        if consume(125) { return nil }

        var payloadRange: Range<Int>?
        while offset < data.count {
            guard let keyRange = scanString(),
                  let keyData = try? JSONSerialization.jsonObject(
                    with: data.subdata(in: index(keyRange.lowerBound)..<index(keyRange.upperBound)),
                    options: [.fragmentsAllowed]
                  ) as? String else { return nil }
            skipWhitespace()
            guard consume(58) else { return nil }
            skipWhitespace()
            guard let valueRange = scanValue() else { return nil }
            if keyData == "payload" { payloadRange = valueRange }
            skipWhitespace()
            if consume(125) { break }
            guard consume(44) else { return nil }
            skipWhitespace()
        }

        guard let payloadRange else { return nil }
        return data.subdata(in: index(payloadRange.lowerBound)..<index(payloadRange.upperBound))
    }

    /**
     Считывает одну строку JSON и возвращает ее диапазон вместе с кавычками.
     - Returns: Диапазон строки или nil при некорректном вводе.
     */
    private mutating func scanString() -> Range<Int>? {
        guard offset < data.count, byte(at: offset) == 34 else { return nil }
        let start = offset
        offset += 1
        while offset < data.count {
            let byte = byte(at: offset)
            offset += 1
            if byte == 34 { return start..<offset }
            if byte == 92 {
                guard offset < data.count else { return nil }
                offset += 1
            }
        }
        return nil
    }

    /**
     Считывает значение JSON любого типа и возвращает диапазон исходных байтов.
     - Returns: Диапазон значения или nil при некорректном вводе.
     */
    private mutating func scanValue() -> Range<Int>? {
        guard offset < data.count else { return nil }
        let start = offset
        switch byte(at: offset) {
        case 34:
            return scanString()
        case 123, 91:
            var depth = 0
            var inString = false
            var isEscaped = false
            while offset < data.count {
                let current = byte(at: offset)
                offset += 1
                if inString {
                    if isEscaped {
                        isEscaped = false
                    } else if current == 92 {
                        isEscaped = true
                    } else if current == 34 {
                        inString = false
                    }
                } else if current == 34 {
                    inString = true
                } else if current == 123 || current == 91 {
                    depth += 1
                } else if current == 125 || current == 93 {
                    depth -= 1
                    if depth == 0 { return start..<offset }
                }
            }
            return nil
        default:
            while offset < data.count,
                  !isWhitespace(byte(at: offset)),
                  byte(at: offset) != 44,
                  byte(at: offset) != 93,
                  byte(at: offset) != 125 {
                offset += 1
            }
            return offset > start ? start..<offset : nil
        }
    }

    /**
     Пропускает разрешенные JSON-пробелы между токенами.
     */
    private mutating func skipWhitespace() {
        while offset < data.count, isWhitespace(byte(at: offset)) {
            offset += 1
        }
    }

    /**
     Потребляет ожидаемый байт в текущей позиции.
     - Parameter byte: Ожидаемый байт.
     - Returns: Флаг совпадения и продвижения позиции.
     */
    private mutating func consume(_ byte: UInt8) -> Bool {
        guard offset < data.count, self.byte(at: offset) == byte else { return false }
        offset += 1
        return true
    }

    /**
     Возвращает байт по смещению от начала JSON-документа.
     - Parameter offset: Смещение байта.
     - Returns: Байтовое значение.
     */
    private func byte(at offset: Int) -> UInt8 {
        data[index(offset)]
    }

    /**
     Преобразует смещение в индекс исходных данных.
     - Parameter offset: Смещение от начала JSON-документа.
     - Returns: Индекс Data.
     */
    private func index(_ offset: Int) -> Data.Index {
        data.index(startIndex, offsetBy: offset)
    }

    /**
     Проверяет, является ли байт допустимым пробелом JSON.
     - Parameter byte: Проверяемый байт.
     - Returns: Флаг JSON-пробела.
     */
    private func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }
}
