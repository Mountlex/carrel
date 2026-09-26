import Combine
import Foundation
import Testing
@testable import Carrel

@Suite @MainActor
struct SubscriptionStateTests {
    @Test func nativeBackgroundCallbacksAreDeliveredOnMainBeforeUpdatingDeadlineState() async {
        let source = BackgroundSubscriptionSource()
        var subscription: AnyCancellable?
        var values: [Int] = []
        let didFinish = await withCheckedContinuation { continuation in
            subscription = withInitialValueDeadline(source.subject.eraseToAnyPublisher())
                .sink(receiveCompletion: { completion in
                    #expect(Thread.isMainThread)
                    if case .finished = completion { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }, receiveValue: { value in
                    #expect(Thread.isMainThread)
                    values.append(value)
                })
            DispatchQueue.global().async {
                source.subject.send(1)
                source.subject.send(completion: .finished)
            }
        }
        #expect(didFinish)
        #expect(values == [1])
        subscription?.cancel()
    }

    @Test func aSilentFirstValueFailsInsteadOfLoadingForever() async {
        let source = PassthroughSubject<Int, Error>()
        var subscription: AnyCancellable?
        let timedOut = await withCheckedContinuation { continuation in
            subscription = withInitialValueDeadline(source.eraseToAnyPublisher(), after: .milliseconds(20))
                .sink(receiveCompletion: { completion in
                    if case .failure = completion { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }, receiveValue: { _ in })
        }
        #expect(timedOut)
        subscription?.cancel()
    }

    @Test func receivingOneValueKeepsAQuietLiveSubscriptionOpen() async throws {
        let source = PassthroughSubject<Int, Error>()
        var completed = false
        var values: [Int] = []
        var secondValueWaiter: CheckedContinuation<Bool, Never>?
        let subscription = withInitialValueDeadline(source.eraseToAnyPublisher(), after: .milliseconds(20))
            .sink(receiveCompletion: { _ in
                completed = true
                secondValueWaiter?.resume(returning: false)
                secondValueWaiter = nil
            }, receiveValue: { value in
                values.append(value)
                if value == 2 {
                    secondValueWaiter?.resume(returning: true)
                    secondValueWaiter = nil
                }
            })
        source.send(1)
        try await Task.sleep(for: .milliseconds(70))
        #expect(!completed)
        let receivedSecondValue = await withCheckedContinuation { continuation in
            guard !completed else {
                continuation.resume(returning: false)
                return
            }
            secondValueWaiter = continuation
            source.send(2)
        }
        #expect(receivedSecondValue)
        #expect(values == [1, 2])
        subscription.cancel()
    }

    @Test func unavailableConnectionDoesNotLookLikeAnEmptyAccount() async {
        let model = SubscriptionFixture()
        await model.runSubscription(isReady: { false }, wait: { _ in throw CancellationError() })
        #expect(model.subscriptionState == .waitingForConnection)
        #expect(model.received == [7])
        #expect(model.publisherRequests == 0)
    }

    @Test func aFailedSubscriptionRetainsContentAndDoesNotOverwriteActionError() async {
        let model = SubscriptionFixture()
        await model.runSubscription(isReady: { true }, wait: { _ in throw CancellationError() })
        #expect(model.subscriptionState.needsRecovery)
        #expect(model.received == [7])
        #expect(model.actionError == "An earlier save failed")
    }

    @Test func reconnectReplacesSavedContentOnlyWhenDataArrives() async {
        let model = SubscriptionFixture()
        var waits = 0
        await model.runSubscription(isReady: { true }, wait: { _ in
            waits += 1
            if waits == 2 { throw CancellationError() }
            model.shouldSucceed = true
        })
        #expect(model.publisherRequests == 2)
        #expect(model.received == [42])
        #expect(model.stateWhenReceiving == .retrying("Unavailable"))
    }

    @Test func aSupersededSubscriptionCannotPublishLateData() async {
        let model = SubscriptionFixture()
        model.replaceGenerationInSetup = true
        await model.runSubscription(isReady: { true }, wait: { _ in throw CancellationError() })
        #expect(model.publisherRequests == 0)
        #expect(model.received == [7])
    }

    @Test func aCancelledCallerCannotInvalidateTheCurrentSubscription() async {
        let model = SubscriptionFixture()
        model.subscriptionGeneration = 8
        let obsolete = Task { @MainActor in
            await model.runSubscription(isReady: { true })
        }
        obsolete.cancel()
        await obsolete.value
        #expect(model.subscriptionGeneration == 8)
        #expect(model.publisherRequests == 0)
    }
}

@MainActor
private final class SubscriptionFixture: SubscribableViewModel {
    var subscriptionState: SubscriptionState = .loading
    var subscriptionGeneration = 0
    var received = [7]
    var actionError = "An earlier save failed"
    var publisherRequests = 0
    var shouldSucceed = false
    var replaceGenerationInSetup = false
    var stateWhenReceiving: SubscriptionState?

    func setupBeforeSubscription() async throws {
        if replaceGenerationInSetup { subscriptionGeneration += 1 }
    }

    func createSubscriptionPublisher() -> AnyPublisher<[Int], Error> {
        publisherRequests += 1
        if shouldSucceed { return Just([42]).setFailureType(to: Error.self).eraseToAnyPublisher() }
        return Fail(error: FixtureFailure()).eraseToAnyPublisher()
    }

    func handleSubscriptionData(_ data: [Int]) {
        stateWhenReceiving = subscriptionState
        received = data
    }
}

private struct FixtureFailure: LocalizedError {
    var errorDescription: String? { "Unavailable" }
}

/// Combine subjects serialize delivery; the native producer itself need not be on MainActor.
private final class BackgroundSubscriptionSource: @unchecked Sendable {
    let subject = PassthroughSubject<Int, Error>()
}
