@preconcurrency import Dispatch
import Foundation

/**
 Управляет хранением данных сессии в UserDefaults.
 */
internal final class SessionStorage {

    private static let sessionIdKey = "kz.clickstream.sdk.sessionId"
    private static let lastActiveTimeKey = "kz.clickstream.sdk.lastActiveTime"
    private static let lastBackgroundTimeKey = "kz.clickstream.sdk.lastBackgroundTime"
    private static let pendingAppCloseKey = "kz.clickstream.sdk.pendingAppClose"
    private static let didStartSessionKey = "kz.clickstream.sdk.didStartSession"

    private let queue = DispatchQueue(label: "com.clickstream.sdk.sessionstorage", qos: .utility)
    private let defaults: UserDefaults

    /**
     Создает хранилище сессии с заданным экземпляром UserDefaults.
     - Parameters:
       - defaults: Хранилище пользовательских настроек.
     */
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /**
     Сохраняет идентификатор сессии и время последней активности.
     - Parameters:
       - sessionId: Идентификатор текущей сессии.
       - lastActiveTime: Время последней активности.
     */
    func saveSession(sessionId: String, lastActiveTime: TimeInterval) {
        queue.async { [defaults] in
            defaults.set(sessionId, forKey: Self.sessionIdKey)
            defaults.set(lastActiveTime, forKey: Self.lastActiveTimeKey)
            defaults.set(true, forKey: Self.didStartSessionKey)
        }
    }

    /**
     Возвращает текущий идентификатор сессии.
     - Returns: Идентификатор сессии или nil.
     */
    func getSessionId() -> String? {
        queue.sync { defaults.string(forKey: Self.sessionIdKey) }
    }

    /**
     Возвращает время последней активности сессии.
     - Returns: Время последней активности.
     */
    func getLastActiveTime() -> TimeInterval {
        queue.sync { defaults.double(forKey: Self.lastActiveTimeKey) }
    }

    /**
     Проверяет, была ли начата сессия.
     - Returns: Флаг наличия начатой сессии.
     */
    func didStartSession() -> Bool {
        queue.sync { defaults.bool(forKey: Self.didStartSessionKey) }
    }

    /**
     Сохраняет время последнего перехода приложения в background.
     - Parameters:
       - timeMs: Время перехода в background в миллисекундах.
     */
    func saveLastBackgroundTime(_ timeMs: TimeInterval) {
        queue.async { [defaults] in defaults.set(timeMs, forKey: Self.lastBackgroundTimeKey) }
    }

    /**
     Возвращает время последнего перехода приложения в background.
     - Returns: Время последнего перехода в background в миллисекундах или nil.
     */
    func getLastBackgroundTime() -> TimeInterval? {
        queue.sync {
            let value = defaults.object(forKey: Self.lastBackgroundTimeKey) as? NSNumber
            return value?.doubleValue
        }
    }

    /**
     Очищает время последнего перехода приложения в background.
     */
    func clearLastBackgroundTime() {
        queue.async { [defaults] in defaults.removeObject(forKey: Self.lastBackgroundTimeKey) }
    }

    /**
     Сохраняет признак ожидающего события app_close.
     - Parameters:
       - pending: Флаг ожидающего события app_close.
     */
    func setPendingAppClose(_ pending: Bool) {
        queue.async { [defaults] in defaults.set(pending, forKey: Self.pendingAppCloseKey) }
    }

    /**
     Проверяет наличие ожидающего события app_close.
     - Returns: Флаг ожидающего события app_close.
     */
    func isPendingAppClose() -> Bool {
        queue.sync { defaults.bool(forKey: Self.pendingAppCloseKey) }
    }

    /**
     Очищает признак ожидающего события app_close.
     */
    func clearPendingAppClose() {
        queue.async { [defaults] in defaults.removeObject(forKey: Self.pendingAppCloseKey) }
    }

    /**
     Очищает все сохраненные данные сессии.
     */
    func clear() {
        queue.async { [defaults] in
            defaults.removeObject(forKey: Self.sessionIdKey)
            defaults.removeObject(forKey: Self.lastActiveTimeKey)
            defaults.removeObject(forKey: Self.lastBackgroundTimeKey)
            defaults.removeObject(forKey: Self.pendingAppCloseKey)
            defaults.removeObject(forKey: Self.didStartSessionKey)
        }
    }

    /**
     Вызывает обработчик после завершения ранее поставленных операций хранения.
     - Parameters:
       - completion: Обработчик завершения, вызываемый вне очереди хранилища.
     */
    func flush(completion: @escaping @Sendable () -> Void) {
        queue.async {
            DispatchQueue.global(qos: .utility).async(execute: completion)
        }
    }
}
