import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class RecordingPreflightCoordinatorTests: XCTestCase {
    func testReadySnapshotResolvesReadyAndPublishesState() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        let request = loader.request(at: 0)
        loader.completeRequest(at: 0, with: readySnapshot())

        let resolution = await evaluation.value
        XCTAssertEqual(resolution, .ready(request))
        XCTAssertEqual(coordinator.state, .ready(request))

        loader.releaseDeadlines()
    }

    func testWarningCanBeAcceptedExactlyOnce() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        let request = loader.request(at: 0)
        loader.completeRequest(at: 0, with: warningSnapshot())

        guard case let .warning(warningRequest, issues) = await evaluation.value else {
            return XCTFail("Expected warning")
        }
        XCTAssertEqual(warningRequest, request)
        XCTAssertEqual(issues, warningSnapshotIssues())
        XCTAssertEqual(coordinator.acceptWarning(requestID: UUID()), nil)
        XCTAssertEqual(coordinator.acceptWarning(requestID: request.id), request)
        XCTAssertNil(coordinator.acceptWarning(requestID: request.id))

        loader.releaseDeadlines()
    }

    func testBlockedSnapshotPublishesBlockedState() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        let request = loader.request(at: 0)
        loader.completeRequest(at: 0, with: blockedSnapshot())

        let resolution = await evaluation.value
        guard case let .blocked(blockedRequest, issues) = resolution else {
            return XCTFail("Expected blocked")
        }
        XCTAssertEqual(blockedRequest, request)
        XCTAssertEqual(issues, blockedSnapshotIssues())
        XCTAssertEqual(coordinator.state, .blocked(request, issues))

        loader.releaseDeadlines()
    }

    func testDeadlineResolvesToFixedTimeoutBlocker() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        await loader.waitForDeadlineCount(1)
        loader.releaseDeadlines()

        let resolution = await evaluation.value
        loader.completeRequest(at: 0, with: readySnapshot())
        await loader.waitForCompletionCount(1)
        guard case let .blocked(request, issues) = resolution else {
            return XCTFail("Expected timeout blocker")
        }
        XCTAssertEqual(issues, [
            .init(
                code: .readinessTimedOut,
                severity: .blocked,
                message: "Recording readiness could not be confirmed in time.",
                repairAction: nil
            )
        ])
        XCTAssertEqual(coordinator.state, .blocked(request, issues))
    }

    func testCancelOnlyClearsMatchingRequestAndReleasesLoader() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        await loader.waitForDeadlineCount(1)
        let request = loader.request(at: 0)

        XCTAssertFalse(coordinator.cancel(requestID: UUID()))
        XCTAssertTrue(coordinator.cancel(requestID: request.id))
        XCTAssertEqual(coordinator.state, .idle)

        loader.releaseDeadlines()
        loader.completeRequest(at: 0, with: readySnapshot())
        await loader.waitForCompletionCount(1)
        let resolution = await evaluation.value
        XCTAssertEqual(resolution, .stale)
    }

    func testDirectEvaluationCancellationClearsCurrentRequestAndReturnsStale() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        await loader.waitForDeadlineCount(1)
        XCTAssertEqual(coordinator.state, .checking(loader.request(at: 0)))

        evaluation.cancel()

        let resolution = await evaluation.value
        XCTAssertEqual(resolution, .stale)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.state.requestID)

        loader.releaseDeadlines()
        loader.completeRequest(at: 0, with: readySnapshot())
        await loader.waitForCompletionCount(1)
    }

    func testLateFirstRequestCannotReplaceSecondWarning() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let first = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }
        await loader.waitForRequestCount(1)

        let second = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }
        await loader.waitForRequestCount(2)
        await loader.waitForDeadlineCount(2)

        let firstRequest = loader.request(at: 0)
        loader.completeRequest(at: 1, with: warningSnapshot())
        let secondResolution = await second.value
        guard case let .warning(secondRequest, _) = secondResolution else {
            return XCTFail("Expected second warning")
        }
        XCTAssertNil(coordinator.acceptWarning(requestID: firstRequest.id))

        loader.completeRequest(at: 0, with: readySnapshot())
        let firstResolution = await first.value
        XCTAssertEqual(firstResolution, .stale)
        XCTAssertEqual(coordinator.state.requestID, secondRequest.id)

        loader.releaseDeadlines()
        await loader.waitForCompletionCount(2)
    }

    func testInvalidateMakesCurrentEvaluationStale() async {
        let loader = ControlledReadinessLoader()
        let coordinator = RecordingPreflightCoordinator(
            deadline: { await loader.waitForDeadline() }
        )

        let evaluation = Task { @MainActor in
            await coordinator.evaluate(kind: .manual) { request in
                await loader.snapshot(for: request)
            }
        }

        await loader.waitForRequestCount(1)
        await loader.waitForDeadlineCount(1)
        coordinator.invalidate()
        XCTAssertEqual(coordinator.state, .idle)

        loader.releaseDeadlines()
        loader.completeRequest(at: 0, with: blockedSnapshot())
        await loader.waitForCompletionCount(1)
        let resolution = await evaluation.value
        XCTAssertEqual(resolution, .stale)
    }
}

private final class ControlledReadinessLoader: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [RecordingPreflightRequest] = []
    private var requestContinuations: [CheckedContinuation<RecordingReadinessSnapshot, Never>?] = []
    private var requestCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var deadlineContinuations: [CheckedContinuation<Void, Never>] = []
    private var deadlineCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var completionCount = 0
    private var completionCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func snapshot(for request: RecordingPreflightRequest) async -> RecordingReadinessSnapshot {
        let snapshot = await withCheckedContinuation { (continuation: CheckedContinuation<RecordingReadinessSnapshot, Never>) in
            let waiters = withLock {
                requests.append(request)
                requestContinuations.append(continuation)
                return takeWaiters(
                    from: &requestCountWaiters,
                    where: { requests.count >= $0 }
                )
            }
            waiters.forEach { $0.resume() }
        }
        let waiters = withLock {
            completionCount += 1
            return takeWaiters(
                from: &completionCountWaiters,
                where: { completionCount >= $0 }
            )
        }
        waiters.forEach { $0.resume() }
        return snapshot
    }

    func request(at index: Int) -> RecordingPreflightRequest {
        withLock { requests[index] }
    }

    func completeRequest(at index: Int, with snapshot: RecordingReadinessSnapshot) {
        let continuation: CheckedContinuation<RecordingReadinessSnapshot, Never>? = withLock {
            guard requestContinuations.indices.contains(index) else { return nil }
            let continuation = requestContinuations[index]
            requestContinuations[index] = nil
            return continuation
        }
        continuation?.resume(returning: snapshot)
    }

    func waitForRequestCount(_ count: Int) async {
        await waitForCount(
            count,
            current: { requests.count },
            waiters: &requestCountWaiters
        )
    }

    func waitForDeadline() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withLock {
                deadlineContinuations.append(continuation)
                let waiters = takeWaiters(
                    from: &deadlineCountWaiters,
                    where: { deadlineContinuations.count >= $0 }
                )
                waiters.forEach { $0.resume() }
            }
        }
    }

    func waitForDeadlineCount(_ count: Int) async {
        await waitForCount(
            count,
            current: { deadlineContinuations.count },
            waiters: &deadlineCountWaiters
        )
    }

    func releaseDeadlines() {
        let continuations = withLock {
            let continuations = deadlineContinuations
            deadlineContinuations.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume() }
    }

    func waitForCompletionCount(_ count: Int) async {
        await waitForCount(
            count,
            current: { completionCount },
            waiters: &completionCountWaiters
        )
    }

    private func waitForCount(
        _ count: Int,
        current: () -> Int,
        waiters: inout [(Int, CheckedContinuation<Void, Never>)]
    ) async {
        await withCheckedContinuation { continuation in
            let shouldResume = withLock {
                if current() >= count {
                    return true
                }
                waiters.append((count, continuation))
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }

    private func takeWaiters(
        from waiters: inout [(Int, CheckedContinuation<Void, Never>)],
        where predicate: (Int) -> Bool
    ) -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        waiters.removeAll { count, continuation in
            guard predicate(count) else { return false }
            ready.append(continuation)
            return true
        }
        return ready
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private func readySnapshot() -> RecordingReadinessSnapshot {
    RecordingReadinessSnapshot(
        kind: .manual,
        screenPermission: .granted,
        microphonePermission: .granted,
        capture: .ready,
        lifecycle: .idle,
        expectsMicrophone: true,
        expectsSystemAudio: true,
        microphoneSelected: true,
        microphoneSignal: .detected,
        systemSignal: .detected,
        storage: .decision(.normal),
        destination: .ready
    )
}

private func warningSnapshot() -> RecordingReadinessSnapshot {
    RecordingReadinessSnapshot(
        kind: .manual,
        screenPermission: .granted,
        microphonePermission: .granted,
        capture: .ready,
        lifecycle: .idle,
        expectsMicrophone: true,
        expectsSystemAudio: true,
        microphoneSelected: false,
        microphoneSignal: .detected,
        systemSignal: .detected,
        storage: .decision(.normal),
        destination: .ready
    )
}

private func warningSnapshotIssues() -> [RecordingReadinessIssue] {
    guard case let .warning(issues) = RecordingReadinessEvaluator.evaluate(warningSnapshot()) else {
        return []
    }
    return issues
}

private func blockedSnapshot() -> RecordingReadinessSnapshot {
    RecordingReadinessSnapshot(
        kind: .manual,
        screenPermission: .granted,
        microphonePermission: .granted,
        capture: .unavailable,
        lifecycle: .idle,
        expectsMicrophone: true,
        expectsSystemAudio: true,
        microphoneSelected: true,
        microphoneSignal: .detected,
        systemSignal: .detected,
        storage: .decision(.normal),
        destination: .ready
    )
}

private func blockedSnapshotIssues() -> [RecordingReadinessIssue] {
    guard case let .blocked(issues) = RecordingReadinessEvaluator.evaluate(blockedSnapshot()) else {
        return []
    }
    return issues
}
