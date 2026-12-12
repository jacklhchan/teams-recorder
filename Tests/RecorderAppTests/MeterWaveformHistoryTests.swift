import XCTest
@testable import RecorderApp

final class MeterWaveformHistoryTests: XCTestCase {
    func testRetainsSnapshotsAndReusesTwoBuffersAcrossTicks() {
        var history = MeterWaveformHistory(count: 4)
        var latest: [Float] = []
        var addresses: Set<UInt> = []
        for sample in 1...20 {
            latest = history.append(Float(sample))
            addresses.insert(latest.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress!) })
        }
        XCTAssertEqual(latest, [17, 18, 19, 20])
        XCTAssertEqual(addresses.count, 2)
        let saved = latest
        for sample in 21...30 { latest = history.append(Float(sample)) }
        XCTAssertEqual(saved, [17, 18, 19, 20])
        XCTAssertEqual(latest, [27, 28, 29, 30])
    }
}
