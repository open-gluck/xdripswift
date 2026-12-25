import XCTest
@testable import xdrip

@MainActor
final class DirectWatchAutoHandoverControllerTests: XCTestCase {
    private typealias Auto = DirectWatchAutoHandover

    private final class Radio: DirectWatchAutoHandoverRadio {
        var onEvent: ((Auto.RadioEvent) -> Void)?
        var requests: [Int] = []
        var began: [Bool] = []
        var disconnects = 0
        var checks = 0
        var ends = 0
        var anchor: Auto.Anchor?
        var onDisconnect: () -> Void = {}
        func begin(anchor: Auto.Anchor, mayUnlock: Bool) { began.append(mayUnlock) }
        func updateAnchor(_ anchor: Auto.Anchor) { self.anchor = anchor }
        func checkConnection() { checks += 1 }
        func requestConnection(startDelay: Int) { requests.append(startDelay) }
        func disconnect() { disconnects += 1; onDisconnect() }
        func end() async { ends += 1 }
    }

    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
    private var now = Date()
    private var directory: URL!
    /// Keeps each controller alive for the whole test, as the app does.
    private var controllers: [DirectWatchAutoHandoverController] = []
    private var radios: [Radio] = []
    private var lines: [String] = []
    private var stored: [(reading: DirectWatchBgReading, episode: UUID)] = []
    private var ended: [UUID] = []
    private var canStore = true
    private var radio: Radio { radios.last! }
    private var stateURL: URL { directory.appendingPathComponent("direct-watch-auto-handover.json") }

    override func setUp() async throws {
        now = start
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func controller() -> DirectWatchAutoHandoverController {
        let controller = DirectWatchAutoHandoverController(directory: directory, now: { [unowned self] in self.now }) { [unowned self] _, _, _ in
            let radio = Radio()
            self.radios.append(radio)
            return radio
        }
        controllers.append(controller)
        controller.log = { [unowned self] in self.lines.append($0) }
        controller.deliver = { [unowned self] in self.stored.append(($0, $1)); return self.canStore }
        controller.onEpisodeEnded = { [unowned self] in self.ended.append($0) }
        return controller
    }

    private func record(peripheralID: UUID? = UUID()) throws -> Auto.WatchRecord {
        let binding = DirectWatchPolicyControls.Binding(watchID: "watch", deviceID: "TESTSERIAL", sensorSessionID: "session")
        let profile = DirectWatchLibre2Profile(
            binding: binding, sensorStartDate: start, sensorUID: uid, patchInfo: Data(repeating: 1, count: 6),
            advertisementName: "ABBOTTTESTSERIAL", unlockCode: 42, unlockCounter: 0, nonFixedSlopeEnabled: false, webOOPEnabled: true,
            parameters: Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 0, offset_offset: 0,
                isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "TESTSERIAL"))
        let mode = Auto.Mode(generation: UUID(), revision: 1, isEnabled: true, sensorUID: uid, profile: try JSONEncoder().encode(profile))
        return .init(mode: mode, peripheralID: peripheralID, anchor: .init(sensorMinute: 5_000, receivedAt: start))
    }

    private func send(_ event: Auto.RadioEvent, _ minutes: Double) { now = at(minutes); radio.onEvent?(event) }

    private func reading(_ minutes: Double, isBackfill: Bool = false) -> DirectWatchBgReading {
        .init(id: "libre2:\(uid.hexEncodedString()):\(5_000 + Int(minutes))", physicalSensorSessionId: "session", timeStamp: at(minutes),
              mgDl: 100, overlapWindow: 30, watchCollectedAt: at(minutes), watchBackfilled: isBackfill)
    }

    private func frame(_ minutes: Double) { send(.sample(reading(minutes)), minutes); send(.frameFinished, minutes) }

    private func connect(_ minutes: Double) {
        send(.connected, minutes)
        send(.numberReserved(1, previous: 0), minutes)
    }

    private func drop(_ minutes: Double) { send(.disconnected(""), minutes); send(.requestNeeded(.disconnected), minutes) }

    private func started() throws -> DirectWatchAutoHandoverController {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try record()))
        send(.bluetooth(isOn: true), 0)
        send(.requestNeeded(.disconnected), 0)
        return controller
    }

    private func savedRecord() throws -> Auto.WatchRecord {
        try XCTUnwrap(Auto.load(DirectWatchAutoHandoverController.Saved.self, from: stateURL)).record
    }

    private func logged(_ text: String) -> Bool { lines.contains { $0.contains(text) } }

    // MARK: - Tests

    func testWaitsTakesOverHoldsAndReleases() throws {
        let controller = try started()
        XCTAssertEqual(radio.requests, [0])
        connect(1)
        XCTAssertFalse(controller.isHolding)
        frame(1)
        XCTAssertTrue(controller.isHolding)
        let episode = try XCTUnwrap(controller.collectingEpisode)
        XCTAssertEqual(stored.map(\.episode), [episode])
        XCTAssertEqual(radio.anchor, .init(sensorMinute: 5_001, receivedAt: at(1)))

        for minute in 2...20 { frame(Double(minute)) }
        XCTAssertEqual(radio.disconnects, 0)
        // The saved state must already carry the delay when the radio disconnects.
        var wasSaved = false
        radio.onDisconnect = { [unowned self] in wasSaved = (try? self.savedRecord().phase) == .released }
        frame(21)
        XCTAssertTrue(wasSaved)
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertEqual(ended, [episode])
        drop(21)
        XCTAssertEqual(radio.requests, [0, 135])
        XCTAssertFalse(controller.isHolding)
        XCTAssertTrue(controller.isEnabled)
    }

    // MARK: Messages from the iPhone

    private func message(_ mode: Auto.Mode, revision: Double? = nil, isEnabled: Bool = true, generation: UUID? = nil, uid: Data? = nil,
                         measuredAt: Date? = nil, readingAt: Date? = nil) -> Auto.PhoneMessage {
        let mode = Auto.Mode(generation: generation ?? mode.generation, revision: revision ?? mode.revision, isEnabled: isEnabled,
                             sensorUID: uid ?? mode.sensorUID, profile: mode.profile)
        return .init(mode: mode, anchor: .init(sensorMinute: 5_000, receivedAt: start),
                     evidence: .init(generation: mode.generation, sensorUID: mode.sensorUID, measuredAt: measuredAt ?? now,
                                     isBluetoothOn: true, isLinkEnabled: true, lastOwnReadingAt: readingAt))
    }

    private func receive(_ message: Auto.PhoneMessage, by controller: DirectWatchAutoHandoverController,
                         settings: DirectWatchAutoHandoverController.Settings? = nil, knownPeripheralID: UUID? = nil, isAllowed: Bool = true) {
        controller.receive(message, settings: settings, knownPeripheralID: knownPeripheralID, isAllowed: isAllowed)
    }

    func testAMessageTurnsTheModeOnAndTheSensorCanBeMetLater() throws {
        let controller = controller()
        let mode = try record().mode
        receive(message(mode), by: controller, isAllowed: false)
        XCTAssertNil(controller.saved)
        receive(message(mode), by: controller, settings: .init(uploadRevision: 7))
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(radios.isEmpty)
        XCTAssertTrue(logged("NOT MET"))
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        receive(message(mode), by: controller, knownPeripheralID: UUID())
        XCTAssertEqual(radio.began, [true])
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
    }

    func testNewsIsAppliedAndLoggedWithItsAge() throws {
        let controller = try started()
        let mode = try savedRecord().mode
        now = at(10)
        receive(message(mode, measuredAt: at(8), readingAt: at(7)), by: controller)
        XCTAssertEqual(try savedRecord().evidence?.lastOwnReadingAt, at(7))
        XCTAssertTrue(logged("iPhone news, 120 s old: Bluetooth on, sensor link on, last own reading 180 s ago"))
        receive(message(mode, measuredAt: at(6), readingAt: at(5)), by: controller)
        XCTAssertEqual(try savedRecord().evidence?.lastOwnReadingAt, at(7))
        XCTAssertEqual(radios.count, 1)
    }

    func testTurningOffFromTheIPhoneStopsAHoldAndIsConfirmedOnlyWhenTheRequestIsGone() async throws {
        let controller = try started()
        let mode = try savedRecord().mode
        connect(1)
        frame(1)
        receive(message(mode, revision: 2, isEnabled: false), by: controller)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(controller.report(lastNumber: 10_003)?.isEnabled, true)
        for _ in 0..<100 where controller.saved?.mayHavePendingRequest == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(radio.ends, 1)
        let report = try XCTUnwrap(controller.report(lastNumber: 10_003))
        XCTAssertFalse(report.isEnabled)
        XCTAssertEqual(report.revision, 2)
        // A delayed older message must not start it again, also after a relaunch.
        receive(message(mode, revision: 1), by: controller)
        let relaunched = self.controller()
        receive(message(mode, revision: 1), by: relaunched)
        XCTAssertFalse(controller.isEnabled || relaunched.isEnabled)
        receive(message(mode, revision: 3), by: relaunched)
        XCTAssertTrue(relaunched.isEnabled)
    }

    func testTurnedOffOnTheWatchStaysOffUntilTheIPhoneTurnsItOnAgain() throws {
        let controller = try started()
        let mode = try savedRecord().mode
        controller.turnOff("manual collection started")
        receive(message(mode), by: controller)
        XCTAssertFalse(controller.isEnabled)
        receive(message(mode, revision: 2), by: controller)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertNotNil(controller.saved?.record.peripheralID)
    }

    func testANewSensorStopsTheOldOneAndMustBeMet() throws {
        let controller = try started()
        connect(1)
        frame(1)
        let old = try savedRecord().mode
        receive(message(old, revision: 2, generation: UUID(), uid: Data([9, 9, 9, 9, 9, 9, 9, 9])), by: controller)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isHolding)
        XCTAssertNil(controller.saved?.record.peripheralID)
        XCTAssertEqual(ended.count, 1)
        XCTAssertNil(radio.onEvent)
        XCTAssertEqual(controller.state, .notMet)
    }

    func testUploadsKeepTheirSettingsAfterTheModeIsOffUntilTheyAreDone() throws {
        let controller = controller()
        receive(message(try record().mode), by: controller, settings: .init(uploadRevision: 7), knownPeripheralID: UUID())
        controller.uploadsFinished()
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        controller.turnOff("test")
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        controller.uploadsFinished()
        XCTAssertNil(controller.saved?.uploadRevision)
    }

    // MARK: Radio

    func testReadingsBetweenReleaseAndDisconnectAreIgnored() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        XCTAssertEqual(radio.disconnects, 1)
        let count = stored.count
        frame(21)
        XCTAssertEqual(stored.count, count)
        XCTAssertFalse(controller.isHolding)
    }

    func testReturnAfterAReleaseLogsTheTimes() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        connect(27)
        XCTAssertTrue(logged("connected, 420 s after the release, delay 135 s, 285 s after its end"))
        frame(27)
        XCTAssertEqual(try savedRecord().failedTries, 1)
        XCTAssertEqual(try savedRecord().costlyReturns, 0)
    }

    func testARelaunchDuringADelayKeepsTheRestOfIt() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        now = at(21)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(radio.began, [true])
        send(.requestNeeded(.connecting), 21)
        XCTAssertEqual(radio.requests, [])
        send(.requestNeeded(.disconnected), 21)
        XCTAssertEqual(radio.requests, [75])
    }

    func testARelaunchBeforeTheDisconnectFinishesTheRelease() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        send(.requestNeeded(.connected), 20)
        XCTAssertEqual(radio.disconnects, 1)
        frame(20.5)
        XCTAssertFalse(relaunched.isHolding)
        drop(20.5)
        XCTAssertEqual(radio.requests, [105])
    }

    func testARelaunchWhileHoldingContinuesTheSameHold() throws {
        let first = try started()
        connect(0)
        frame(0)
        let episode = first.collectingEpisode
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        send(.requestNeeded(.connected), 1)
        send(.stillStreaming, 1)
        frame(1)
        XCTAssertEqual(relaunched.collectingEpisode, episode)
        XCTAssertEqual(radio.disconnects, 0)
    }

    func testASilentLinkFoundAfterARelaunchIsClosed() throws {
        for event in [Auto.RadioEvent.requestNeeded(.connected), .stillStreaming] {
            _ = try started()
            now = at(100)
            let relaunched = controller()
            relaunched.launch(isAllowed: true)
            send(event, 100)
            XCTAssertEqual(try savedRecord().connectedAt, at(100))
            XCTAssertEqual(try savedRecord().earlyConnections, 0)
            now = at(104)
            relaunched.check("test")
            XCTAssertEqual(radio.disconnects, 0)
            now = at(106)
            relaunched.check("test")
            XCTAssertEqual(radio.disconnects, 1)
        }
    }

    func testAHoldThatContinuesAfterARelaunchKeepsItsConnectionTime() throws {
        _ = try started()
        connect(0)
        frame(0)
        now = at(6)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        send(.requestNeeded(.connected), 6)
        XCTAssertEqual(try savedRecord().connectedAt, at(0))
        relaunched.check("test")
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertEqual(try savedRecord().phase, .released)
    }

    func testALostLinkIsRequestedAgainAtOnce() throws {
        let controller = try started()
        connect(0)
        frame(0)
        let episode = controller.collectingEpisode
        drop(3)
        XCTAssertEqual(radio.requests, [0, 0])
        XCTAssertFalse(controller.isHolding)
        connect(5)
        frame(5)
        XCTAssertEqual(controller.collectingEpisode, episode)
    }

    func testThreeConnectionsWithoutAReadingPause() throws {
        _ = try started()
        for minute in 1...3 { connect(Double(minute)); drop(Double(minute)) }
        XCTAssertEqual(radio.requests, [0, 0, 0, 600])
        XCTAssertTrue(logged("WITHOUT A READING"))
    }

    func testARefusedNumberWaitsForTheNextMinuteAndIsNotAFailure() throws {
        _ = try started()
        send(.connected, 1)
        send(.numberRefused(.minuteAlreadyUsed, previous: 10_003), 1)
        drop(1)
        XCTAssertEqual(radio.requests, [0, 30])
        XCTAssertEqual(try savedRecord().connectionsWithoutReading, 0)
        XCTAssertTrue(logged("NO UNLOCK"))
    }

    func testARefusedDelayStopsReleasesInsteadOfLooping() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        send(.failed(", error"), 20)
        send(.requestNeeded(.disconnected), 20)
        XCTAssertEqual(radio.requests, [0, 135, 0])
        connect(21)
        for minute in stride(from: 21.0, through: 81, by: 4) { frame(minute) }
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertTrue(controller.isHolding)
    }

    func testRepeatedFailuresPauseInsteadOfLooping() throws {
        _ = try started()
        for _ in 0..<3 { send(.failed(""), 1); send(.requestNeeded(.disconnected), 1) }
        XCTAssertEqual(radio.requests, [0, 0, 0, 600])
    }

    func testWithoutDelaysAPauseSubmitsNothing() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        send(.failed(""), 20)
        send(.requestNeeded(.disconnected), 20)
        let count = radio.requests.count
        for minute in 21...23 { connect(Double(minute)); drop(Double(minute)) }
        XCTAssertEqual(radio.requests.count, count + 2)
        XCTAssertTrue(logged("NO REQUEST"))
        send(.requestNeeded(.disconnected), 34)
        XCTAssertEqual(radio.requests.count, count + 3)
        controller.turnOff("test ended")
    }

    func testBluetoothOffIsALostLink() throws {
        let controller = try started()
        connect(0)
        frame(0)
        send(.bluetooth(isOn: false), 1)
        XCTAssertFalse(controller.isHolding)
        send(.bluetooth(isOn: true), 2)
        send(.requestNeeded(.disconnected), 2)
        XCTAssertEqual(radio.requests, [0, 0])
        XCTAssertEqual(try savedRecord().connectionsWithoutReading, 0)
    }

    func testAnUnhealthyHoldIsReleasedOnAFrameAndOnAWake() throws {
        for onFrame in [true, false] {
            let controller = try started()
            connect(0)
            frame(0)
            now = at(6)
            if onFrame { frame(6) } else { controller.check("test") }
            XCTAssertEqual(radio.disconnects, 1)
            XCTAssertTrue(logged("UNHEALTHY"))
            drop(6)
            XCTAssertEqual(radio.requests, [0, 135])
            lines = []
        }
        // The late reading was kept.
        XCTAssertEqual(stored.count, 3)
    }

    func testAConnectionThatNeverGivesAReadingIsClosed() throws {
        let controller = try started()
        connect(0)
        now = at(4)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 0)
        now = at(6)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 1)
        drop(6)
        XCTAssertEqual(try savedRecord().connectionsWithoutReading, 1)
    }

    func testHistoryFromBeforeTheTakeoverIsLeftOut() throws {
        _ = try started()
        connect(10)
        send(.sample(reading(10)), 10)
        send(.sample(reading(8, isBackfill: true)), 10)
        send(.frameFinished, 10)
        send(.sample(reading(13)), 13)
        send(.sample(reading(11, isBackfill: true)), 13)
        send(.frameFinished, 13)
        XCTAssertEqual(stored.map(\.reading.timeStamp), [at(10), at(13), at(11)])
    }

    func testTheDecisionIsLoggedOnlyWhenItsReasonChanges() throws {
        _ = try started()
        connect(0)
        for minute in 0...15 { frame(Double(minute)) }
        XCTAssertEqual(lines.filter { $0.contains("keep:") }.count, 1)
    }

    func testAReleaseThatCannotBeSavedIsNotCarriedOut() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 16, by: 4) { frame(minute) }
        // A folder in place of the file makes every write fail.
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL.appendingPathComponent("x"), withIntermediateDirectories: true)
        frame(20)
        XCTAssertEqual(radio.disconnects, 0)
        XCTAssertTrue(controller.isHolding)
        XCTAssertTrue(logged("NOT RELEASED"))
    }

    func testAReadingThatCannotBeStoredTurnsTheModeOff() async throws {
        let controller = try started()
        canStore = false
        connect(0)
        frame(0)
        XCTAssertFalse(controller.isEnabled)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radio.ends, 1)
    }

    func testTurningOffCancelsTheRequest() async throws {
        let controller = try started()
        controller.turnOff("test")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radio.ends, 1)
        XCTAssertEqual(controller.saved?.mayHavePendingRequest, false)
        // Nothing is left to do at the next launch.
        self.controller().launch(isAllowed: true)
        XCTAssertEqual(radios.count, 1)
    }

    func testAnUnfinishedCancellationIsDoneAtTheNextLaunch() async throws {
        let first = controller()
        XCTAssertTrue(first.turnOn(try record()))
        // Bluetooth never became ready before the app ended.
        first.turnOff("test")
        XCTAssertEqual(radio.ends, 0)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(radio.began, [false])
        send(.requestNeeded(.connecting), 1)
        XCTAssertEqual(radio.requests, [])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radio.ends, 1)
        XCTAssertEqual(relaunched.saved?.mayHavePendingRequest, false)
    }

    func testANewGenerationEndsTheOldRadioFirst() async throws {
        let controller = try started()
        XCTAssertTrue(controller.turnOn(try record()))
        XCTAssertEqual(radios.count, 1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radios.count, 2)
        XCTAssertEqual(radios[0].ends, 1)
        XCTAssertNil(radios[0].onEvent)
        XCTAssertEqual(radios[1].began, [true])
        XCTAssertTrue(controller.isEnabled)
    }

    func testAnotherWatchCollectionTurnsTheModeOffAtLaunch() throws {
        _ = try started()
        let relaunched = controller()
        relaunched.launch(isAllowed: false)
        XCTAssertFalse(relaunched.isEnabled)
        XCTAssertEqual(radio.began, [false])
    }

    func testASensorTheWatchHasNotMetIsShown() throws {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try record(peripheralID: nil)))
        XCTAssertTrue(radios.isEmpty)
        XCTAssertEqual(controller.state, .notMet)
        XCTAssertTrue(logged("NOT MET"))
    }

    func testAfterMeetingTheSensorTheIPhoneGoesFirst() throws {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try record(peripheralID: nil)))
        let sensor = try XCTUnwrap(controller.sensorToMeet)
        XCTAssertEqual(sensor.name, "ABBOTTTESTSERIAL")
        controller.sensorMet(UUID(), generation: UUID())
        XCTAssertEqual(controller.state, .notMet)
        let id = UUID()
        controller.sensorMet(id, generation: sensor.generation)
        XCTAssertEqual(controller.state, .waiting)
        XCTAssertNil(controller.sensorToMeet)
        XCTAssertEqual(try savedRecord().peripheralID, id)
        send(.bluetooth(isOn: true), 0)
        send(.requestNeeded(.disconnected), 0)
        XCTAssertEqual(radio.requests, [135])
    }

    func testASensorThatWatchOSForgotCanBeMetAgain() async throws {
        let controller = try started()
        send(.sensorUnknown, 1)
        let sensor = try XCTUnwrap(controller.sensorToMeet)
        controller.sensorMet(UUID(), generation: sensor.generation)
        for _ in 0..<100 where radios.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(radios.count, 2)
        XCTAssertEqual(controller.state, .waiting)
    }

    func testAnUnreadableStateIsOffAndReported() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: stateURL)
        let controller = controller()
        controller.launch(isAllowed: true)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(radios.isEmpty)
        XCTAssertEqual(controller.state, .unreadable)
        XCTAssertTrue(logged("could not be read"))
    }
}
