import CoreData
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
    private var hasOtherSetup = false
    private var settings = Data([1])
    private var sent: [[String: Any]] = []
    private var stockNumber: UInt16 = 0
    private var canSend = true

    override func setUp() async throws {
        now = start
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        numbers = Auto.PhoneNumbers(directory: directory)
        sensor = .ready(profile())
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func profile(uid: Data? = nil, session: String = "session", watch: String = "watch") -> DirectWatchLibre2Profile {
        .init(binding: .init(watchID: watch, deviceID: "TESTSERIAL", sensorSessionID: session), sensorStartDate: at(-5_000),
              sensorUID: uid ?? self.uid, patchInfo: Data(repeating: 1, count: 6), advertisementName: "ABBOTTTESTSERIAL", unlockCode: 42,
              unlockCounter: 0, nonFixedSlopeEnabled: false, webOOPEnabled: true,
              parameters: Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 0, offset_offset: 0,
                  isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "TESTSERIAL"))
    }

    private func phone() -> DirectWatchAutoHandoverPhone {
        let phone = DirectWatchAutoHandoverPhone(directory: directory, numbers: numbers, now: { [unowned self] in self.now })
        phone.readSensor = { [unowned self] in self.sensor }
        phone.isManualHandoverActive = { [unowned self] in self.isManual }
        phone.hasOtherSetup = { [unowned self] in self.hasOtherSetup }
        phone.isLinkEnabled = { true }
        phone.readSettings = { [unowned self] in self.settings }
        phone.send = { [unowned self] in
            if self.canSend { self.sent.append($0) }
            return self.canSend
        }
        phone.raiseStockNumber = { [unowned self] number, uid in
            if case .ready(let profile) = self.sensor, profile.sensorUID != uid { return }
            self.stockNumber = max(self.stockNumber, number)
        }
        phone.readStockNumber = { [unowned self] _, _ in self.stockNumber }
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
        XCTAssertTrue(phone.replyPayload(to: nil).isEmpty)
        XCTAssertNil(phone.sort([], activeSensorID: "session").active)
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
            numbers.readingAccepted(sensorUID: uid, at: now)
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
        XCTAssertFalse(relaunched.replyPayload(to: nil).isEmpty)
        XCTAssertEqual(try message().mode, off)
        // The Watch was here in this same minute, with a higher number.
        XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(300)), .refused(.minuteAlreadyUsed))
        XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(301)), .number(10_602))
        relaunched.receive(report(off, isEnabled: true, number: 10_603))
        XCTAssertEqual(numbers.current?.awaitsWatchOff, true)
        relaunched.receive(report(off, isEnabled: false, number: 10_603))
        XCTAssertNil(numbers.current)
        XCTAssertEqual(stockNumber, 10_603)
        XCTAssertTrue(relaunched.replyPayload(to: nil).isEmpty)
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
                  overlapWindow: 30, watchCollectedAt: at(minutes), isAutomatic: true)
        }
        var manual = reading(profile.readingIDPrefix + "5006", minutes: 6)
        manual.isAutomatic = nil
        XCTAssertNil(phone.sort([manual], activeSensorID: "session").active)
        let good = reading(profile.readingIDPrefix + "5005")
        let batch = phone.sort(
            [good, reading("other:5005"), reading(profile.readingIDPrefix + "5005", session: "other"),
             reading(profile.readingIDPrefix + "5020", minutes: 20), reading(profile.readingIDPrefix + "5005", mgDl: 0)],
            activeSensorID: "session").active
        XCTAssertEqual(batch?.readings, [good])
        // Before the start of the active sensor: refused, or the Watch would send it forever. A future one can still become right.
        phone.readSensorTime = { _ in (self.at(5.5), nil) }
        let future = reading(profile.readingIDPrefix + "5020", minutes: 20)
        let sorted = phone.sort([good, future], activeSensorID: "session")
        XCTAssertNil(sorted.active)
        XCTAssertEqual(sorted.refused, [good.id])
        now = at(20)
        XCTAssertEqual(phone.sort([good, future], activeSensorID: "session").active?.readings, [future])
        phone.readSensorTime = { _ in (.distantPast, nil) }
        XCTAssertNil(phone.sort([good], activeSensorID: "next").active)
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
        var isConnected = false
        var answers: [Auto.MeetingRefusal] = []
        phone.letGo = { if isConnected { pauses.append($0) }; return isConnected }
        phone.sendLive = { answers += Auto.MeetingAnswer.decode($0).map { [$0.refusal] } ?? [] }
        phone.takeBack = { takenBack += 1 }
        phone.latestReading = { glucose }
        phone.lowLimit = { 70 }
        phone.setOn(true)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
        let generation = try message().mode.generation
        let ask = Auto.MeetingRequest(generation: generation, isFinished: false)
        XCTAssertEqual(Auto.MeetingRequest.decode(ask.payload), ask)

        phone.receive(ask)
        XCTAssertEqual(pauses, [], "not connected")
        isConnected = true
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
        // The Watch hears each reason. A try without a connection doesn't count.
        XCTAssertEqual(answers, [.notConnected, .glucoseIsLow, .noRecentReading, .noRecentReading, .tooSoon])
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

    func testADexcomSetupOnTheWatchKeepsTheModeOffAndIsShown() {
        hasOtherSetup = true
        let phone = phone()
        phone.setOn(true)
        XCTAssertEqual(phone.status, .otherSetup)
        XCTAssertFalse(phone.isActive)
        XCTAssertTrue(sent.isEmpty)
        hasOtherSetup = false
        phone.refresh()
        XCTAssertTrue(phone.isActive)
        XCTAssertEqual(sent.count, 1)
    }

    func testImportedReadingsAreWrittenDownWithoutTheirValues() {
        let phone = phone()
        phone.readingsImported([])
        phone.readingsImported((0..<3).map {
            DirectWatchBgReading(id: "\($0)", physicalSensorSessionId: "session", timeStamp: at(Double($0)), mgDl: 123, overlapWindow: 30,
                                 watchCollectedAt: at(3), isAutomatic: true)
        })
        let lines = String(decoding: phone.journal.appended(to: Data()), as: UTF8.self).split(separator: "\n").filter { $0.contains("readings of the Watch") }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.contains("saved 3 readings of the Watch, measured \(at(0).ISO8601Format()) to \(at(2).ISO8601Format())") == true)
    }

    func testAnotherWatchGetsItsOwnGeneration() throws {
        let phone = phone()
        phone.setOn(true)
        let first = try message().mode
        sensor = .ready(profile(watch: "other"))
        phone.refresh()
        XCTAssertNotEqual(try message().mode.generation, first.generation)
        phone.receive(report(first, isEnabled: false, number: 12_345))
        XCTAssertNil(phone.watchReport)
        XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 12_345, "its number still counts")
    }

    func testAMessageThatCouldNotBeSentIsSentLater() throws {
        canSend = false
        let phone = phone()
        phone.setOn(true)
        XCTAssertTrue(sent.isEmpty)
        canSend = true
        phone.refresh()
        XCTAssertEqual(sent.count, 1)
        XCTAssertNotNil(sent[0][Auto.PhoneMessage.settingsKey])
    }

    func testOffIsRepeatedUntilTheWatchConfirmsAlsoAfterARelaunch() throws {
        phone().setOn(true)
        let on = try message().mode
        canSend = false
        phone().setOn(false)
        canSend = true
        sent = []
        let relaunched = phone()
        relaunched.refresh()
        let off = try message().mode
        XCTAssertFalse(off.isEnabled)
        relaunched.refresh()
        XCTAssertEqual(sent.count, 1)
        now = at(16)
        relaunched.refresh()
        XCTAssertEqual(sent.count, 2)
        relaunched.receive(report(off, isEnabled: false))
        now = at(40)
        relaunched.refresh()
        XCTAssertEqual(sent.count, 2)
        // A Watch that still follows an older generation is told, too.
        let old = Auto.Mode(generation: UUID(), revision: on.revision, isEnabled: true, sensorUID: uid, profile: Data())
        relaunched.receive(report(old, isEnabled: true, number: 10_777))
        XCTAssertEqual(sent.count, 3)
        XCTAssertFalse(try message().mode.isEnabled)
        XCTAssertEqual(stockNumber, 10_777)
    }

    func testOffIsNotClaimedWhenItCannotBeSaved() throws {
        let phone = phone()
        phone.setOn(true)
        let url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)
        XCTAssertFalse(phone.setOn(false))
        XCTAssertTrue(phone.isOn && phone.isActive)
        XCTAssertEqual(sent.count, 1)
    }

    func testAnIPhoneThatLostItsStateTurnsTheWatchOff() throws {
        let phone = phone()
        let unknown = Auto.Mode(generation: UUID(), revision: at(100).timeIntervalSince1970, isEnabled: true, sensorUID: uid, profile: Data())
        phone.receive(report(unknown, isEnabled: true, number: 10_401))
        let off = try message().mode
        XCTAssertFalse(off.isEnabled)
        XCTAssertEqual(off.generation, unknown.generation)
        XCTAssertGreaterThan(off.revision, unknown.revision)
        XCTAssertEqual(stockNumber, 10_401)
    }

    func testRefusalsAreLoggedOnceAndAreNotNews() throws {
        let phone = phone()
        phone.setOn(true)
        sent = []
        for _ in 0..<5 { phone.handle(.refused(.minuteAlreadyUsed)); phone.handle(.disconnected("")) }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(log().components(separatedBy: "NO UNLOCK").count, 2)
        phone.handle(.unlock(10_002, previous: 10_000))
        phone.handle(.disconnected(""))
        XCTAssertEqual(sent.count, 1)
    }

    func testAnUnreadableNumberFileContinuesWithTheSavedMode() throws {
        phone().setOn(true)
        try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone-numbers.json"))
        numbers = Auto.PhoneNumbers(directory: directory)
        XCTAssertTrue(numbers.needsRecovery)
        _ = phone()
        XCTAssertFalse(numbers.needsRecovery)
        XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, at: at(5)), .number(10_010))
    }

    /// For example a launch before the first unlock. The good file must not be replaced by an empty state.
    func testAStateThatCannotBeReadNowChangesNothing() throws {
        phone().setOn(true)
        let mode = try message().mode
        let url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        let logURL = directory.appendingPathComponent("direct-watch-auto-phone.log")
        let data = try Data(contentsOf: url)
        try setReadable(false, url)
        try setReadable(false, logURL)
        sent = []
        let relaunched = phone()
        relaunched.refresh()
        relaunched.sensorWasScanned()
        relaunched.handle(.frame(sensorMinute: 5_000))
        relaunched.receive(report(mode, isEnabled: true))
        relaunched.receive(.init(generation: mode.generation, isFinished: false))
        XCTAssertFalse(relaunched.setOn(true))
        XCTAssertTrue(relaunched.replyPayload(to: nil).isEmpty)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNotNil(numbers.current)
        XCTAssertEqual(numbers.current?.awaitsWatchOff, false)

        try setReadable(true, url)
        try setReadable(true, logURL)
        XCTAssertEqual(try Data(contentsOf: url), data)
        relaunched.receive(report(mode, isEnabled: true))
        XCTAssertTrue(relaunched.isOn && relaunched.isActive)
        XCTAssertNotNil(relaunched.watchReport)
        XCTAssertTrue(log().contains("turned on by the user"), "the earlier lines are kept")
        XCTAssertTrue(log().contains("can't be read yet"))
    }

    func testTheWholeStateOfTheIPhoneSurvivesARelaunch() throws {
        let first = phone()
        first.setOn(true)
        first.receive(report(try message().mode, isEnabled: true, state: .holding))
        let relaunched = phone()
        XCTAssertTrue(relaunched.isOn && relaunched.isActive)
        XCTAssertEqual(relaunched.watchReport, first.watchReport)
        XCTAssertNotNil(relaunched.watchReport)
        XCTAssertEqual(Auto.PhoneMessage.decode(relaunched.replyPayload(to: nil))?.mode, try message().mode)
    }

    // MARK: - The way of a reading

    /// From the sensor to the iPhone, over each step that writes or reads it: stored by the Watch, relaunched, sent, accepted, acknowledged.
    func testAReadingOfTheWatchReachesTheIPhone() throws {
        let phone = phone()
        phone.setOn(true)
        phone.handle(.frame(sensorMinute: 5_000))

        let radio = SimulatedRadio()
        let watch = DirectWatchAutoHandoverController(directory: directory.appendingPathComponent("watch"), now: { [unowned self] in self.now }) { _, _, _ in radio }
        var collected: [DirectWatchBgReading] = []
        watch.deliver = { reading, episode in
            var reading = reading
            reading.collectionSessionId = episode
            collected.append(reading)
            return true
        }
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: now)
        numbers.readingAccepted(sensorUID: uid, at: now)
        watch.receive(try XCTUnwrap(Auto.PhoneMessage.decode(phone.replyPayload(to: nil))), settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false), knownPeripheralID: UUID(), isAllowed: true)
        let profile = try XCTUnwrap(watch.profile)
        now = at(3)
        radio.onEvent?(.connected)
        radio.onEvent?(.numberReserved(10_007, previous: 0))
        for (minute, isBackfill) in [(3.0, false), (2, true)] {
            radio.onEvent?(.sample(.init(id: profile.readingIDPrefix + "\(5_000 + Int(minute))", physicalSensorSessionId: profile.physicalSensorSessionId,
                timeStamp: at(minute), mgDl: 100, overlapWindow: 30, watchCollectedAt: now, watchBackfilled: isBackfill)))
        }
        radio.onEvent?(.frameFinished)
        XCTAssertEqual(collected.count, 2)

        // The Watch app ends and starts again.
        let url = directory.appendingPathComponent("readings.json")
        try DirectWatchSettings.writeJSONAtomically(collected, to: url)
        let stored = try JSONDecoder().decode([DirectWatchBgReading].self, from: Data(contentsOf: url))
        XCTAssertEqual(stored, collected)
        var pending = Set(DirectWatchCollectionSession.readingsWithinSessions(stored, sessions: []).map(\.id))
        func batch() -> [DirectWatchBgReading] {
            Array(DirectWatchSingleLinkPolicy.pendingSyncBatch(stored, pendingIDs: pending, deferredIDs: [],
                                                               preferredSensorID: profile.physicalSensorSessionId, now: now))
        }
        let data = try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(batch()))
        let received = try JSONDecoder().decode([DirectWatchBgReading].self, from: data)
        let accepted = try XCTUnwrap(phone.sort(received, activeSensorID: "session").active)
        XCTAssertEqual(accepted.readings, stored)
        XCTAssertTrue(accepted.readings.allSatisfy { $0.isAutomatic == true }, "that decides on the late upload")
        pending.subtract(accepted.readings.map(\.id))
        XCTAssertTrue(batch().isEmpty)
    }

    // MARK: - Earlier sensors

    func testTheLastReadingsOfAnEarlierSensorAreStillAccepted() throws {
        let first = phone()
        first.setOn(true)
        let old = profile()
        let otherUID = Data(repeating: 9, count: 8)
        sensor = .ready(profile(uid: otherUID, session: "next"))
        first.refresh()
        let phone = phone()
        func reading(_ prefix: String, _ session: String, minute: Int = 5_003, mgDl: Double = 100, isAutomatic: Bool? = true) -> DirectWatchBgReading {
            .init(id: prefix + "\(minute)", physicalSensorSessionId: session, timeStamp: at(-3), mgDl: mgDl, overlapWindow: 30,
                  watchCollectedAt: at(-3), isAutomatic: isAutomatic)
        }
        let good = reading(old.readingIDPrefix, old.physicalSensorSessionId)
        let bad = reading(old.readingIDPrefix, old.physicalSensorSessionId, minute: 5_004, mgDl: -1)
        let unknown = reading("libre2:00:", "libre2:00:other")
        let manual = reading("libre2:01:", "libre2:01:other", isAutomatic: nil)
        let all = [good, bad, unknown, manual]
        XCTAssertNil(phone.sort(all, activeSensorID: "next").active)
        let earlier = phone.sort(all, activeSensorID: "next").earlier
        XCTAssertEqual(earlier.map(\.sensorID), ["session"])
        XCTAssertEqual(earlier.first?.readings, [good])
        XCTAssertEqual(Set(phone.sort(all, activeSensorID: "next").refused), [bad.id, unknown.id])
        XCTAssertTrue(phone.sort(all, activeSensorID: "session").earlier.isEmpty)
        // A reading that is only too new can still be right.
        XCTAssertTrue(phone.sort([.init(id: old.readingIDPrefix + "5009", physicalSensorSessionId: old.physicalSensorSessionId,
                                                   timeStamp: at(600), mgDl: 100, overlapWindow: 30, isAutomatic: true)], activeSensorID: "next").refused.isEmpty)
        // The sensor ended a moment before this reading, was deleted, or can't be looked up now.
        phone.readSensorTime = { (self.at(-5_000), $0 == "session" ? self.at(-3.5) : nil) }
        XCTAssertEqual(phone.sort([good], activeSensorID: "next").earlier.count, 1)
        XCTAssertTrue(phone.sort([good], activeSensorID: "next").refused.isEmpty)
        let outside: [(start: Date, end: Date?)?] = [(at(-5_000), at(-5)), (at(-2), nil), nil]
        for sensor in outside {
            phone.readSensorTime = { _ in sensor }
            XCTAssertTrue(phone.sort([good], activeSensorID: "next").earlier.isEmpty)
            XCTAssertEqual(phone.sort([good], activeSensorID: "next").refused, [good.id])
        }
        phone.readSensorTime = { _ in throw CancellationError() }
        XCTAssertTrue(phone.sort([good], activeSensorID: "next").earlier.isEmpty)
        XCTAssertTrue(phone.sort([good], activeSensorID: "next").refused.isEmpty)
        phone.readSensorTime = { _ in (self.at(-5_000), nil) }

        for index in 0..<5 {
            sensor = .ready(profile(uid: otherUID, session: "session \(index)"))
            phone.refresh()
        }
        let last = profile(uid: otherUID, session: "session 1")
        XCTAssertEqual(phone.sort([reading(last.readingIDPrefix, last.physicalSensorSessionId)], activeSensorID: "session 4").earlier.count, 1)
    }

    /// A report of the Watch makes the iPhone keep a mode without a sensor. It must not refuse the readings that follow.
    func testNothingIsRefusedAfterTheStateWasLost() throws {
        let first = phone()
        first.setOn(true)
        let report = report(try message().mode, isEnabled: true)
        let active = profile()
        func reading(_ session: String) -> DirectWatchBgReading {
            .init(id: active.readingIDPrefix + "5003", physicalSensorSessionId: session, timeStamp: at(-3), mgDl: 100, overlapWindow: 30, isAutomatic: true)
        }
        let readings = [reading(active.physicalSensorSessionId), reading("libre2:00:other")]
        try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone.json"))
        let phone = phone()
        phone.receive(report)
        XCTAssertTrue(phone.sort(readings, activeSensorID: "session").refused.isEmpty)
        sensor = .ready(profile(uid: Data(repeating: 9, count: 8), session: "next"))
        phone.setOn(true)
        XCTAssertTrue(phone.sort([readings[0]], activeSensorID: "session").refused.isEmpty, "never the active sensor")
        XCTAssertTrue(phone.sort(readings, activeSensorID: nil).refused.isEmpty)
        XCTAssertEqual(phone.sort([readings[1]], activeSensorID: "session").refused, [readings[1].id])
    }

    func testTheRealBluetoothStateIsSent() throws {
        var isOn: Bool? = false
        let phone = phone()
        phone.readBluetooth = { isOn }
        phone.setOn(true)
        XCTAssertFalse(try message().evidence.isBluetoothOn, "switched off before the mode was on")
        XCTAssertEqual(sent.count, 1)
        phone.handle(.bluetooth(isOn: false))
        XCTAssertEqual(sent.count, 1)
        isOn = true
        phone.handle(.bluetooth(isOn: true))
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(try message().evidence.isBluetoothOn)

        // Just after a launch it isn't known yet.
        isOn = nil
        let relaunched = self.phone()
        relaunched.readBluetooth = { isOn }
        relaunched.refresh()
        let count = sent.count
        isOn = false
        relaunched.handle(.bluetooth(isOn: false))
        XCTAssertEqual(sent.count, count + 1)
        XCTAssertFalse(try message().evidence.isBluetoothOn)
    }

    func testOnlyNewAndReplacedRowsNeedALateUpload() throws {
        let context = try makeContext()
        func reading(isBackfill: Bool = false) -> DirectWatchBgReading {
            .init(id: "1", physicalSensorSessionId: "session", timeStamp: at(1), mgDl: 100, overlapWindow: 30, watchCollectedAt: at(1),
                  watchBackfilled: isBackfill, isAutomatic: true)
        }
        func date(_ reading: DirectWatchBgReading, fromWatch: Bool, live: Bool?) -> Date? {
            let row = BgReading(timeStamp: at(1.1), sensor: nil, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
            row.valueIsFromWatch = fromWatch
            row.phoneCollectedLive = live.map { NSNumber(value: $0) }
            return RootApplicationCoordinator.lateUploadDate(of: reading, existing: row)
        }
        XCTAssertEqual(RootApplicationCoordinator.lateUploadDate(of: reading(), existing: nil), at(1))
        XCTAssertNil(date(reading(), fromWatch: true, live: false), "the same reading again")
        XCTAssertNil(date(reading(), fromWatch: false, live: true))
        XCTAssertNil(date(reading(), fromWatch: false, live: nil))
        XCTAssertNil(date(reading(isBackfill: true), fromWatch: false, live: false))
        XCTAssertEqual(date(reading(), fromWatch: false, live: false), at(1.1))
    }

    private func lateList() -> Auto.LateReadings {
        let list = Auto.LateReadings(key: UUID().uuidString)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: list.key) }
        return list
    }

    func testALateReadingIsSentOnce() {
        let list = lateList()
        list.add([at(-30 * 24 * 60)], at: now)
        XCTAssertTrue(list.dates.isEmpty, "too old")
        list.add([at(-10), at(-5), at(5)], at: now)
        XCTAssertEqual(Auto.LateReadings(key: list.key).dates, [at(-10), at(-5), at(5)], "after a restart")
        XCTAssertTrue(list.skipped(before: nil, at: now).isEmpty, "the first upload takes everything")
        // The normal upload stood at -7 and was sent up to 10. Then another reading arrives.
        let covered = list.covered(after: at(-7), upTo: at(10))
        XCTAssertEqual(covered, [at(-5), at(5)])
        list.add([at(6)], at: now)
        XCTAssertEqual(list.skipped(before: at(-7), at: now), [at(-10)])
        // It failed, so the next one covers all of them.
        XCTAssertEqual(list.covered(after: at(-7), upTo: at(10)), [at(-5), at(5), at(6)])
        // It worked after all.
        list.remove(covered)
        XCTAssertEqual(list.skipped(before: at(10), at: now), [at(-10), at(6)])
        list.remove([at(-10), at(6)])
        XCTAssertNil(UserDefaults.standard.object(forKey: list.key))
        // A service that was off for a long time goes back a week, like its normal upload.
        list.add([at(-10), at(5)], at: now)
        let week = 7 * 24 * 60.0
        XCTAssertEqual(list.skipped(before: at(week + 10), at: at(week)), [at(5)])
        list.add([at(week)], at: at(week))
        XCTAssertEqual(list.dates, [at(5), at(week)])
    }

    /// 40 minutes of readings: the normal upload and the late one together keep the usual spacing.
    func testNoReadingIsUploadedByBothPaths() throws {
        let context = try makeContext()
        let rows = (0..<40).map {
            BgReading(timeStamp: at(Double($0)), sensor: nil, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
        }
        rows.forEach { $0.calculatedValue = 100 }
        for cursor in [-3, 17.5, 40.5] {
            let list = lateList()
            list.add(rows.map(\.timeStamp), at: now)
            let normal = rows.reversed().filter { $0.timeStamp > at(cursor) }
                .filter(minimumTimeBetweenTwoReadingsInMinutes: 4.75, lastConnectionStatusChangeTimeStamp: nil, timeStampLastProcessedBgReading: at(cursor))
            list.remove(list.covered(after: at(cursor), upTo: normal.first?.timeStamp))
            let late = BgReadingsAccessor.lateWatchReadings(in: rows, dates: list.skipped(before: max(at(cursor), normal.first?.timeStamp ?? at(cursor)), at: now),
                                                            minimumMinutes: 4.75) { _ in true }
            XCTAssertTrue(Set(normal.map(\.timeStamp)).isDisjoint(with: late.map(\.timeStamp)))
            XCTAssertTrue((7...9).contains(normal.count + late.count), "\(cursor): \(normal.count) + \(late.count)")
        }
    }

    func testAReadingThatIsNeverSentDoesNotTakeThePlaceOfItsNeighbour() throws {
        let context = try makeContext()
        let rows = (0..<4).map {
            BgReading(timeStamp: at(Double($0)), sensor: nil, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
        }
        rows.forEach { $0.calculatedValue = 100 }
        rows[1].isSuppressedByFiveMinuteCadence = true
        rows[2].calculatedValue = 0
        rows[3].watchNightscoutOwned = true
        let late = BgReadingsAccessor.lateWatchReadings(in: rows, dates: Set(rows.map(\.timeStamp)), minimumMinutes: 4.75) { !$0.watchNightscoutOwned }
        XCTAssertEqual(late.map(\.timeStamp), [at(0)])
    }

    /// An hour of the Watch arrives after its newest reading. Stored: 0, 5 (hidden), 60. New: every minute between them.
    func testLateReadingsFollowTheFiveMinuteSetting() throws {
        let context = try makeContext()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func row(_ minute: Int) -> BgReading {
            BgReading(timeStamp: at(Double(minute)), sensor: nil, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
        }
        let stored = [row(0), row(5), row(60)]
        stored[1].isSuppressedByFiveMinuteCadence = true
        let new = (1..<60).filter { $0 != 5 }.map(row)
        BgPostProcessingManager.hideExtraReadings(new, among: stored + new, defaults: defaults)
        XCTAssertTrue(new.allSatisfy { !$0.isSuppressedByFiveMinuteCadence }, "the setting is off")
        defaults.useFiveMinuteReadings = true
        defaults.fiveMinuteReadingsStartTimeStamp = at(20)
        BgPostProcessingManager.hideExtraReadings(new, among: stored + new, defaults: defaults)
        XCTAssertTrue(new.filter { $0.timeStamp < at(20) }.allSatisfy { !$0.isSuppressedByFiveMinuteCadence }, "from before the setting")
        defaults.fiveMinuteReadingsStartTimeStamp = nil
        new.forEach { $0.isSuppressedByFiveMinuteCadence = false }
        BgPostProcessingManager.hideExtraReadings(new, among: stored + new, defaults: defaults)
        let visible = (stored + new).filter { !$0.isSuppressedByFiveMinuteCadence }.map(\.timeStamp).sorted()
        XCTAssertTrue(zip(visible, visible.dropFirst()).allSatisfy { (285...600).contains($1.timeIntervalSince($0)) }, "\(visible)")
        XCTAssertEqual(stored.map(\.isSuppressedByFiveMinuteCadence), [false, true, false])
    }

    /// The iPhone recovers a reading and sends it to Dexcom Share. Then the Watch delivers its live copy.
    func testARecoveredReadingIsRememberedByDexcomShare() throws {
        let context = try makeContext()
        let row = BgReading(timeStamp: at(1), sensor: nil, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
        row.phoneCollectedLive = false
        XCTAssertTrue(DexcomShareUploadManager.needsReceipt(row))
        row.recordWatchCollection(at: at(2), allowsSharedCollection: false)
        XCTAssertTrue(row.valueIsFromWatch, "the upload behind the last one would take it")
        row.valueIsFromWatch = false
        row.phoneCollectedLive = true
        XCTAssertFalse(DexcomShareUploadManager.needsReceipt(row), "a live reading of the iPhone stays its own")
    }

    /// A late reading arrives while the normal upload of a newer one is running. Each one is sent once, also after a failure.
    @MainActor func testNightscoutGetsEachReadingOnce() async throws {
        let keys: [UserDefaults.Key] = [.nightscoutEnabled, .nightscoutUrl, .nightscoutAPIKey, .isMaster, .masterUploadDataToNightscout,
                                        .timeStampLatestNSUploadedBgReadingToNightscout, .nightscoutUseSchedule, .storeFrequentReadingsInNightscout]
        let defaults = UserDefaults.standard
        let before = keys.map { defaults.object(forKey: $0.rawValue) }
        let list = Auto.LateReadings.nightscout
        let datesBefore = list.dates
        list.remove(datesBefore)
        URLProtocol.registerClass(HeldEntries.self)
        defer {
            URLProtocol.unregisterClass(HeldEntries.self)
            for (key, value) in zip(keys, before) { defaults.set(value, forKey: key.rawValue) }
            list.remove(list.dates)
            list.add(Array(datesBefore))
        }
        let now = Date()
        func minutesAgo(_ minutes: Double) -> Date { Date(timeIntervalSince1970: (now.timeIntervalSince1970 - minutes * 60).rounded()) }
        defaults.isMaster = true
        defaults.masterUploadDataToNightscout = true
        defaults.nightscoutUseSchedule = false
        defaults.storeFrequentReadingsInNightscout = true
        defaults.nightscoutUrl = "https://nightscout.invalid"
        defaults.nightscoutAPIKey = "test"
        defaults.nightscoutEnabled = true
        let store = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let manager = NightscoutSyncManager(coreDataManager: store, messageHandler: nil)
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(30)
        HeldEntries.reset()
        func insert(_ minutes: Double) {
            let row = BgReading(timeStamp: minutesAgo(minutes), sensor: nil, calibration: nil, rawData: 100, deviceName: nil,
                                nsManagedObjectContext: store.mainManagedObjectContext)
            row.calculatedValue = 100
            row.valueIsFromWatch = true
            list.add([row.timeStamp])
        }
        func waitForRequests(_ count: Int) async throws {
            for _ in 0..<100 where HeldEntries.count < count { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(HeldEntries.count, count)
        }
        insert(10)
        manager.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
        try await waitForRequests(1)
        insert(25)
        manager.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
        manager.uploadLateWatchReadings()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(HeldEntries.count, 1, "one at a time")
        // The first fails: the one that waited covers both.
        HeldEntries.answer(500)
        try await waitForRequests(2)
        XCTAssertEqual(list.dates, [minutesAgo(10), minutesAgo(25)])
        insert(20)
        HeldEntries.answer(200)
        // Only the reading that this request didn't contain follows, through the queue for older readings.
        try await waitForRequests(3)
        HeldEntries.answer(200)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(HeldEntries.count, 3)
        XCTAssertEqual(HeldEntries.dates, [[minutesAgo(10)], [minutesAgo(25), minutesAgo(10)], [minutesAgo(20)]])
        XCTAssertTrue(list.dates.isEmpty)
        // While the service is off, the list waits.
        insert(15)
        defaults.nightscoutEnabled = false
        manager.uploadLateWatchReadings()
        XCTAssertEqual(list.dates, [minutesAgo(15)])
    }

    private func makeContext() throws -> NSManagedObjectContext {
        let model = try XCTUnwrap(NSManagedObjectModel.mergedModel(from: [Bundle(for: BgReading.self)]))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil, options: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }

    func testReadingsOfAnEarlierSensorAreStoredOnceWithTheirOwnSensor() throws {
        let context = try makeContext()
        let old = Sensor(startDate: at(-5_000), nsManagedObjectContext: context)
        old.endDate = at(-1)
        _ = Sensor(startDate: at(-1), nsManagedObjectContext: context)
        try context.save()
        var readings = (0..<3).map {
            DirectWatchBgReading(id: "\($0)", physicalSensorSessionId: "session", timeStamp: at(Double($0) - 10), mgDl: 100 + Double($0), overlapWindow: 30,
                                 watchCollectedAt: at(Double($0) - 10), isAutomatic: true)
        }
        func insert() throws -> (confirmed: [String], inserted: [BgReading], rows: [BgReading])? {
            try RootApplicationCoordinator.insertEarlierWatchReadings(readings, sensorID: old.id, deviceName: "device", receivedAt: now, context: context)
        }
        let result = try XCTUnwrap(insert())
        XCTAssertEqual(result.confirmed, ["0", "1", "2"])
        XCTAssertEqual(result.inserted.map(\.calculatedValue), [100, 101, 102])
        XCTAssertTrue(result.inserted.allSatisfy { $0.sensor == old && $0.valueIsFromWatch })
        try context.save()
        // The same batch again is confirmed, but adds nothing.
        readings[0].watchNightscoutOwned = true
        let again = try XCTUnwrap(insert())
        XCTAssertEqual(again.confirmed, ["0", "1", "2"])
        XCTAssertTrue(again.inserted.isEmpty)
        XCTAssertTrue(again.rows[0].watchNightscoutOwned)
        context.delete(old)
        try context.save()
        XCTAssertNil(try RootApplicationCoordinator.insertEarlierWatchReadings(readings, sensorID: "gone", deviceName: "device", receivedAt: now, context: context))
    }

    func testAReplyThatStartsTheModeHasTheAlerts() throws {
        let essentials = Auto.EssentialSettings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), adjustment: nil)
        let phone = phone()
        phone.readEssentials = { essentials }
        phone.setOn(true)
        XCTAssertEqual(Auto.EssentialSettings.decode(phone.replyPayload(to: nil)), essentials)
        XCTAssertNil(Auto.EssentialSettings.decode(try XCTUnwrap(sent.last)), "all settings are in this one")
        let mode = try message().mode
        phone.receive(report(mode, isEnabled: true))
        XCTAssertNil(Auto.EssentialSettings.decode(phone.replyPayload(to: report(mode, isEnabled: true))))
        XCTAssertEqual(Auto.EssentialSettings.decode(phone.replyPayload(to: nil)), essentials, "the Watch lost its state since the last report")

        // Just after a launch the iPhone doesn't know its sensor yet.
        sensor = .unknown
        let relaunched = self.phone()
        relaunched.refresh()
        XCTAssertEqual(Auto.EssentialSettings.decode(relaunched.replyPayload(to: nil)), essentials)
        phone.setOn(false)
        XCTAssertNil(Auto.EssentialSettings.decode(phone.replyPayload(to: nil)))
    }

    func testWithoutTheSensorsAgeThereIsNoMeeting() throws {
        let phone = phone()
        phone.setOn(true)
        phone.latestReading = { (120, self.now) }
        phone.lowLimit = { 80 }
        var pauses = 0
        phone.letGo = { _ in pauses += 1; return true }
        let request = Auto.MeetingRequest(generation: try message().mode.generation, isFinished: false)
        phone.receive(request)
        XCTAssertEqual(pauses, 0)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: now)
        phone.receive(request)
        XCTAssertEqual(pauses, 1)
    }

    // MARK: - Both devices

    @MainActor private final class SimulatedRadio: DirectWatchAutoHandoverRadio {
        var onEvent: ((Auto.RadioEvent) -> Void)?
        var mayUnlock = false
        var anchor = Auto.Anchor(sensorMinute: 0, receivedAt: .distantPast)
        var phoneNumber: UInt16 = 0
        func begin(anchor: Auto.Anchor, phoneNumber: UInt16, mayUnlock: Bool) { (self.anchor, self.phoneNumber, self.mayUnlock) = (anchor, phoneNumber, mayUnlock) }
        func update(anchor: Auto.Anchor, phoneNumber: UInt16) { (self.anchor, self.phoneNumber) = (anchor, phoneNumber) }
        func stopUnlocking() { mayUnlock = false }
        func checkConnection() {}
        func requestConnection(startDelay: Int) {}
        func disconnect() {}
        func end() async {}
    }

    /// The sensor only accepts rising numbers. Messages get lost or arrive late, the sensor and the switch change, and
    /// either app can end at any time, also between saving a number and using it.
    func testNumbersAlwaysRiseWithLostMessagesNewSensorsAndRestarts() async throws {
        for seed in 1...30 as ClosedRange<UInt64> {
            var random = Random(state: seed)
            func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
            now = start
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let watchDirectory = directory.appendingPathComponent("watch")
            numbers = Auto.PhoneNumbers(directory: directory)
            (sent, stockNumber, isManual) = ([], 0, false)
            let name = UUID().uuidString
            let watchDefaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { watchDefaults.removePersistentDomain(forName: name) }
            var currentUID = uid
            var sensorStart = at(-600)
            // Many reconnects before the mode was on: ahead of the sensor's age for hours.
            stockNumber = 2_000
            var highest = stockNumber
            var highestMinute = -1
            var known = (phone: UInt16(0), watch: UInt16(0))
            var lostStockNumber: UInt16?
            var lostWatchNumber: (uid: Data, number: UInt16)?
            var unlocks = (phone: 0, watch: 0)
            sensor = .ready(profile(uid: currentUID))
            var radio: SimulatedRadio?
            func makeWatch() -> DirectWatchAutoHandoverController {
                radio = nil
                let watch = DirectWatchAutoHandoverController(directory: watchDirectory, now: { [unowned self] in self.now }) { _, _, _ in
                    let new = SimulatedRadio()
                    radio = new
                    return new
                }
                watch.launch(isAllowed: true)
                return watch
            }
            var phone = phone()
            var watch = makeWatch()
            func minute() -> Int { Int((now.timeIntervalSince(sensorStart) / 60).rounded()) }
            func use(_ number: UInt16, by device: Auto.Device) {
                // Without a message in between, two devices in the same minute can't know of each other. The sensor refuses that one.
                if number <= highest, minute() == highestMinute { return }
                // Ahead of the sensor's age, only a message can tell a device about the other one's last number.
                if number <= highest, Int(highest) >= minute() * 2 + 1, highest > (device == .phone ? known.phone : known.watch) { return }
                XCTAssertGreaterThan(number, highest, "seed \(seed), \(device), minute \(minute())")
                (highest, highestMinute) = (number, minute())
                if device == .phone { unlocks.phone += 1 } else { unlocks.watch += 1 }
            }
            phone.setOn(true)
            for _ in 0..<600 {
                now += Double.random(in: 20...400, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0...2:
                    let choice = numbers.next(after: stockNumber, sensorUID: currentUID, unlockCode: 42, at: now)
                    guard choice != .refused(.minuteAlreadyUsed) else { break }
                    let number: UInt16
                    switch choice {
                    case .stock: number = stockNumber + 1
                    case .number(let next): number = next
                    case .refused(let refusal): return XCTFail("seed \(seed): \(refusal)")
                    }
                    // Ended after the number was saved in the mode, before the transmitter saved it.
                    if choice != .stock, chance(10) { break }
                    lostStockNumber = choice == .stock ? nil : stockNumber
                    stockNumber = number
                    if chance(10) { break }
                    use(number, by: .phone)
                    guard chance(80) else { break }
                    // Sensors send close to the second on which their minute starts.
                    numbers.frameReceived(sensorMinute: UInt16(minute()), sensorUID: currentUID, at: sensorStart.addingTimeInterval(Double(minute()) * 60))
                    phone.handle(.frame(sensorMinute: UInt16(minute())))
                    phone.handle(.disconnected(""))
                case 3...5:
                    guard let radio, radio.mayUnlock, watch.isEnabled, let mode = watch.saved?.record.mode else { break }
                    let current = watchDefaults.libreSensorUID == mode.sensorUID ? watchDefaults.libreActiveSensorUnlockCount : 0
                    let store = Auto.NumberStore(directory: watchDirectory, sensorUID: mode.sensorUID, unlockCode: 42)
                    guard case .success(let next) = store.reserve(otherKnownNumber: max(current, radio.phoneNumber), anchor: radio.anchor, at: now, device: .watch),
                          !chance(10) else { break }
                    lostWatchNumber = watchDefaults.libreSensorUID == mode.sensorUID ? (mode.sensorUID, watchDefaults.libreActiveSensorUnlockCount) : nil
                    watchDefaults.libreSensorUID = mode.sensorUID
                    watchDefaults.libreActiveSensorUnlockCount = next.number
                    if mode.sensorUID == currentUID { use(next.number, by: .watch) }
                case 6...7:
                    // Any message, so also an old one that arrives late.
                    guard let payload = chance(70) ? sent.last : sent.randomElement(using: &random), let message = Auto.PhoneMessage.decode(payload) else { break }
                    watch.receive(message, settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false), knownPeripheralID: UUID(), isAllowed: true)
                    if message.mode.generation == watch.saved?.record.mode.generation { known.watch = max(known.watch, message.phoneNumber ?? 0) }
                    for _ in 0..<5 { await Task.yield() }
                case 8:
                    if let report = watch.report(from: watchDefaults) {
                        phone.receive(report)
                        if report.sensorUID == currentUID { known.phone = max(known.phone, report.lastNumber) }
                    }
                    if let reply = Auto.PhoneMessage.decode(phone.replyPayload(to: nil)), chance(70) { watch.receive(reply, settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false), knownPeripheralID: UUID(), isAllowed: true) }
                    for _ in 0..<5 { await Task.yield() }
                default:
                    if chance(10) {
                        // A new sensor. The scan resets the stock number.
                        currentUID = Data((0..<8).map { _ in UInt8.random(in: 0...255, using: &random) })
                        sensorStart = now
                        (highest, highestMinute, stockNumber, known) = (0, -1, 0, (0, 0))
                        lostStockNumber = nil
                        sensor = .ready(profile(uid: currentUID, session: UUID().uuidString))
                        phone.sensorWasScanned()
                    } else if chance(30) {
                        phone.setOn(!phone.isOn)
                    } else {
                        phone.refresh()
                    }
                }
                if chance(30) {
                    // Settings that were not written yet are lost. Stock numbers have no other place, so those are kept.
                    if let lost = lostStockNumber, chance(50) { stockNumber = lost }
                    numbers = Auto.PhoneNumbers(directory: directory)
                    phone = self.phone()
                }
                if chance(30) {
                    if watchDefaults.libreSensorUID == lostWatchNumber?.uid, let lost = lostWatchNumber, chance(50) { watchDefaults.libreActiveSensorUnlockCount = lost.number }
                    watch = makeWatch()
                }
            }
            XCTAssertGreaterThan(unlocks.phone, 50)
            XCTAssertGreaterThan(unlocks.watch, 5)
        }
    }
}

/// The same numbers in each run, so that a failure can be repeated.
struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ (state >> 29)) &* 0xBF58_476D_1CE4_E5B9
    }
}

/// Keeps uploads of readings waiting until the test answers them. Everything else gets an empty answer.
private final class HeldEntries: URLProtocol {
    private static let lock = NSLock()
    private static var held: [HeldEntries] = []
    private static var bodies: [[Date]] = []

    static var count: Int { lock.withLock { bodies.count } }
    static var dates: [[Date]] { lock.withLock { bodies } }
    static func reset() { lock.withLock { (held, bodies) = ([], []) } }
    static func answer(_ status: Int) { lock.withLock { held.isEmpty ? nil : held.removeFirst() }?.finish(status) }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "nightscout.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.httpMethod == "POST", request.url?.path.contains("entries") == true else { return finish(200) }
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer.prefix(count)) }
            stream.close()
        }
        let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        guard entries.contains(where: { $0["type"] as? String == "sgv" }) else { return finish(200) }
        let dates = entries.compactMap { ($0["date"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }
        Self.lock.withLock {
            Self.bodies.append(dates)
            Self.held.append(self)
        }
    }
    override func stopLoading() {}

    private func finish(_ status: Int) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
