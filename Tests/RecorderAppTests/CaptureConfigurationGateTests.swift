import XCTest
@testable import RecorderApp

final class CaptureConfigurationGateTests: XCTestCase {
    func testScreenUpdateWaitsUntilMicrophoneConfirmationOrRollbackFinishes() async throws {
        let gate = CaptureConfigurationGate()
        let events = ConfigurationGateEvents()
        let entered = expectation(description: "microphone configuration applied")
        let release = AsyncStream<Void>.makeStream()
        let mic = Task {
            try await gate.withLock {
                await events.add("microphone update")
                entered.fulfill()
                for await _ in release.stream {}
                await events.add("microphone confirmed")
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let screen = Task { try await gate.withLock { await events.add("screen update") } }
        try await Task.sleep(for: .milliseconds(30))
        let before = await events.values
        XCTAssertEqual(before, ["microphone update"])
        release.continuation.finish()
        try await mic.value
        try await screen.value
        let after = await events.values
        XCTAssertEqual(after, ["microphone update", "microphone confirmed", "screen update"])
    }

    func testFailedTransactionReleasesGateAndCancelledWorkDoesNotMutateConfiguration() async throws {
        let gate = CaptureConfigurationGate()
        let events = ConfigurationGateEvents()
        let entered = expectation(description: "first transaction entered")
        let release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await gate.withLock {
                entered.fulfill()
                for await _ in release.stream {}
                throw CancellationError()
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let cancelled = Task { try await gate.withLock { await events.add("unexpected") } }
        cancelled.cancel()
        release.continuation.finish()
        _ = await first.result
        _ = await cancelled.result
        try await gate.withLock { await events.add("next") }
        let values = await events.values
        XCTAssertEqual(values, ["next"])
    }
}

private actor ConfigurationGateEvents {
    var values: [String] = []
    func add(_ value: String) { values.append(value) }
}
