import Combine
@preconcurrency import ConvexMobile
import Foundation
import Testing
@testable import Carrel

@MainActor
struct SubscriptionQueryTests {
    @Test func immediatelyEmittedValueIsNotLost() async throws {
        let publisher = Just(42).setFailureType(to: URLError.self).eraseToAnyPublisher()
        #expect(try await ConvexService.firstValue(from: publisher) == 42)
    }

    @Test func aSilentQueryTimesOutAndCancelsItsSubscription() async {
        var cancelled = false
        let publisher = Empty<Int, URLError>(completeImmediately: false)
            .handleEvents(receiveCancel: { cancelled = true }).eraseToAnyPublisher()
        do {
            _ = try await ConvexService.firstValue(from: publisher, timeout: 0.02)
            Issue.record("A silent query did not time out")
        } catch { #expect((error as? URLError)?.code == .timedOut) }
        #expect(cancelled)
    }

    @Test func cancellingTheTaskReleasesTheSubscription() async throws {
        var subscribed = false
        var cancelled = false
        let publisher = Empty<Int, URLError>(completeImmediately: false)
            .handleEvents(receiveSubscription: { _ in subscribed = true }, receiveCancel: { cancelled = true })
            .eraseToAnyPublisher()
        let task = Task { try await ConvexService.firstValue(from: publisher) }
        while !subscribed { await Task.yield() }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled query returned a result")
        } catch { }
        #expect(cancelled)
    }

    /// The SDK reports on its own thread. Closures that belong to the main actor stop the app there.
    @Test func aServerErrorFromABackgroundThreadIsDeliveredSafely() async {
        let source = PassthroughSubject<Int, ClientError>()
        let publisher = source.eraseToAnyPublisher()
        nonisolated(unsafe) let sender = source
        let query = Task { try await ConvexService.firstValue(from: publisher.handleEvents(receiveSubscription: { _ in
            DispatchQueue.global().async { sender.send(completion: .failure(.ServerError(msg: "Server Error"))) }
        }).eraseToAnyPublisher()) }
        do {
            _ = try await query.value
            Issue.record("The server error was lost")
        } catch {
            #expect(error is ClientError)
            #expect(error.userMessage == "Something went wrong on the server. Please try again.")
        }
    }

    @Test func liveValuesAndErrorsFromABackgroundThreadArriveOnMain() async {
        let source = PassthroughSubject<Int, ClientError>()
        nonisolated(unsafe) let sender = source
        var values: [Int] = []
        do {
            // The pauses matter: a subject drops what it sends before the subscription is complete,
            // and Combine lets an error overtake a value that was not read yet.
            let publisher = source.handleEvents(receiveSubscription: { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { sender.send(1) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                    sender.send(completion: .failure(.InternalError(msg: "WebSocket closed")))
                }
            })
            for try await value in withInitialValueDeadline(publisher.deliveredOnMain()).values { values.append(value) }
            Issue.record("The live query ended without its error")
        } catch { #expect(error is ClientError) }
        #expect(values == [1])
    }

    @Test func theNewestOfSeveralQuickValuesIsNotLost() async throws {
        let source = PassthroughSubject<Int, ClientError>()
        nonisolated(unsafe) let sender = source
        let publisher = source.handleEvents(receiveSubscription: { _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { for value in 1...20 { sender.send(value) } }
        })
        // Without the newest value this waits for the deadline and throws.
        for try await value in withInitialValueDeadline(publisher.deliveredOnMain()).timeout(.seconds(5), scheduler: DispatchQueue.main).values
        where value == 20 { return }
        Issue.record("The newest value was lost")
    }

    @Test func onlyTextWrittenForTheUserIsShown() {
        let written: Error = ClientError.ConvexError(data: #""Paper is not linked to a repository""#)
        #expect(written.serverMessage == "Paper is not linked to a repository")
        #expect(written.userMessage == "Paper is not linked to a repository")
        for technical in [ClientError.ConvexError(data: #"{"code":1}"#), .ServerError(msg: "[CONVEX Q(papers:get)] Server Error"), .InternalError(msg: "tokio")] {
            #expect(technical.serverMessage == nil)
            #expect(!technical.userMessage.contains("CONVEX") && !technical.userMessage.contains("tokio"))
        }
        #expect(URLError(.timedOut).userMessage == URLError(.timedOut).localizedDescription)
    }

    @Test func simultaneousReadsShareOneRequest() async throws {
        let reads = SharedReads()
        var requests = 0
        var pending: [CheckedContinuation<Int?, Error>] = []
        let read: @MainActor () async throws -> Int? = {
            requests += 1
            return try await withCheckedThrowingContinuation { pending.append($0) }
        }
        let first = Task { try await reads.value(for: "viewer", read: read) }
        let second = Task { try await reads.value(for: "viewer", read: read) }
        try await waitUntil { !pending.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        #expect(requests == 1)
        first.cancel()
        pending.removeFirst().resume(returning: nil)
        #expect(try await second.value == nil, "Another reader's cancellation must not affect this one")
        await #expect(throws: CancellationError.self) { try await first.value }

        // A finished read is not reused, and neither is one from before signing out.
        let third = Task { try await reads.value(for: "viewer", read: read) }
        try await waitUntil { requests == 2 && !pending.isEmpty }
        reads.reset()
        let fourth = Task { try await reads.value(for: "viewer", read: read) }
        try await waitUntil { requests == 3 && pending.count == 2 }
        pending[0].resume(returning: 1)
        pending[1].resume(returning: 2)
        await #expect(throws: CancellationError.self, "An answer for the previous account must be dropped") { try await third.value }
        #expect(try await fourth.value == 2)
    }
}
