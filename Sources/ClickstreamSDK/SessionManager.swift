@preconcurrency import Dispatch
import Foundation

/**
 Управляет жизненным циклом пользовательской сессии.
 */
internal final class SessionManager {

    private let queue = DispatchQueue(label: "com.clickstream.sdk.session", qos: .utility)

    /**
     Таймаут пользовательской сессии в миллисекундах.
     */
    private let sessionTimeoutMs: TimeInterval

    /**
     Хранилище состояния пользовательской сессии.
     */
    private let storage: SessionStorage

    /**
     Замыкание для отправки обычных событий сессии.
     */
    private let eventSender: (String, [String: Any]) -> Void

    /**
     Замыкание для отправки критических событий сессии.
     */
    private let criticalEventSender: (String, [String: Any], @escaping @Sendable (Bool) -> Void) -> Void

    /**
     Минимальный интервал между сохранениями активности.
     */
    private let persistenceInterval: TimeInterval

    private let dateProvider: () -> Date
    private let uptimeProvider: () -> DispatchTime
    private let persistenceScheduler: (DispatchQueue, DispatchTime, DispatchWorkItem) -> Void

    /**
     Текущий идентификатор активной сессии.
     */
    private var sessionId: String?

    /**
     Время последней активности пользователя.
     */
    private var lastActiveTime: TimeInterval = 0

    /**
     Время последнего перехода приложения в background.
     */
    private var lastBackgroundTime: TimeInterval?

    /**
     Показывает, находится ли приложение в background.
     */
    private var isInBackground = false

    /**
     Момент последнего сохранения сессии.
     */
    private var lastPersistenceTime: DispatchTime

    /**
     Отложенное контрольное сохранение активности.
     */
    private var persistenceWorkItem: DispatchWorkItem?

    /**
     Создает менеджер пользовательской сессии.
     - Parameters:
       - sessionTimeoutMs: Таймаут сессии в миллисекундах.
       - storage: Хранилище состояния пользовательской сессии.
       - persistenceInterval: Минимальный интервал между сохранениями активности.
       - dateProvider: Источник времени активности сессии.
       - uptimeProvider: Источник монотонного времени для ограничения частоты записей.
       - persistenceScheduler: Планировщик сохранения на очереди состояния сессии.
       - eventSender: Замыкание для отправки обычных событий сессии.
       - criticalEventSender: Замыкание для отправки критических событий сессии.
     */
    init(
        sessionTimeoutMs: TimeInterval,
        storage: SessionStorage,
        persistenceInterval: TimeInterval = 30,
        dateProvider: @escaping () -> Date = { Date() },
        uptimeProvider: @escaping () -> DispatchTime = { .now() },
        persistenceScheduler: @escaping (DispatchQueue, DispatchTime, DispatchWorkItem) -> Void = { queue, deadline, workItem in
            queue.asyncAfter(deadline: deadline, execute: workItem)
        },
        eventSender: @escaping (String, [String: Any]) -> Void,
        criticalEventSender: @escaping (String, [String: Any], @escaping @Sendable (Bool) -> Void) -> Void
    ) {
        self.sessionTimeoutMs = sessionTimeoutMs
        self.storage = storage
        self.persistenceInterval = persistenceInterval
        self.dateProvider = dateProvider
        self.uptimeProvider = uptimeProvider
        self.persistenceScheduler = persistenceScheduler
        self.lastPersistenceTime = uptimeProvider()
        self.eventSender = eventSender
        self.criticalEventSender = criticalEventSender
    }

    /**
     Гарантирует наличие активной пользовательской сессии.
     */
    func ensureSession() {
        let sessionStarted: String? = queue.sync {
            let now = dateProvider().timeIntervalSince1970 * 1000
            let isNewSession = sessionId == nil || now - lastActiveTime > sessionTimeoutMs
            if isNewSession {
                let newSessionId = UUID().uuidString
                sessionId = newSessionId
                lastActiveTime = now
                cancelPersistenceWorkItem()
                saveSessionSnapshot(sessionId: newSessionId, lastActiveTime: now)
                return newSessionId
            }

            lastActiveTime = now
            if !isInBackground {
                schedulePersistenceIfNeeded()
            }
            return nil
        }

        if let sessionStarted {
            eventSender("session_start", ["sessionId": sessionStarted])
        }
    }

    /**
     Обрабатывает переход приложения в foreground.
     */
    func onForeground() {
        queue.sync {
            isInBackground = false
            let now = dateProvider().timeIntervalSince1970 * 1000
            let backgroundTime = lastBackgroundTime ?? storage.getLastBackgroundTime()
            guard let backgroundTime else { return }
            guard sessionId != nil else {
                lastBackgroundTime = nil
                storage.clearLastBackgroundTime()
                return
            }

            if now - backgroundTime >= sessionTimeoutMs {
                sessionId = nil
                lastActiveTime = 0
                cancelPersistenceWorkItem()
                storage.clear()
            }
            lastBackgroundTime = nil
            storage.clearLastBackgroundTime()
        }
        ensureSession()
    }

    /**
     Обрабатывает переход приложения в background.
     */
    func onBackground() {
        queue.sync {
            isInBackground = true
            cancelPersistenceWorkItem()
            let now = dateProvider().timeIntervalSince1970 * 1000
            lastActiveTime = now
            lastBackgroundTime = now
            storage.saveLastBackgroundTime(now)
            storage.setPendingAppClose(true)
            if let sessionId {
                saveSessionSnapshot(sessionId: sessionId, lastActiveTime: now)
            }
        }
    }

    /**
     Дожидается завершения операций хранения, поставленных ранее.
     - Parameters:
       - completion: Обработчик завершения операций хранения.
     */
    func flushPersistence(completion: @escaping @Sendable () -> Void) {
        storage.flush(completion: completion)
    }

    /**
     Возвращает дату последнего перехода приложения в background.
     - Returns: Дата последнего перехода в background или nil.
     */
    func getLastBackgroundEventDate() -> String? {
        let ms: TimeInterval? = queue.sync {
            lastBackgroundTime ?? storage.getLastBackgroundTime()
        }
        guard let ms else { return nil }
        return TimeUtils.formatWithOffset(date: Date(timeIntervalSince1970: ms / 1000))
    }

    /**
     Восстанавливает дату незавершенного события app_close при необходимости.
     - Returns: Дата события app_close или nil.
     */
    func recoverPendingAppCloseEventDateIfNeeded() -> String? {
        queue.sync {
            guard storage.isPendingAppClose() else { return nil }
            guard let ms = storage.getLastBackgroundTime() else { return nil }
            storage.clearPendingAppClose()
            return TimeUtils.formatWithOffset(date: Date(timeIntervalSince1970: ms / 1000))
        }
    }

    /**
     Очищает признак ожидающего события app_close.
     */
    func clearPendingAppClose() {
        queue.sync { storage.clearPendingAppClose() }
    }

    /**
     Завершает текущую сессию при закрытии приложения.
     - Parameters:
       - completion: Замыкание с результатом отправки события завершения сессии.
     */
    func onTerminate(completion: (@Sendable (Bool) -> Void)? = nil) {
        let sessionToEnd: String? = queue.sync {
            let currentSession = sessionId
            sessionId = nil
            lastActiveTime = 0
            lastBackgroundTime = nil
            isInBackground = true
            cancelPersistenceWorkItem()
            storage.clearLastBackgroundTime()
            storage.clearPendingAppClose()
            storage.clear()
            return currentSession
        }

        guard let sessionToEnd else {
            storage.flush { completion?(true) }
            return
        }

        criticalEventSender("session_end", ["sessionId": sessionToEnd]) { [storage] success in
            storage.flush { completion?(success) }
        }
    }

    /**
     Возвращает текущий идентификатор сессии.
     - Returns: Текущий sessionId или nil.
     */
    func getSessionId() -> String? {
        queue.sync { sessionId }
    }

    /**
     Восстанавливает незавершенную сессию из хранилища при необходимости.
     */
    func recoverSessionIfNeeded() {
        guard storage.didStartSession(), storage.getSessionId() != nil else { return }
        storage.clear()
    }

    /**
     Сохраняет снимок сессии и обновляет время последней записи.
     - Parameters:
       - sessionId: Идентификатор текущей сессии.
       - lastActiveTime: Время последней активности.
     */
    private func saveSessionSnapshot(sessionId: String, lastActiveTime: TimeInterval) {
        storage.saveSession(sessionId: sessionId, lastActiveTime: lastActiveTime)
        lastPersistenceTime = uptimeProvider()
    }

    /**
     Планирует контрольное сохранение от времени последней записи.
     */
    private func schedulePersistenceIfNeeded() {
        guard sessionId != nil, !isInBackground, persistenceWorkItem == nil else { return }
        let now = uptimeProvider()
        let elapsed = Double(now.uptimeNanoseconds - lastPersistenceTime.uptimeNanoseconds) / 1_000_000_000
        let delay = max(0, persistenceInterval - elapsed)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.persistenceWorkItem = nil
            guard !self.isInBackground, let sessionId = self.sessionId else { return }
            self.saveSessionSnapshot(sessionId: sessionId, lastActiveTime: self.lastActiveTime)
        }
        persistenceWorkItem = workItem
        persistenceScheduler(queue, now + delay, workItem)
    }

    /**
     Отменяет отложенное контрольное сохранение активности.
     */
    private func cancelPersistenceWorkItem() {
        persistenceWorkItem?.cancel()
        persistenceWorkItem = nil
    }
}
