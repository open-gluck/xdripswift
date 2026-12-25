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

    func testSensorAgeIsStableAroundTheUsualConnectionTime() {
        let frame = Date(timeIntervalSince1970: 1_700_000_000)
        let sensor = HandoverSpike.Sensor(uid: Data([1]), peripheralID: UUID(), name: nil,
                                          startDate: frame.addingTimeInterval(-2_689 * 60))
        XCTAssertEqual(sensor.age(at: frame.addingTimeInterval(-2)), 2_689)
        XCTAssertEqual(sensor.age(at: frame.addingTimeInterval(2)), 2_689)
        // Seen on a real sensor: 59 seconds after a frame, the next sensor minute had started.
        XCTAssertEqual(sensor.age(at: frame.addingTimeInterval(59)), 2_690)
        XCTAssertEqual(sensor.age(at: frame.addingTimeInterval(61)), 2_690)
    }

    func testTheOtherDeviceCannotGetALowerNumberOneMinuteLater() throws {
        let frame = Date(timeIntervalSince1970: 1_700_000_000)
        let sensor = HandoverSpike.Sensor(uid: Data([1]), peripheralID: UUID(), name: nil,
                                          startDate: frame.addingTimeInterval(-2_689 * 60))
        let watch = try XCTUnwrap(HandoverSpike.ageBasedCounter(after: 0, sensorAge: sensor.age(at: frame), device: .watch))
        let phone = try XCTUnwrap(HandoverSpike.ageBasedCounter(
            after: 0, sensorAge: sensor.age(at: frame.addingTimeInterval(59)), device: .phone))
        XCTAssertGreaterThan(phone, watch)
    }

    func testStockNumberingIsUnchangedByDefault() {
        let wasOn = HandoverSpike.usesAgeBasedNumbers
        HandoverSpike.usesAgeBasedNumbers = false
        defer { HandoverSpike.usesAgeBasedNumbers = wasOn }
        XCTAssertEqual(HandoverSpike.nextCounter(after: 41, sensorUID: Data([1])), 42)
    }
}
