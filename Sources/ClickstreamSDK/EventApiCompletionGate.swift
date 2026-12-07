import Foundation

/**
 Ограничивает выполнение completion сетевого запроса события одним вызовом.
 */
internal final class EventApiCompletionGate: Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var claimed = false
    private nonisolated(unsafe) var timeoutTimer: DispatchSourceTimer?

    /**
     Проверяет и фиксирует первый вызов completion.
     - Returns: Флаг успешной фиксации первого вызова.
     */
    func claim() -> Bool {
        lock.lock()
        guard !claimed else {
            lock.unlock()
            return false
        }
        claimed = true
        let timer = timeoutTimer
        timeoutTimer = nil
        lock.unlock()
        timer?.cancel()
        return true
    }

    /**
     Планирует timeout и вызывает callback только если он первым завершит запрос.
     - Parameters:
       - interval: Интервал до срабатывания timeout.
       - completion: Callback для завершения по timeout.
     */
    func scheduleTimeout(after interval: TimeInterval, completion: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !claimed else {
            lock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.claim() else { return }
            completion()
        }
        timeoutTimer = timer
        timer.activate()
        lock.unlock()
    }
}
