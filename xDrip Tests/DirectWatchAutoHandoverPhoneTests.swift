import XCTest
@testable import xdrip

@MainActor
final class DirectWatchAutoHandoverPhoneTests: XCTestCase {
    private typealias Auto = DirectWatchAutoHandover

    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
    private var now = Date()
    private var directory: URL!
    private var numbers: Auto.PhoneNumbers!
    private var sensor = DirectWatchAutoHandoverPhone.Sensor.unknown
    private var isManual = false
    private var settings = Data([1])
    private var sent: [[String: Any]] = []
    private var stockNumber: UInt16 = 0

    override func setUp() async throws {
        now = start
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        numbers = Auto.PhoneNumbers(directory: directory)
        sensor = .ready(profile())
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func profile(uid: Data? = nil, session: String = "session") -> DirectWatchLibre2Profile {
        .init(binding: .init(watchID: "watch", deviceID: "TESTSERIAL", sensorSessionID: session), sensorStartDate: at(-5_000),
              sensorUID: uid ?? self.uid, patchInfo: Data(repeating: 1, count: 6), advertisementName: "ABBOTTTESTSERIAL", unlockCode: 42,
              unlockCounter: 0, nonFixedSlopeEnabled: false, webOOPEnabled: true,
              parameters: Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 0, offset_offset: 0,
                  isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "TESTSERIAL"))
    }

    private func phone() -> DirectWatchAutoHandoverPhone {
        let phone = DirectWatchAutoHandoverPhone(directory: directory, numbers: numbers, now: { [unowned self] in self.now })
        phone.readSensor = { [unowned self] in self.sensor }
        phone.isManualHandoverActive = { [unowned self] in self.isManual }
        phone.isLinkEnabled = { true }
        phone.readSettings = { [unowned self] in self.settings }
        phone.send = { [unowned self] in self.sent.append($0) }
        phone.raiseStockNumber = { [unowned self] in self.stockNumber = max(self.stockNumber, $0) }
        return phone
    }

    private func message(_ index: Int? = nil) throws -> Auto.PhoneMessage {
        try XCTUnwrap(Auto.PhoneMessage.decode(try XCTUnwrap(index.map { sent[$0] } ?? sent.last)))
    }

    private func report(_ mode: Auto.Mode, isEnabled: Bool, number: UInt16 = 10_001, revision: Double? = nil,
                        state: Auto.WatchState? = nil, version: Int = Auto.version) -> Auto.WatchReport {
        .init(generation: mode.generation, revision: revision ?? mode.revision, isEnabled: isEnabled, sensorUID: mode.sensorUID,
              lastNumber: number, state: state ?? (isEnabled ? .waiting : .off), version: version)
    }

    private func log() -> String { String(decoding: { phone().journal.appended(to: Data("watch\n".utf8)) }(), as: UTF8.self) }

    func testNothingHappensWhileTheModeIsOff() {
        let phone = phone()
        phone.refresh()
        phone.handle(.disconnected(""))
        phone.sensorWasScanned()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(numbers.current)
        XCTAssertTrue(phone.replyPayload.isEmpty)
        XCTAssertNil(phone.importableReadings([], activeSensorID: "session", sensorStartDate: start))
        XCTAssertEqual(phone.journal.appended(to: Data("watch".utf8)), Data("watch".utf8))
    }

    func testTurningOnSendsTheSensorAndSettingsOnceAndSettingsAgainWhenTheyChange() throws {
        let phone = phone()
        phone.setOn(true)
        phone.refresh()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(try message().mode.isEnabled)
        XCTAssertEqual(sent[0][Auto.PhoneMessage.settingsKey] as? Data, Data([1]))
        settings = Data([2])
        phone.refresh()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(try message(0).mode, try message(1).mode)
        // No credentials on disk.
        let saved = try Data(contentsOf: directory.appendingPathComponent("direct-watch-auto-phone.json"))
        XCTAssertNil(String(decoding: saved, as: UTF8.self).range(of: settings.base64EncodedString()))
    }

    func testNewsIsSentForChangesAndOtherwiseEveryFifteenMinutes() throws {
        let phone = phone()
        phone.setOn(true)
        sent = []
        for minute in 0...31 {
            now = at(Double(minute))
            numbers.frameReceived(sensorMinute: UInt16(5_000 + minute), sensorUID: uid, at: now)
            phone.handle(.frame(sensorMinute: UInt16(5_000 + minute)))
        }
        XCTAssertEqual(sent.count, 3)
        phone.handle(.disconnected(": CBErrorDomain/6"))
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(try message().evidence.lastOwnReadingAt, at(31))
        XCTAssertEqual(try message().anchor, .init(sensorMinute: 5_031, receivedAt: at(31)))
        phone.handle(.bluetooth(isOn: false))
        XCTAssertFalse(try message().evidence.canCollect)
        phone.handle(.bluetooth(isOn: false))
        XCTAssertEqual(sent.count, 5)
    }

    func testTheModeStaysTheSameAcrossARelaunchWithAnUnknownSensor() throws {
        phone().setOn(true)
        let mode = try message().mode
        sensor = .unknown
        let relaunched = phone()
        relaunched.refresh()
        XCTAssertTrue(relaunched.isActive)
        XCTAssertEqual(try message().mode, mode)
    }

    func testANewSensorAndANewScanStartANewGeneration() throws {
        let phone = phone()
        phone.setOn(true)
        let first = try message().mode
        phone.sensorWasScanned()
        let second = try message().mode
        XCTAssertNotEqual(first.generation, second.generation)
        XCTAssertGreaterThan(second.revision, first.revision)
        sensor = .ready(profile(uid: Data(repeating: 9, count: 8), session: "next"))
        phone.refresh()
        let third = try message().mode
        XCTAssertNotEqual(second.generation, third.generation)
        XCTAssertEqual(numbers.current?.sensorUID, Data(repeating: 9, count: 8))
        XCTAssertNil(numbers.current?.anchor)
    }

    func testAManualHandoverPausesTheModeAndItReturnsWithANewerRevision() throws {
        let phone = phone()
        phone.setOn(true)
        let first = try message().mode
        isManual = true
        phone.refresh()
        XCTAssertFalse(try message().mode.isEnabled)
        isManual = false
        phone.refresh()
        XCTAssertTrue(try message().mode.isEnabled)
        XCTAssertGreaterThan(try message().mode.revision, first.revision + 1)
        XCTAssertEqual(numbers.current?.awaitsWatchOff, false)
    }

    func testAfterTurningOffTheIPhoneWaitsForTheWatchAlsoHoursLater() throws {
        let first = phone()
        first.setOn(true)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
        let on = try message().mode
        first.setOn(false)
        let off = try message().mode
        XCTAssertFalse(off.isEnabled)

        now = at(300)
        let relaunched = phone()
        // The Watch hasn't heard of it yet.
        relaunched.receive(report(on, isEnabled: true, number: 10_601))
        XCTAssertEqual(numbers.current?.awaitsWatchOff, true)
        XCTAssertFalse(relaunched.replyPayload.isEmpty)
        XCTAssertEqual(try message().mode, off)
        // The Watch was here in this same minute, with a higher number.
        XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(300)), .refused(.minuteAlreadyUsed))
        XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(301)), .number(10_602))
        relaunched.receive(report(off, isEnabled: true, number: 10_603))
        XCTAssertEqual(numbers.current?.awaitsWatchOff, true)
        relaunched.receive(report(off, isEnabled: false, number: 10_603))
        XCTAssertNil(numbers.current)
        XCTAssertEqual(stockNumber, 10_603)
        XCTAssertTrue(relaunched.replyPayload.isEmpty)
    }

    func testAWatchThatCannotFollowDoesNotCauseAnEndlessExchange() throws {
        let phone = phone()
        phone.setOn(true)
        let mode = try message().mode
        sent = []
        for second in 0..<120 {
            now = start.addingTimeInterval(Double(second))
            phone.receive(report(mode, isEnabled: false, revision: mode.revision - 1))
        }
        XCTAssertEqual(sent.count, 1)
    }

    func testOnlyReadingsOfTheSensorAreAcceptedAlsoAfterTurningOff() throws {
        let phone = phone()
        phone.setOn(true)
        phone.setOn(false)
        now = at(10)
        let profile = profile()
        func reading(_ id: String, session: String? = nil, minutes: Double = 5, mgDl: Double = 100) -> DirectWatchBgReading {
            .init(id: id, physicalSensorSessionId: session ?? profile.physicalSensorSessionId, timeStamp: at(minutes), mgDl: mgDl,
                  overlapWindow: 30, watchCollectedAt: at(minutes))
        }
        let good = reading(profile.readingIDPrefix + "5005")
        let batch = phone.importableReadings(
            [good, reading("other:5005"), reading(profile.readingIDPrefix + "5005", session: "other"),
             reading(profile.readingIDPrefix + "5020", minutes: 20), reading(profile.readingIDPrefix + "5005", mgDl: 0)],
            activeSensorID: "session", sensorStartDate: at(-5_000))
        XCTAssertEqual(batch?.readings, [good])
        XCTAssertEqual(batch?.uploadsLateReadings, true)
        XCTAssertNil(phone.importableReadings([good], activeSensorID: "next", sensorStartDate: start))
    }

    func testAManualHandoverStartsAboveEveryNumberAndTheIPhoneContinuesAboveIt() throws {
        for returnsToAutomatic in [true, false] {
            now = start
            try? FileManager.default.removeItem(at: directory)
            numbers = Auto.PhoneNumbers(directory: directory)
            sent = []
            stockNumber = 0
            isManual = false
            let phone = phone()
            phone.setOn(true)
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            let mode = try message().mode
            guard case .number(let first) = numbers.next(after: 300, sensorUID: uid, unlockCode: 42, at: at(1)) else { return XCTFail() }
            // The Watch takes over and uses a higher number than the iPhone, which hasn't heard of it.
            let watch = Auto.NumberStore(directory: directory.appendingPathComponent("watch"), sensorUID: uid, unlockCode: 42)
            let anchor = Auto.Anchor(sensorMinute: 5_000, receivedAt: start)
            let odd = try watch.reserve(anchor: anchor, at: at(20), device: .watch).get().number
            XCTAssertGreaterThan(odd, first)

            // The manual handover carries the iPhone's own count.
            isManual = true
            phone.refresh()
            var profile = profile()
            profile.unlockCounter = first
            XCTAssertEqual(profile.startingCounter(reserved: odd), odd)
            XCTAssertEqual(profile.startingCounter(reserved: nil), first)

            // The report that automatic handover stopped must not change the count while it is being handed over.
            let off = try message().mode
            phone.receive(report(off, isEnabled: false, number: odd))
            XCTAssertEqual(stockNumber, 0)
            XCTAssertEqual(numbers.current?.awaitsWatchOff, true)

            // The Watch counts on, and the return gives the iPhone that number.
            let returned = odd + 5
            isManual = false
            now = at(21)
            if returnsToAutomatic {
                phone.refresh()
                guard case .number(let next) = numbers.next(after: returned, sensorUID: uid, unlockCode: 42, at: now) else { return XCTFail() }
                XCTAssertGreaterThan(next, returned)
                XCTAssertEqual(next % 2, 0)
            } else {
                phone.setOn(false)
                phone.receive(report(mode, isEnabled: false, number: returned, revision: off.revision))
                XCTAssertNil(numbers.current)
                XCTAssertEqual(stockNumber, returned)
            }
        }
    }

    func testTheIPhoneLetsGoOnlyWhenItIsSafeAndNotTooOften() throws {
        let phone = phone()
        var pauses: [TimeInterval] = []
        var takenBack = 0
        var glucose: (mgDl: Double, date: Date)? = (120, start)
        phone.letGo = { pauses.append($0) }
        phone.takeBack = { takenBack += 1 }
        phone.latestReading = { glucose }
        phone.lowLimit = { 70 }
        phone.setOn(true)
        let generation = try message().mode.generation
        let ask = Auto.MeetingRequest(generation: generation, isFinished: false)
        XCTAssertEqual(Auto.MeetingRequest.decode(ask.payload), ask)

        phone.receive(ask)
        XCTAssertEqual(pauses, [], "not connected")
        phone.handle(.frame(sensorMinute: 5_000))
        phone.receive(.init(generation: UUID(), isFinished: false))
        XCTAssertEqual(pauses, [], "another sensor")
        glucose = (70, start)
        phone.receive(ask)
        glucose = nil
        phone.receive(ask)
        glucose = (120, at(-7))
        phone.receive(ask)
        XCTAssertEqual(pauses, [], "low, unknown and old glucose")
        glucose = (120, start)
        phone.receive(ask)
        phone.receive(ask)
        XCTAssertEqual(pauses, [90])
        phone.receive(.init(generation: generation, isFinished: true))
        XCTAssertEqual(takenBack, 1)
        now = at(11)
        glucose = (120, now)
        phone.receive(ask)
        XCTAssertEqual(pauses, [90, 90])
        phone.setOn(false)
        now = at(30)
        glucose = (120, now)
        phone.receive(ask)
        XCTAssertEqual(pauses, [90, 90])
    }

    func testTheSettingsForTheWatchContainTheCloudServices() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(3.0, forKey: DirectWatchSettings.revisionKey)
        defaults.nightscoutEnabled = true
        defaults.nightscoutUrl = "https://nightscout.invalid"
        defaults.nightscoutToken = "secret"
        func received() throws -> DirectWatchMessages.GrantRequest.Settings {
            let sent = DirectWatchSingleLinkPhoneCoordinator.makeSettings(
                alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), defaults: defaults,
                phoneSyncDisabled: false, watchCollectionAdjustment: nil)
            return try JSONDecoder().decode(DirectWatchMessages.GrantRequest.Settings.self,
                                            from: DirectWatchConfigurationSender.encoder().encode(sent))
        }
        XCTAssertFalse(try received().nightscout.enabled)
        XCTAssertNil(try received().credentials)
        defaults.set(true, forKey: DirectWatchUploadSettings.enabledKey)
        XCTAssertTrue(try received().isValid)
        XCTAssertTrue(try received().nightscout.enabled)
        XCTAssertEqual(try received().credentials?.token, "secret")
        XCTAssertNotNil(try received().dexcomShare)
    }

    func testTheStatusSaysWhoHasTheSensorAndWhatIsWrong() throws {
        let phone = phone()
        XCTAssertTrue(phone.isAvailable)
        XCTAssertNil(phone.status)
        phone.setOn(true)
        let mode = try message().mode
        XCTAssertEqual(phone.status, .noAnswer)
        phone.receive(report(mode, isEnabled: true, state: .notMet))
        XCTAssertEqual(phone.status, .notMet)
        phone.receive(report(mode, isEnabled: true))
        XCTAssertEqual(phone.status, .searching)
        phone.handle(.frame(sensorMinute: 5_000))
        XCTAssertEqual(phone.status, .phoneHasSensor)
        phone.handle(.disconnected(""))
        phone.receive(report(mode, isEnabled: true, state: .holding))
        XCTAssertEqual(phone.status, .watchHasSensor)
        phone.receive(report(mode, isEnabled: true, version: Auto.version - 1))
        XCTAssertEqual(phone.status, .otherVersion)
        phone.receive(report(mode, isEnabled: false))
        XCTAssertEqual(phone.status, .watchStopped)
        isManual = true
        phone.refresh()
        XCTAssertEqual(phone.status, .manual)
        isManual = false
        sensor = .unavailable
        phone.refresh()
        XCTAssertEqual(phone.status, .noSensor)
        XCTAssertTrue(phone.isAvailable)
        phone.setOn(false)
        XCTAssertEqual(phone.status, .turningOff)
        XCTAssertFalse(phone.isAvailable)
        phone.receive(report(mode, isEnabled: false, revision: try message().mode.revision))
        XCTAssertNil(phone.status)
    }

    func testTheExportedLogShowsBothSidesWithTheIPhonesNumbers() {
        let phone = phone()
        phone.setOn(true)
        phone.handle(.unlock(10_002, previous: 10_000))
        phone.handle(.frame(sensorMinute: 5_001))
        let text = log()
        XCTAssertTrue(text.hasPrefix("watch\n--- iPhone side of the automatic handover, handover version \(Auto.version), app "))
        XCTAssertTrue(text.contains("sending unlock number 10002 (previous 10000)"))
        XCTAssertTrue(text.contains("the iPhone has the sensor, sensor minute 5001"))
    }
}
