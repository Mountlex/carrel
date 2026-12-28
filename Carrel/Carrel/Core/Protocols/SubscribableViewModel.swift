import Combine
import Foundation

nonisolated enum SubscriptionState: Equatable, Sendable {
    case loading
    case waitingForConnection
    case live
    case retrying(String)

    var needsRecovery: Bool {
        switch self {
        case .waitingForConnection, .retrying: true
        case .loading, .live: false
        }
    }
}

/// Runs inside a SwiftUI task. Connection failures never replace action errors or saved content.
@MainActor
protocol SubscribableViewModel: AnyObject {
    associatedtype SubscriptionData
    var subscriptionState: SubscriptionState { get set }
    var subscriptionGeneration: Int { get set }
    func setupBeforeSubscription() async throws
    func createSubscriptionPublisher() -> AnyPublisher<SubscriptionData, Error>
    func handleSubscriptionData(_ data: SubscriptionData)
}

extension SubscribableViewModel {
    func setupBeforeSubscription() async throws {}

    func runSubscription(
        isReady: @escaping @MainActor () -> Bool = {
            NetworkMonitor.shared.isConnected && ConvexService.shared.isAuthenticated
        },
        wait: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        initialValueDeadline: DispatchQueue.SchedulerTimeType.Stride = .seconds(15)
    ) async {
        guard !Task.isCancelled else { return }
        subscriptionGeneration += 1
        let generation = subscriptionGeneration
        while !Task.isCancelled && generation == subscriptionGeneration {
            guard isReady() else {
                subscriptionState = .waitingForConnection
                do { try await wait(.seconds(1)) } catch { return }
                continue
            }
            if !subscriptionState.needsRecovery { subscriptionState = .loading }
            do {
                try await setupBeforeSubscription()
                try Task.checkCancellation()
                guard generation == subscriptionGeneration else { return }
                for try await data in withInitialValueDeadline(createSubscriptionPublisher(), after: initialValueDeadline).values {
                    try Task.checkCancellation()
                    guard generation == subscriptionGeneration else { return }
                    handleSubscriptionData(data)
                    subscriptionState = .live
                }
                guard !Task.isCancelled, generation == subscriptionGeneration else { return }
                subscriptionState = .retrying("The live connection ended.")
            } catch {
                guard !Task.isCancelled, generation == subscriptionGeneration else { return }
                subscriptionState = .retrying(error.localizedDescription)
            }
            do { try await wait(.seconds(5)) } catch { return }
        }
    }
}

/// Time out a silent initial subscription without timing out a healthy idle one.
func withInitialValueDeadline<Value>(
    _ publisher: AnyPublisher<Value, Error>,
    after interval: DispatchQueue.SchedulerTimeType.Stride = .seconds(15)
) -> AnyPublisher<Value, Error> {
    Deferred {
        let receivedValue = CurrentValueSubject<Bool, Never>(false)
        let deadline = Just(())
            .delay(for: interval, scheduler: DispatchQueue.main)
            .tryMap { _ -> Value in throw InitialSubscriptionTimeout() }
            .prefix(untilOutputFrom: receivedValue.filter { $0 })
        return publisher
            // Convex emits from its native callback queue; these closures inherit MainActor.
            .receive(on: DispatchQueue.main)
            .handleEvents(
                receiveOutput: { _ in receivedValue.send(true) },
                receiveCompletion: { _ in receivedValue.send(true) }
            )
            .merge(with: deadline)
            // The SDK drops what arrives while the app still handles earlier values. Keep the newest one:
            // after several quick changes, nothing else would correct the outdated state on screen.
            .buffer(size: 1, prefetch: .byRequest, whenFull: .dropOldest)
            .eraseToAnyPublisher()
    }
    .eraseToAnyPublisher()
}

private struct InitialSubscriptionTimeout: LocalizedError {
    var errorDescription: String? { "The connection took too long to return your content." }
}

/// Runs `action` once the server has said whether this session is still valid.
/// Without a connection there is no answer, so nothing changes until there is one.
@MainActor
func whenSessionIsKnown(
    check: @MainActor () async throws -> Bool,
    retryDelay: Duration = .seconds(5),
    perform action: @MainActor (Bool) async -> Void
) async {
    while !Task.isCancelled {
        if let isValid = try? await check() {
            guard !Task.isCancelled else { return }
            await action(isValid)
            return
        }
        try? await Task.sleep(for: retryDelay)
    }
}
