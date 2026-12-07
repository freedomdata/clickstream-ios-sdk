import XCTest
@testable import ClickstreamSDK

/**
 Проверяет сохранение данных сессии в UserDefaults.
 */
final class SessionStorageTests: XCTestCase {
    private var storage: SessionStorage!
    private var defaults: UserDefaults!

    /**
     Подготавливает чистое хранилище сессии перед каждым тестом.
     */
    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "SessionStorageTests-\(UUID().uuidString)")!
        storage = SessionStorage(defaults: defaults)
        storage.clear()
    }

    /**
     Очищает тестовые данные после завершения поставленных записей.
     */
    override func tearDown() {
        storage.clear()
        _ = storage.getSessionId()
        storage = nil
        defaults = nil
        super.tearDown()
    }

    /**
     Проверяет сохранение и получение идентификатора сессии.
     */
    func test_saveAndGetSessionId() {
        storage.saveSession(sessionId: "sid-123", lastActiveTime: 100)
        XCTAssertEqual(storage.getSessionId(), "sid-123")
    }

    /**
     Проверяет получение времени последней активности.
     */
    func test_getLastActiveTime() {
        storage.saveSession(sessionId: "sid", lastActiveTime: 999.5)
        XCTAssertEqual(storage.getLastActiveTime(), 999.5)
    }

    /**
     Проверяет удаление сохраненной сессии.
     */
    func test_clear_removesSession() {
        storage.saveSession(sessionId: "sid", lastActiveTime: 100)
        storage.clear()
        XCTAssertNil(storage.getSessionId())
        XCTAssertEqual(storage.getLastActiveTime(), 0)
    }

    /**
     Проверяет сохранение операций в порядке их постановки в очередь.
     */
    func test_saveClearSave_preservesFIFOOrder() {
        storage.saveSession(sessionId: "first", lastActiveTime: 1)
        storage.clear()
        storage.saveSession(sessionId: "last", lastActiveTime: 3)

        XCTAssertEqual(storage.getSessionId(), "last")
        XCTAssertEqual(storage.getLastActiveTime(), 3)
    }

    /**
     Проверяет вызов обработчика после завершения предшествующих записей.
     */
    func test_flush_waitsForPriorWrites() {
        let completion = expectation(description: "storage flush")
        storage.saveSession(sessionId: "flushed", lastActiveTime: 1)

        storage.flush {
            XCTAssertEqual(self.defaults.string(forKey: "kz.clickstream.sdk.sessionId"), "flushed")
            completion.fulfill()
        }

        wait(for: [completion], timeout: 2)
        XCTAssertEqual(storage.getSessionId(), "flushed")
    }
}
