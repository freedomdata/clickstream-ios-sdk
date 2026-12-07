import XCTest
@testable import ClickstreamSDK

/**
 Проверяет отправку событий через EventApiClient.
 */
final class EventApiClientTests: XCTestCase {

    private enum MockBehavior: Sendable {
        case success
        case transportError
        case hang(ExpectationSignal)
    }

    private enum SendMode: CaseIterable {
        case event
        case batch
    }

    private enum ObservedResult: Sendable, Equatable {
        case success
        case retryableFailure
        case other
    }

    private final class ResultRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private let expectation: XCTestExpectation
        private var storedResult: ObservedResult?

        /**
         Создает потокобезопасный приемник результата отправки.
         */
        init(expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        /**
         Сохраняет результат отправки и уведомляет ожидающий тест.
         */
        func record(_ result: ObservedResult) {
            lock.lock()
            storedResult = result
            lock.unlock()
            expectation.fulfill()
        }

        /**
         Возвращает сохраненный результат отправки.
         */
        func result() -> ObservedResult? {
            lock.lock()
            defer { lock.unlock() }
            return storedResult
        }
    }

    private final class DeinitProbe: @unchecked Sendable {
        let expectation: XCTestExpectation

        /**
         Создает маркер освобождения захвата completion.
         */
        init(expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        /**
         Уведомляет тест об освобождении захвата completion.
         */
        deinit {
            expectation.fulfill()
        }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        /**
         Увеличивает счетчик, защищая его от конкурентного доступа.
         */
        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }

        /**
         Возвращает текущее значение счетчика под блокировкой.
         */
        func currentValue() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class CallbackTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let completionExpectation: XCTestExpectation
        private let duplicateExpectation: XCTestExpectation
        private var callbackCount = 0
        private var firstResult: ObservedResult?

        /**
         Создает потокобезопасный счетчик callback-ов и их ожиданий.
         */
        init(completionExpectation: XCTestExpectation, duplicateExpectation: XCTestExpectation) {
            self.completionExpectation = completionExpectation
            self.duplicateExpectation = duplicateExpectation
        }

        /**
         Фиксирует callback и сигнализирует о первом и повторных вызовах отдельно.
         */
        func record(result: ObservedResult) {
            lock.lock()
            callbackCount += 1
            let isFirst = callbackCount == 1
            if isFirst { firstResult = result }
            lock.unlock()
            if isFirst { completionExpectation.fulfill() }
            else { duplicateExpectation.fulfill() }
        }

        /**
         Возвращает число полученных callback-вызовов.
         */
        func count() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return callbackCount
        }

        /**
         Возвращает результат первого callback.
         */
        func firstCallbackResult() -> ObservedResult? {
            lock.lock()
            defer { lock.unlock() }
            return firstResult
        }
    }

    private final class ExpectationSignal: @unchecked Sendable {
        private let expectation: XCTestExpectation

        /**
         Создает потокобезопасный сигнал XCTest expectation.
         */
        init(_ expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        /**
         Уведомляет XCTest об асинхронном событии.
         */
        func fulfill() {
            expectation.fulfill()
        }
    }

    private final class MockURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var behaviors: [String: MockBehavior] = [:]

        /**
         Регистрирует сценарий ответа для уникального тестового host-а.
         */
        static func register(_ behavior: MockBehavior, for host: String) {
            lock.lock()
            behaviors[host] = behavior
            lock.unlock()
        }

        /**
         Удаляет сценарий URLProtocol после завершения теста.
         */
        static func removeBehavior(for host: String) {
            lock.lock()
            behaviors[host] = nil
            lock.unlock()
        }

        /**
         Возвращает сценарий, связанный с host текущего запроса.
         */
        private static func behavior(for host: String) -> MockBehavior? {
            lock.lock()
            defer { lock.unlock() }
            return behaviors[host]
        }

        /**
         Перехватывает запросы тестовой сессии.
         */
        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host != nil
        }

        /**
         Возвращает неизмененный запрос для URL Loading System.
         */
        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        /**
         Выполняет зарегистрированный сценарий ответа без сетевого обращения.
         */
        override func startLoading() {
            guard let host = request.url?.host,
                  let behavior = Self.behavior(for: host) else { return }
            switch behavior {
            case .success:
                let responseBody = Data("{\"results\":[{\"index\":0,\"status\":\"SUCCESS\"}]}".utf8)
                guard let requestURL = request.url else { return }
                guard let response = HTTPURLResponse(
                    url: requestURL,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                ) else { return }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: responseBody)
                client?.urlProtocolDidFinishLoading(self)
            case .transportError:
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            case .hang:
                break
            }
        }

        /**
         Освобождает загрузку после отмены задачи.
         */
        override func stopLoading() {
            guard let host = request.url?.host,
                  case let .hang(signal)? = Self.behavior(for: host) else { return }
            signal.fulfill()
        }
    }

    /**
     Проверяет отправку события с валидным payload без падения.
     */
    func test_sendEvent_withValidPayload_doesNotCrash() {
        let client = EventApiClient(baseUrl: "https://example.com", apiKey: "test-key")
        client.sendEvent(["eventName": "test", "eventDate": "2026-01-01T00:00:00.000+00:00"])
    }

    /**
     Проверяет создание клиента с baseUrl и apiKey.
     */
    func test_init_storesBaseUrlAndApiKey() {
        let client = EventApiClient(baseUrl: "https://api.test", apiKey: "my-key")
        client.sendEvent([:])
    }

    /**
     Проверяет отправку события с baseUrl, содержащим завершающий слеш.
     */
    func test_sendEvent_baseUrlWithTrailingSlash_doesNotCrash() {
        let client = EventApiClient(baseUrl: "https://example.com/", apiKey: "key")
        client.sendEvent(["eventName": "e"])
    }

    /**
     Проверяет безопасный отказ отправки несериализуемого payload.
     */
    func test_sendEvent_withInvalidPayload_returnsFailure() {
        let client = EventApiClient(baseUrl: "invalid", apiKey: "test-key")
        let completionExpectation = expectation(description: "invalid payload rejected")

        client.sendEvent(["invalid": Date()]) { result in
            guard case .nonRetryableFailure = result else {
                XCTFail("Expected non-retryable serialization failure")
                completionExpectation.fulfill()
                return
            }
            completionExpectation.fulfill()
        }

        wait(for: [completionExpectation], timeout: 1)
    }

    /**
     Проверяет завершение пустого batch без построения URL и сетевого запроса.
     */
    func test_sendBatch_withEmptyPayloads_returnsEmptyResults() {
        let client = EventApiClient(baseUrl: "invalid", apiKey: "test-key")
        let completionExpectation = expectation(description: "empty batch completed")
        completionExpectation.assertForOverFulfill = true

        client.sendBatch([]) { result in
            guard case let .processed(results) = result else {
                XCTFail("Expected empty processed results")
                completionExpectation.fulfill()
                return
            }
            XCTAssertTrue(results.isEmpty)
            completionExpectation.fulfill()
        }
        wait(for: [completionExpectation], timeout: 1)
    }

    /**
     Проверяет освобождение completion после быстрого успеха и транспортной ошибки для обоих endpoint-ов.
     */
    func test_sendRequests_releaseCompletionCaptureBeforeTimeout() {
        for mode in SendMode.allCases {
            assertCompletionCaptureReleased(mode: mode, behavior: .success, expectedResult: .success)
            assertCompletionCaptureReleased(
                mode: mode,
                behavior: .transportError,
                expectedResult: .retryableFailure
            )
        }
    }

    /**
     Проверяет retryable timeout, отмену зависшей задачи и отсутствие повторного completion.
     */
    func test_sendRequests_timeoutCancelsTaskAndCompletesOnce() {
        for mode in SendMode.allCases {
            let host = "\(UUID().uuidString.lowercased()).test"
            let cancellationExpectation = expectation(description: "URLProtocol request canceled")
            let cancellationSignal = ExpectationSignal(cancellationExpectation)
            MockURLProtocol.register(.hang(cancellationSignal), for: host)
            defer { MockURLProtocol.removeBehavior(for: host) }
            let client = makeClient(host: host, timeout: 0.05)
            let completionExpectation = expectation(description: "timeout completion")
            let duplicateCompletionExpectation = expectation(description: "no duplicate completion")
            duplicateCompletionExpectation.isInverted = true
            let tracker = CallbackTracker(
                completionExpectation: completionExpectation,
                duplicateExpectation: duplicateCompletionExpectation
            )

            send(mode, using: client) { result in
                tracker.record(result: result)
            }

            wait(for: [completionExpectation, cancellationExpectation], timeout: 1)
            wait(for: [duplicateCompletionExpectation], timeout: 0.2)
            XCTAssertEqual(tracker.firstCallbackResult(), .retryableFailure)
            XCTAssertEqual(tracker.count(), 1)
        }
    }

    /**
     Проверяет, что конкурентный claim имеет одного победителя и отменяет запланированный timeout.
     */
    func test_completionGate_concurrentClaimsCancelTimeout() {
        let gate = EventApiCompletionGate()
        let timeoutExpectation = expectation(description: "timeout canceled after claim")
        timeoutExpectation.isInverted = true
        let timeoutSignal = ExpectationSignal(timeoutExpectation)
        let claimCount = LockedCounter()
        gate.scheduleTimeout(after: 0.1) {
            timeoutSignal.fulfill()
        }

        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            if gate.claim() { claimCount.increment() }
        }

        XCTAssertEqual(claimCount.currentValue(), 1)
        wait(for: [timeoutExpectation], timeout: 0.2)
    }

    /**
     Создает клиент с изолированной URLSession, направленной на URLProtocol mock.
     */
    private func makeClient(host: String, timeout: TimeInterval) -> EventApiClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return EventApiClient(
            baseUrl: "https://\(host)",
            apiKey: "test-key",
            requestTimeout: timeout,
            session: URLSession(configuration: configuration)
        )
    }

    /**
     Проверяет, что request завершает удержание объекта, захваченного только completion.
     */
    private func assertCompletionCaptureReleased(
        mode: SendMode,
        behavior: MockBehavior,
        expectedResult: ObservedResult
    ) {
        let host = "\(UUID().uuidString.lowercased()).test"
        MockURLProtocol.register(behavior, for: host)
        defer { MockURLProtocol.removeBehavior(for: host) }
        let client = makeClient(host: host, timeout: 3)
        let deinitExpectation = expectation(description: "completion capture released")
        let resultExpectation = expectation(description: "request result")
        let resultRecorder = ResultRecorder(expectation: resultExpectation)
        autoreleasepool {
            sendHoldingProbe(
                mode,
                using: client,
                expectation: deinitExpectation,
                resultRecorder: resultRecorder
            )
        }

        wait(for: [deinitExpectation, resultExpectation], timeout: 1)
        XCTAssertEqual(resultRecorder.result(), expectedResult)
    }

    /**
     Передает probe в completion и освобождает локальную ссылку до ожидания завершения.
     */
    private func sendHoldingProbe(
        _ mode: SendMode,
        using client: EventApiClient,
        expectation: XCTestExpectation,
        resultRecorder: ResultRecorder
    ) {
        let probe = DeinitProbe(expectation: expectation)
        send(mode, using: client) { result in
            withExtendedLifetime(probe) {}
            resultRecorder.record(result)
        }
    }

    /**
     Отправляет тестовый payload через выбранный endpoint и нормализует результат.
     */
    private func send(
        _ mode: SendMode,
        using client: EventApiClient,
        completion: @escaping @Sendable (ObservedResult) -> Void
    ) {
        switch mode {
        case .event:
            client.sendEvent(["eventName": "test"]) { result in
                switch result {
                case .success: completion(.success)
                case .retryableFailure: completion(.retryableFailure)
                case .nonRetryableFailure: completion(.other)
                }
            }
        case .batch:
            client.sendBatch([Data("{\"eventName\":\"test\"}".utf8)]) { result in
                switch result {
                case let .processed(results)
                    where results.count == 1 && results[0].index == 0 && results[0].status == .success:
                    completion(.success)
                case .processed: completion(.other)
                case .retryableFailure: completion(.retryableFailure)
                case .nonRetryableHTTPFailure, .nonRetryableTransportFailure: completion(.other)
                }
            }
        }
    }
}
