import XCTest
@testable import ClickstreamSDK

private final class ManualSessionClock {
    private let lock = NSLock()
    private var elapsedMilliseconds: UInt64 = 0
    private var scheduledWork: [(queue: DispatchQueue, deadline: DispatchTime, workItem: DispatchWorkItem)] = []

    var pendingWorkCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduledWork.filter { !$0.workItem.isCancelled }.count
    }

    var currentDate: Date {
        lock.lock()
        defer { lock.unlock() }
        return Date(timeIntervalSince1970: 1000 + Double(elapsedMilliseconds) / 1000)
    }

    var uptime: DispatchTime {
        lock.lock()
        defer { lock.unlock() }
        return DispatchTime(uptimeNanoseconds: 1_000_000_000 + elapsedMilliseconds * 1_000_000)
    }

    /**
     Сохраняет отложенную работу до явного продвижения тестового времени.
     */
    func schedule(on queue: DispatchQueue, at deadline: DispatchTime, execute workItem: DispatchWorkItem) {
        lock.lock()
        defer { lock.unlock() }
        scheduledWork.append((queue, deadline, workItem))
    }

    /**
     Продвигает оба источника времени и выполняет наступившие задачи на очереди менеджера.
     */
    func advance(by milliseconds: UInt64) {
        lock.lock()
        elapsedMilliseconds += milliseconds
        let now = 1_000_000_000 + elapsedMilliseconds * 1_000_000
        let dueWork = scheduledWork.filter { $0.deadline.uptimeNanoseconds <= now }
            .sorted { $0.deadline.uptimeNanoseconds < $1.deadline.uptimeNanoseconds }
        scheduledWork.removeAll { $0.deadline.uptimeNanoseconds <= now }
        lock.unlock()

        for work in dueWork where !work.workItem.isCancelled {
            work.queue.sync(execute: work.workItem)
        }
    }
}

private final class SpyUserDefaults: UserDefaults {
    private let lock = NSLock()
    private var writeCount = 0
    private var mainThreadWriteDetected = false

    /**
     Считает записи идентификатора сессии и отмечает запись с главного потока.
     */
    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == "kz.clickstream.sdk.sessionId", value != nil {
            lock.lock()
            writeCount += 1
            mainThreadWriteDetected = mainThreadWriteDetected || Thread.isMainThread
            lock.unlock()
        }
        super.set(value, forKey: defaultName)
    }

    var sessionIdWriteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writeCount
    }

    var didWriteSessionIdOnMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mainThreadWriteDetected
    }
}

/**
 Проверяет управление жизненным циклом пользовательской сессии.
 */
final class SessionManagerTests: XCTestCase {
    private var storage: SessionStorage!
    private var defaults: SpyUserDefaults!
    private var sentEvents: [(String, [String: Any])]!
    private var clock: ManualSessionClock!

    /**
     Подготавливает чистое хранилище и список событий перед каждым тестом.
     */
    override func setUp() {
        super.setUp()
        defaults = SpyUserDefaults(suiteName: "SessionManagerTests-\(UUID().uuidString)")!
        storage = SessionStorage(defaults: defaults)
        storage.clear()
        sentEvents = []
        clock = ManualSessionClock()
    }

    /**
     Очищает тестовые данные после завершения поставленных записей.
     */
    override func tearDown() {
        storage.clear()
        _ = storage.getSessionId()
        storage = nil
        defaults = nil
        sentEvents = nil
        clock = nil
        super.tearDown()
    }

    /**
     Создает SessionManager с тестовыми обработчиками событий.
     - Parameters:
       - timeoutMs: Таймаут сессии в миллисекундах.
       - persistenceInterval: Минимальный интервал между сохранениями активности.
     - Returns: Экземпляр SessionManager для теста.
     */
    private func makeManager(timeoutMs: TimeInterval = 60_000, persistenceInterval: TimeInterval = 30) -> SessionManager {
        let clock = self.clock!
        return SessionManager(
            sessionTimeoutMs: timeoutMs,
            storage: storage,
            persistenceInterval: persistenceInterval,
            dateProvider: { clock.currentDate },
            uptimeProvider: { clock.uptime },
            persistenceScheduler: { queue, deadline, workItem in
                clock.schedule(on: queue, at: deadline, execute: workItem)
            },
            eventSender: { name, payload in self.sentEvents.append((name, payload)) },
            criticalEventSender: { name, payload, completion in
                self.sentEvents.append((name, payload))
                completion(true)
            }
        )
    }

    /**
     Проверяет отправку session_start при создании сессии.
     */
    func test_ensureSession_sendsSessionStart() {
        let manager = makeManager()
        manager.ensureSession()
        XCTAssertEqual(sentEvents.count, 1)
        XCTAssertEqual(sentEvents[0].0, "session_start")
        XCTAssertNotNil(sentEvents[0].1["sessionId"])
    }

    /**
     Проверяет возврат sessionId после создания сессии.
     */
    func test_getSessionId_returnsIdAfterEnsureSession() {
        let manager = makeManager()
        manager.ensureSession()
        let sessionId = manager.getSessionId()
        XCTAssertNotNil(sessionId)
        XCTAssertEqual(sessionId, sentEvents[0].1["sessionId"] as? String)
    }

    /**
     Проверяет очистку сохраненной сессии без отправки событий.
     */
    func test_recoverSessionIfNeeded_clearsStoredSessionWithoutSendingEvents() {
        storage.saveSession(sessionId: "orphan-session", lastActiveTime: Date().timeIntervalSince1970 * 1000)
        let manager = makeManager()
        manager.recoverSessionIfNeeded()
        XCTAssertTrue(sentEvents.isEmpty)
        XCTAssertNil(storage.getSessionId())
        XCTAssertFalse(storage.didStartSession())
    }

    /**
     Проверяет отсутствие восстановления без признака начатой сессии.
     */
    func test_recoverSessionIfNeeded_doesNothingWhenSessionWasNotStartedFlagMissing() {
        defaults.set("orphan-session", forKey: "kz.clickstream.sdk.sessionId")
        let manager = makeManager()
        manager.recoverSessionIfNeeded()
        XCTAssertTrue(sentEvents.isEmpty)
    }

    /**
     Проверяет отсутствие восстановления при пустом хранилище.
     */
    func test_recoverSessionIfNeeded_doesNothingWhenNoStoredSession() {
        let manager = makeManager()
        manager.recoverSessionIfNeeded()
        XCTAssertTrue(sentEvents.isEmpty)
    }

    /**
     Проверяет смену сессии после истечения таймаута без background.
     */
    func test_ensureSession_afterTimeoutWithoutBackground_rotatesSession() {
        let manager = makeManager(timeoutMs: 5)
        manager.ensureSession()
        XCTAssertEqual(sentEvents.count, 1)
        let firstSessionId = sentEvents[0].1["sessionId"] as? String
        clock.advance(by: 20)
        manager.ensureSession()
        XCTAssertEqual(sentEvents.count, 2)
        XCTAssertEqual(sentEvents[1].0, "session_start")
        let secondSessionId = manager.getSessionId()
        XCTAssertNotEqual(firstSessionId, secondSessionId)
        XCTAssertEqual(secondSessionId, sentEvents[1].1["sessionId"] as? String)
    }

    /**
     Проверяет отсутствие session_end при возврате из background до таймаута.
     */
    func test_onBackground_thenTimeout_thenForeground_doesNotSendSessionEnd() {
        let manager = makeManager(timeoutMs: 500)
        manager.ensureSession()
        let sessionIdBefore = manager.getSessionId()
        manager.onBackground()
        clock.advance(by: 60)
        manager.onForeground()
        XCTAssertFalse(sentEvents.contains { $0.0 == "session_end" })
        XCTAssertEqual(manager.getSessionId(), sessionIdBefore)
        XCTAssertEqual(sentEvents.filter { $0.0 == "session_start" }.count, 1)
    }

    /**
     Проверяет немедленную отправку session_end при завершении приложения.
     */
    func test_onTerminate_sendsSessionEndImmediately() {
        let manager = makeManager(timeoutMs: 60_000)
        manager.ensureSession()
        let sessionId = manager.getSessionId()
        XCTAssertNotNil(sessionId)

        manager.onTerminate()

        XCTAssertEqual(sentEvents.count, 2)
        XCTAssertEqual(sentEvents[1].0, "session_end")
        XCTAssertEqual(sentEvents[1].1["sessionId"] as? String, sessionId)
        XCTAssertNil(manager.getSessionId())
    }

    /**
     Проверяет однократное сохранение новой сессии и отсутствие записи на каждом событии.
     */
    func test_ensureSession_persistsNewSessionOnceAndKeepsActivityInMemory() {
        let manager = makeManager(timeoutMs: 60_000, persistenceInterval: 60)
        manager.ensureSession()
        for _ in 0..<20 { manager.ensureSession() }
        _ = storage.getSessionId()

        XCTAssertEqual(defaults.sessionIdWriteCount, 1)
        XCTAssertFalse(defaults.didWriteSessionIdOnMainThread)
        XCTAssertEqual(sentEvents.filter { $0.0 == "session_start" }.count, 1)
    }

    /**
     Проверяет продление сессии по времени активности в памяти.
     */
    func test_ensureSession_refreshesRamActivityForTimeout() {
        let manager = makeManager(timeoutMs: 200, persistenceInterval: 60)
        manager.ensureSession()
        let initialSessionId = manager.getSessionId()
        let initialActivity = storage.getLastActiveTime()
        clock.advance(by: 120)
        manager.ensureSession()
        clock.advance(by: 120)
        manager.ensureSession()

        XCTAssertEqual(manager.getSessionId(), initialSessionId)
        XCTAssertEqual(sentEvents.filter { $0.0 == "session_start" }.count, 1)
        XCTAssertEqual(storage.getLastActiveTime(), initialActivity)
        XCTAssertEqual(defaults.sessionIdWriteCount, 1)
    }

    /**
     Проверяет сохранение последней активности по исходному дедлайну контрольной записи.
     */
    func test_periodicPersistence_savesLatestActivityWithoutDebouncingDeadline() {
        let manager = makeManager(timeoutMs: 60_000, persistenceInterval: 0.25)
        manager.ensureSession()
        let initialTime = storage.getLastActiveTime()
        clock.advance(by: 100)
        manager.ensureSession()
        clock.advance(by: 100)
        let latestActivity = clock.currentDate.timeIntervalSince1970 * 1000
        manager.ensureSession()
        clock.advance(by: 49)

        XCTAssertEqual(storage.getLastActiveTime(), initialTime)
        XCTAssertEqual(defaults.sessionIdWriteCount, 1)

        clock.advance(by: 1)
        let persisted = expectation(description: "periodic persistence")
        manager.flushPersistence { persisted.fulfill() }
        wait(for: [persisted], timeout: 2)

        XCTAssertGreaterThan(storage.getLastActiveTime(), initialTime)
        XCTAssertEqual(storage.getLastActiveTime(), latestActivity)
        XCTAssertEqual(defaults.sessionIdWriteCount, 2)
        clock.advance(by: 1000)
        XCTAssertEqual(storage.getSessionId(), manager.getSessionId())
        XCTAssertEqual(defaults.sessionIdWriteCount, 2)
    }

    /**
     Проверяет асинхронное сохранение настоящим планировщиком без жёсткого момента проверки.
     */
    func test_periodicPersistence_withDefaultScheduler_savesOffMainThread() {
        let manager = SessionManager(
            sessionTimeoutMs: 60_000,
            storage: storage,
            persistenceInterval: 0.01,
            eventSender: { _, _ in },
            criticalEventSender: { _, _, completion in completion(true) }
        )
        let defaults = self.defaults!
        let persisted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in defaults.sessionIdWriteCount == 2 },
            object: nil
        )
        manager.ensureSession()
        manager.ensureSession()

        wait(for: [persisted], timeout: 5)

        XCTAssertEqual(storage.getSessionId(), manager.getSessionId())
        XCTAssertFalse(defaults.didWriteSessionIdOnMainThread)
    }

    /**
     Проверяет отмену контрольной записи и сохранение сессии при переходе в background.
     */
    func test_onBackground_cancelsPendingPersistenceAndSavesSnapshot() {
        let manager = makeManager(timeoutMs: 60_000, persistenceInterval: 0.2)
        manager.ensureSession()
        clock.advance(by: 10)
        manager.ensureSession()
        XCTAssertEqual(clock.pendingWorkCount, 1)
        clock.advance(by: 10)
        manager.onBackground()
        XCTAssertEqual(clock.pendingWorkCount, 0)
        clock.advance(by: 10)
        manager.ensureSession()
        XCTAssertEqual(clock.pendingWorkCount, 0)
        clock.advance(by: 250)
        _ = storage.getSessionId()

        XCTAssertEqual(defaults.sessionIdWriteCount, 2)
        XCTAssertTrue(storage.isPendingAppClose())
        XCTAssertEqual(storage.getLastActiveTime(), storage.getLastBackgroundTime())
        XCTAssertEqual(storage.getSessionId(), manager.getSessionId())
    }

    /**
     Проверяет завершение обработчика terminate после очистки сохраненной сессии.
     */
    func test_onTerminate_completionRunsAfterStorageClear() {
        let manager = makeManager(timeoutMs: 60_000, persistenceInterval: 0.2)
        manager.ensureSession()
        clock.advance(by: 10)
        manager.ensureSession()
        let completion = expectation(description: "termination persistence")

        manager.onTerminate { _ in
            XCTAssertNil(self.defaults.string(forKey: "kz.clickstream.sdk.sessionId"))
            XCTAssertFalse(self.defaults.bool(forKey: "kz.clickstream.sdk.didStartSession"))
            completion.fulfill()
        }

        XCTAssertEqual(clock.pendingWorkCount, 0)
        wait(for: [completion], timeout: 2)
        clock.advance(by: 250)
        XCTAssertNil(storage.getSessionId())
        XCTAssertNil(manager.getSessionId())
        XCTAssertEqual(defaults.sessionIdWriteCount, 1)
    }
}
