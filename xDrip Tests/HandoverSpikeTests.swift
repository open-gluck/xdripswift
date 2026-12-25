import XCTest
@testable import xdrip

final class HandoverSpikeTests: XCTestCase {
    func testAgeBasedNumbersDifferBetweenDevicesAndRiseEachMinute() {
        let phone = HandoverSpike.ageBasedCounter(after: 300, sensorAge: 5_000, device: .phone)
        let watch = HandoverSpike.ageBasedCounter(after: 12, sensorAge: 5_000, device: .watch)
        let phoneLater = HandoverSpike.ageBasedCounter(after: 10_000, sensorAge: 5_001, device: .phone)
        XCTAssertEqual(phone, 10_000)
        XCTAssertEqual(watch, 10_001)
        XCTAssertEqual(phoneLater, 10_002)
    }

    func testAgeBasedNumberNeverRepeatsOrGoesBack() {
        XCTAssertEqual(HandoverSpike.ageBasedCounter(after: 10_000, sensorAge: 5_000, device: .phone), 10_002)
        XCTAssertEqual(HandoverSpike.ageBasedCounter(after: 10_001, sensorAge: 5_000, device: .phone), 10_002)
        XCTAssertEqual(HandoverSpike.ageBasedCounter(after: 10_001, sensorAge: 5_000, device: .watch), 10_003)
        XCTAssertEqual(HandoverSpike.ageBasedCounter(after: 40_000, sensorAge: 5_000, device: .watch), 40_001)
    }

    func testAgeBasedNumberCoversAFifteenDaySensorAndRefusesOverflow() {
        XCTAssertNotNil(HandoverSpike.ageBasedCounter(after: 0, sensorAge: 15 * 24 * 60, device: .watch))
        XCTAssertNil(HandoverSpike.ageBasedCounter(after: 0, sensorAge: 40_000, device: .phone))
        XCTAssertNil(HandoverSpike.ageBasedCounter(after: 0, sensorAge: Int(UInt16.max) / 2, device: .watch))
        XCTAssertNil(HandoverSpike.ageBasedCounter(after: .max, sensorAge: 1, device: .phone))
        XCTAssertNil(HandoverSpike.ageBasedCounter(after: .max - 1, sensorAge: 1, device: .phone))
        XCTAssertNil(HandoverSpike.ageBasedCounter(after: 0, sensorAge: -1, device: .phone))
    }

    func testStockNumberingIsUnchangedByDefault() {
        let wasOn = HandoverSpike.usesAgeBasedNumbers
        HandoverSpike.usesAgeBasedNumbers = false
        defer { HandoverSpike.usesAgeBasedNumbers = wasOn }
        XCTAssertEqual(HandoverSpike.nextCounter(after: 41, sensorUID: Data([1])), 42)
    }
}
