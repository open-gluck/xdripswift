import CoreData
import XCTest
@testable import xdrip

/// Both devices upload to one server, with their real upload code. The iPhone imports the readings with its real import.
@MainActor
final class DirectWatchAutoHandoverUploadTests: XCTestCase {
    private static let keys: [UserDefaults.Key] = [
        .nightscoutEnabled, .nightscoutUrl, .nightscoutPort, .nightscoutAPIKey, .nightscoutToken, .isMaster, .masterUploadDataToNightscout,
        .timeStampLatestNSUploadedBgReadingToNightscout, .nightscoutUseSchedule, .nightscoutSchedule, .storeFrequentReadingsInNightscout,
        .uploadReadingstoDexcomShare, .dexcomShareAccountName, .dexcomSharePassword, .dexcomShareUploadSerialNumber, .useUSDexcomShareurl,
        .dexcomShareUploadUseSchedule, .timeStampLatestDexcomShareUploadedBgReading, .transmitterTypeAsString, .useFiveMinuteReadings,
        .fiveMinuteReadingsStartTimeStamp, .postProcessingStartTimeStamp, .postProcessingSourceContextIdentifier, .activeSensorStartDate,
        .enableAdjustment, .enableGlucoseAdjustment, .enableCurveAdjustment, .enableSmoothing, .enableLatestReadingSmoothing
    ]
    private static let otherKeys = [
        NightscoutSyncManager.historicalBgQueueKey, "dexcomShareDirectWatchBackfillReceipts", "pendingHealthKitReplacements",
        DirectWatchUploadSettings.enabledKey, DirectWatchUploadSettings.enabledSinceKey, DirectWatchUploadSettings.nightscoutEnabledSinceKey,
        DirectWatchUploadSettings.dexcomShareEnabledSinceKey, DirectWatchSettings.revisionKey
    ]

    private let defaults = UserDefaults.standard
    private var saved: [(String, Any?)] = []
    private var directory: URL!
    private var watchDirectory: URL!
    private var core: CoreDataManager!
    private var sensor: Sensor!
    private var accessor: BgReadingsAccessor!
    private var nightscout: NightscoutSyncManager!
    private var share: DexcomShareUploadManager!
    private var phone: RootApplicationCoordinator!
    private var now = Date()

    // The parts of the Watch's collector that matter here.
    private var watch: DirectWatchUploadCoordinator!
    private var spacing: DirectWatchUploadSpacing?
    private var readings: [DirectWatchBgReading] = []
    private var pending: Set<String> = []

    override func setUp() async throws {
        now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 5).rounded())
        saved = (Self.keys.map(\.rawValue) + Self.otherKeys).map { ($0, defaults.object(forKey: $0)) }
        saved.forEach { defaults.removeObject(forKey: $0.0) }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        watchDirectory = directory
        URLProtocol.registerClass(StubServer.self)
        StubServer.reset()

        defaults.isMaster = true
        defaults.cgmTransmitterTypeAsString = CGMTransmitterType.Libre2.rawValue
        defaults.masterUploadDataToNightscout = true
        defaults.nightscoutUrl = "https://first.invalid"
        defaults.nightscoutAPIKey = "test"
        defaults.nightscoutEnabled = true
        defaults.uploadReadingstoDexcomShare = true
        defaults.dexcomShareAccountName = "test-\(UUID().uuidString)"
        defaults.dexcomSharePassword = "test"
        defaults.dexcomShareUploadSerialNumber = "AB12345678"
        defaults.set(true, forKey: DirectWatchUploadSettings.enabledKey)
        for key in Self.otherKeys where key.hasSuffix("EnabledSince") { defaults.set(Date.distantPast, forKey: key) }
        defaults.set(5.0, forKey: DirectWatchSettings.revisionKey)
        // The iPhone's last own reading is a bit older than those of the Watch.
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(8 * 24 * 60)

        core = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        sensor = Sensor(startDate: minutesAgo(9 * 24 * 60), nsManagedObjectContext: core.mainManagedObjectContext)
        XCTAssertTrue(core.saveChangesSynchronously())
        accessor = BgReadingsAccessor(coreDataManager: core)
        startPhone()
        startWatch()
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(StubServer.self)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.nightscout", kSecAttrAccount: "https://first.invalid"] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "xdrip.directWatch.nightscout", kSecAttrAccount: "https://second.invalid"] as CFDictionary)
        (phone, nightscout, share, watch) = (nil, nil, nil, nil)
        saved.forEach { defaults.set($0.1, forKey: $0.0) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func minutesAgo(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    // MARK: - Devices

    private func startPhone() {
        nightscout = NightscoutSyncManager(coreDataManager: core, messageHandler: nil)
        share = DexcomShareUploadManager(bgReadingsAccessor: accessor, messageHandler: nil)
        phone = RootApplicationCoordinator(importingWith: core, activeSensor: sensor, nightscout: nightscout, dexcomShare: share,
                                           postProcessing: BgPostProcessingManager(coreDataManager: core, nightscoutSyncManager: nightscout, healthKitManager: nil,
                                                                                   readSavedWatchCollectionHandover: { nil }))
    }

    /// A Watch and an iPhone without any readings.
    private func startOver() throws {
        StubServer.reset()
        rows().forEach(core.mainManagedObjectContext.delete)
        XCTAssertTrue(core.saveChangesSynchronously())
        (readings, pending) = ([], [])
        defaults.removeObject(forKey: "dexcomShareDirectWatchBackfillReceipts")
        watchDirectory = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: watchDirectory, withIntermediateDirectories: true)
        startWatch()
    }

    private func startWatch() {
        watch = DirectWatchUploadCoordinator(nightscoutUploader: .init(directory: watchDirectory, send: StubServer.fromWatch),
                                             dexcomShareUploader: .init(directory: watchDirectory, send: StubServer.fromWatch))
        sendSettings()
        watch.reconcileStagedReadings(in: readings)
    }

    /// The iPhone's current settings reach the Watch.
    private func sendSettings() {
        DirectWatchSettings.advanceRevision()
        var settings = DirectWatchSingleLinkPhoneCoordinator.makeSettings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil),
                                                                          phoneSyncDisabled: false, watchCollectionAdjustment: nil)
        settings.uploadSpacing = DirectWatchSingleLinkPhoneCoordinator.uploadSpacing()
        XCTAssertTrue(settings.isValid)
        spacing = settings.uploadSpacing
        watch.receiveSingleLinkUploadConfiguration(settings, grantSaved: true)
    }

    private func collect(_ minutes: Double, isHistory: Bool = false, isReachable: Bool = false) {
        var reading = DirectWatchBgReading(id: "test-\(minutes)", physicalSensorSessionId: "session", timeStamp: minutesAgo(minutes), mgDl: 100,
                                           overlapWindow: 30, watchCollectedAt: minutesAgo(minutes), watchBackfilled: isHistory, isAutomatic: true)
        let leftOut = watch.stageAutomaticReading(reading, alongside: readings, phoneReachable: isReachable, services: [.nightscout, .dexcomShare], spacing: spacing)
        (reading.watchNightscoutOwned, reading.watchDexcomShareOwned) = (leftOut.nightscout, leftOut.dexcomShare)
        readings.append(reading)
        readings.sort { $0.timeStamp > $1.timeStamp }
        pending.insert(reading.id)
        watch.reconcileStagedReadings(in: [reading])
        watch.retryPendingUploads()
    }

    private func nextBatch() -> Data? {
        let batch = DirectWatchSingleLinkPolicy.pendingSyncBatch(readings, pendingIDs: pending, deferredIDs: [], preferredSensorID: nil, now: Date())
        return batch.isEmpty ? nil : DirectWatchBgReading.encodeSyncBatch(batch.map { watch.forPhone($0) })
    }

    private func importOnPhone(_ data: Data) throws -> [String] {
        importOnPhone(try JSONDecoder().decode([DirectWatchBgReading].self, from: data))
    }

    private func importOnPhone(_ readings: [DirectWatchBgReading]) -> [String] {
        let batch = DirectWatchImportBatch(readings: readings,
                                           source: .init(transmitterType: .Libre2, deviceName: "test"), historyOnly: false)
        return phone.persistWatchReadings(batch, sensor: sensor, coreDataManager: core, bgReadingsAccessor: accessor)
    }

    private func confirm(_ ids: [String]) {
        pending.subtract(ids)
        watch.giveBack(Set(ids))
    }

    private func syncAll() async throws {
        while let batch = nextBatch() {
            let ids = try importOnPhone(batch)
            XCTAssertFalse(ids.isEmpty)
            guard !ids.isEmpty else { return }
            confirm(ids)
        }
        try await settle()
    }

    /// The iPhone's next own reading starts its normal uploads.
    private func phoneUploads() async throws {
        nightscout.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
        share.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: nil)
        try await settle()
    }

    /// Until nothing was requested for a while.
    private func settle() async throws {
        var (last, quiet) = (-1, 0)
        for _ in 0..<600 where quiet < 6 {
            try await Task.sleep(for: .milliseconds(50))
            quiet = StubServer.requests == last && !watch.isUploading ? quiet + 1 : 0
            last = StubServer.requests
        }
    }

    private func watchUploads() async throws {
        watch.retryPendingUploads()
        try await settle()
    }

    private func minutes(_ dates: some Sequence<Date>) -> [Double] { dates.map { now.timeIntervalSince($0) / 60 }.sorted() }

    private func assertServer(_ expected: [Double], shareExpected: [Double]? = nil, line: UInt = #line) {
        XCTAssertEqual(minutes(StubServer.nightscout.keys), expected.sorted(), "Nightscout", line: line)
        XCTAssertEqual(minutes(StubServer.share), (shareExpected ?? expected).sorted(), "Dexcom Share", line: line)
    }

    // MARK: - Tests

    func testWhatTheWatchSentIsNotSentAgain() async throws {
        for minute in stride(from: 30.0, through: 5, by: -5) { collect(minute) }
        try await watchUploads()
        assertServer([5, 10, 15, 20, 25, 30])
        try await syncAll()
        try await phoneUploads()
        assertServer([5, 10, 15, 20, 25, 30])
        XCTAssertEqual(StubServer.nightscoutPosts.count, 6)
        XCTAssertEqual(StubServer.sharePosts.count, 6)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount + watch.dexcomShareUploader.pendingCount, 0)
    }

    func testTheIPhoneSendsWhatTheWatchCouldNotSend() async throws {
        StubServer.mode = .down
        for minute in stride(from: 40.0, through: 1, by: -1) { collect(minute) }
        try await watchUploads()
        assertServer([])
        // The iPhone has already uploaded a newer reading of its own.
        defaults.timeStampLatestNightscoutUploadedBgReading = now
        defaults.timeStampLatestDexcomShareUploadedBgReading = now
        StubServer.mode = .up
        try await syncAll()
        assertServer([5, 10, 15, 20, 25, 30, 35, 40])
        XCTAssertTrue(StubServer.nightscoutPosts.flatMap { $0 }.allSatisfy { !$0.hasID }, "another _id would be refused for an entry of the Watch")
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 8)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount + watch.dexcomShareUploader.pendingCount, 0)
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 8)
    }

    func testALostAnswerLosesNoReading() async throws {
        StubServer.mode = .answerLost
        collect(20)
        try await watchUploads()
        assertServer([20])
        StubServer.mode = .down
        collect(15)
        collect(10)
        try await watchUploads()
        StubServer.mode = .up
        try await syncAll()
        // One of the three is a duplicate for Dexcom Share, which refuses the whole request.
        assertServer([10, 15, 20])
    }

    func testAConfirmationThatCrossesTheUpload() async throws {
        StubServer.holdsWatch = true
        collect(10)
        for _ in 0..<40 where StubServer.held < 2 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(StubServer.held, 2)
        let ids = try importOnPhone(try XCTUnwrap(nextBatch()))
        confirm(ids)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 0)
        StubServer.holdsWatch = false
        try await settle()
        try await phoneUploads()
        assertServer([10])
        XCTAssertFalse(watch.nightscoutUploader.isUploading)
    }

    func testAnUploadIsNotLostByACrashOfTheIPhone() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        let data = try XCTUnwrap(nextBatch())
        // It stored one row and ended before it queued the upload. The Watch got no answer.
        let row = BgReading(timeStamp: minutesAgo(30), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                            nsManagedObjectContext: core.mainManagedObjectContext)
        row.calculatedValue = 100
        row.id = BgReading.automaticWatchIDPrefix + row.id
        row.valueIsFromWatch = true
        row.watchReceivedAt = Date()
        row.phoneCollectedLive = false
        XCTAssertTrue(core.saveChangesSynchronously())
        startPhone()
        XCTAssertEqual(try importOnPhone(data).count, 2)
        try await settle()
        // It ended again, after everything was queued and before the Watch heard of it.
        startPhone()
        StubServer.mode = .up
        XCTAssertEqual(try importOnPhone(data).count, 2)
        try await phoneUploads()
        assertServer([20, 30])
        confirm(readings.map(\.id))
        try await watchUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.flatMap { $0 }.count, 2)
    }

    func testAReadingIsNotConfirmedWhenItsUploadsCouldNotBeTakenOver() async throws {
        StubServer.mode = .down
        collect(20)
        let batch = DirectWatchImportBatch(readings: try JSONDecoder().decode([DirectWatchBgReading].self, from: XCTUnwrap(nextBatch())),
                                           source: .init(transmitterType: .Libre2, deviceName: "test"), historyOnly: false)
        XCTAssertTrue(phone.persistWatchReadings(batch, sensor: sensor, coreDataManager: core, bgReadingsAccessor: accessor, fetchForUploads: { _ in nil }).isEmpty)
        StubServer.mode = .up
        try await syncAll()
        try await phoneUploads()
        assertServer([20])
    }

    func testTheIPhoneUsesItsOwnCurrentSettings() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        StubServer.mode = .up
        // Turned off meanwhile.
        defaults.nightscoutEnabled = false
        defaults.uploadReadingstoDexcomShare = false
        try await syncAll()
        try await phoneUploads()
        assertServer([])
        // On again, but outside the schedule.
        defaults.nightscoutUseSchedule = true
        defaults.nightscoutSchedule = "0"
        defaults.nightscoutEnabled = true
        try await phoneUploads()
        assertServer([])
        defaults.nightscoutUseSchedule = false
        defaults.uploadReadingstoDexcomShare = true
        try await phoneUploads()
        assertServer([20, 30])
    }

    func testAChangedAddressGetsTheReadings() async throws {
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        StubServer.mode = .up
        StubServer.forget()
        defaults.nightscoutUrl = "https://second.invalid"
        try await settle()
        try await syncAll()
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [20, 30])
        XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
    }

    /// The Watch hears of the new address before the iPhone has its readings.
    func testNothingGoesToTheOldAddressAfterAChange() async throws {
        collect(40)
        try await settle()
        assertServer([40])
        StubServer.mode = .down
        for minute in [30.0, 20] { collect(minute) }
        try await watchUploads()
        defaults.nightscoutUrl = "https://second.invalid"
        let account = defaults.dexcomShareAccountName
        defaults.dexcomShareAccountName = "other-\(UUID().uuidString)"
        try await settle()
        StubServer.reset()
        sendSettings()
        try await watchUploads()
        assertServer([])
        XCTAssertEqual(StubServer.requests, 0)
        let batch = try JSONDecoder().decode([DirectWatchBgReading].self, from: XCTUnwrap(nextBatch()))
        XCTAssertTrue(batch.allSatisfy { $0.watchNightscoutOwned != true && $0.watchDexcomShareOwned != true }, "also not the one the old address got")
        try await syncAll()
        try await phoneUploads()
        assertServer([20, 30, 40])
        XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
        XCTAssertNotEqual(defaults.dexcomShareAccountName, account)
    }

    /// The Watch asks the old address whether it has the reading, and the change arrives during that request.
    func testAnAddressThatChangesDuringARequest() async throws {
        StubServer.mode = .down
        collect(30)
        try await watchUploads()
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 1)
        StubServer.mode = .up
        StubServer.holdsWatchReads = true
        // Settings that change something make it try again.
        defaults.nightscoutAPIKey = "changed"
        sendSettings()
        for _ in 0..<40 where StubServer.held < 1 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertGreaterThan(StubServer.held, 0)
        defaults.nightscoutUrl = "https://second.invalid"
        sendSettings()
        StubServer.holdsWatchReads = false
        try await watchUploads()
        XCTAssertTrue(StubServer.nightscoutPosts.isEmpty)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 0)
    }

    private func rows() -> [BgReading] {
        accessor.getBgReadings(from: minutesAgo(8 * 24 * 60), to: now.addingTimeInterval(1), on: core.mainManagedObjectContext, includingSuppressed: true)
    }

    private func ownRow(_ minutes: Double, isLive: Bool = true) -> BgReading {
        let row = BgReading(timeStamp: minutesAgo(minutes), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                            nsManagedObjectContext: core.mainManagedObjectContext)
        row.calculatedValue = 100
        row.phoneCollectedLive = NSNumber(value: isLive)
        return row
    }

    /// The Watch chose with the setting it had. The iPhone uses its own, whether or not the Watch has heard of it.
    func testAChangedUploadIntervalWhileApart() async throws {
        for (before, watchHears) in [(false, false), (false, true), (true, false), (true, true)] {
            try startOver()
            defaults.storeFrequentReadingsInNightscout = before
            sendSettings()
            for minute in stride(from: 40.0, through: 21, by: -1) { collect(minute) }
            try await watchUploads()
            let sentByWatch = minutes(StubServer.nightscout.keys)
            XCTAssertEqual(sentByWatch.count, before ? 20 : 4)
            StubServer.mode = .down
            for minute in stride(from: 20.0, through: 1, by: -1) { collect(minute) }
            defaults.storeFrequentReadingsInNightscout = !before
            if watchHears { sendSettings() }
            StubServer.mode = .up
            try await syncAll()
            try await phoneUploads()
            let all = Array(stride(from: 1.0, through: 40, by: 1))
            assertServer(before ? [1, 6, 11, 16].map { 17 - $0 } + sentByWatch : all, shareExpected: Array(stride(from: 5.0, through: 40, by: 5)))
        }
    }

    /// The confirmation was lost, so the Watch sends the same readings again, also ones that were left out.
    func testTheSameBatchAgainUploadsNothingMore() async throws {
        StubServer.mode = .down
        for minute in stride(from: 40.0, through: 1, by: -1) { collect(minute) }
        let data = try XCTUnwrap(nextBatch())
        StubServer.mode = .up
        XCTAssertFalse(try importOnPhone(data).isEmpty)
        try await phoneUploads()
        let sent = minutes(StubServer.nightscout.keys)
        XCTAssertFalse(sent.isEmpty)
        XCTAssertEqual(rows().filter(\.watchNightscoutOwned).count, sent.count)
        XCTAssertEqual(rows().filter(\.watchDexcomShareOwned).count, StubServer.share.count)
        let posts = (StubServer.nightscoutPosts.count, StubServer.sharePosts.count)
        startPhone()
        XCTAssertFalse(try importOnPhone(data).isEmpty)
        try await phoneUploads()
        XCTAssertEqual(StubServer.nightscoutPosts.count, posts.0)
        XCTAssertEqual(StubServer.sharePosts.count, posts.1)
    }

    /// Once queued and not sent, once sent. The new address has nothing in both cases.
    func testAChangedAddressAfterTheIPhoneTookOver() async throws {
        for wasSent in [false, true] {
            StubServer.reset()
            defaults.nightscoutUrl = "https://first.invalid"
            defaults.dexcomShareAccountName = "first-\(UUID().uuidString)"
            try await settle()
            try startOver()
            StubServer.mode = .down
            for minute in stride(from: 30.0, through: 1, by: -1) { collect(minute) }
            StubServer.mode = wasSent ? .up : .down
            try await syncAll()
            try await phoneUploads()
            assertServer(wasSent ? [5, 10, 15, 20, 25, 30] : [])
            StubServer.reset()
            defaults.nightscoutUrl = "https://second.invalid"
            defaults.dexcomShareAccountName = "second-\(UUID().uuidString)"
            try await settle()
            try await phoneUploads()
            assertServer([5, 10, 15, 20, 25, 30])
            XCTAssertEqual(StubServer.nightscoutHosts, ["second.invalid"])
        }
    }

    /// Smoothing or an adjustment changes values that Nightscout has, from either device. It doesn't add the ones left out.
    func testLaterChangesReachNightscout() async throws {
        for minute in stride(from: 20.0, through: 11, by: -1) { collect(minute) }
        try await watchUploads()
        StubServer.mode = .down
        for minute in stride(from: 10.0, through: 1, by: -1) { collect(minute) }
        StubServer.mode = .up
        try await syncAll()
        assertServer([5, 10, 15, 20])
        let stored = rows()
        for row in stored {
            row.watchAdjustedValue = 100
            row.adjustedValue = 150
        }
        nightscout.replaceBgReadingsInNightscout(bgReadings: stored)
        try await settle()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [5, 10, 15, 20])
        XCTAssertEqual(StubServer.nightscout.values.compactMap { ($0.json["sgv"] as? NSNumber)?.intValue }, [150, 150, 150, 150])
        // A manual handover: the Watch delivers its own adjusted value.
        let manual = ownRow(50)
        manual.valueIsFromWatch = true
        manual.watchNightscoutOwned = true
        manual.watchAdjustedValue = 100
        nightscout.replaceBgReadingsInNightscout(bgReadings: [manual])
        try await phoneUploads()
        XCTAssertFalse(StubServer.nightscout.keys.contains(minutesAgo(50)))
    }

    /// The history is rebuilt with five-minute readings, and shows other ones than Nightscout has.
    func testARebuiltHistoryReplacesWhatWasSent() async throws {
        for minute in stride(from: 20.0, through: 1, by: -1) { collect(minute) }
        try await watchUploads()
        try await syncAll()
        assertServer([5, 10, 15, 20])
        let shown: Set<Double> = [3, 8, 13, 18]
        let stored = rows()
        for row in stored { row.isSuppressedByFiveMinuteCadence = !shown.contains(minutes([row.timeStamp])[0]) }
        nightscout.replaceBgReadingsInNightscout(bgReadings: stored.filter { !$0.isSuppressedByFiveMinuteCadence },
                                                 bgReadingsToDelete: stored.filter(\.isSuppressedByFiveMinuteCadence))
        try await settle()
        XCTAssertTrue(shown.isSubset(of: minutes(StubServer.nightscout.keys)))
        XCTAssertEqual(Set(minutes(rows().filter(\.watchNightscoutOwned).map(\.timeStamp))), shown, "the others were deleted")
    }

    /// Without the mode, every upload is the same as before: one request, and a duplicate counts as accepted.
    func testOtherReadingsAreUploadedAsBefore() async throws {
        for kind in ["iPhone", "manual", "recovered"] {
            try startOver()
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(60)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
            if kind == "manual" {
                XCTAssertEqual(importOnPhone([30.0, 20, 10].map {
                    DirectWatchBgReading(id: "manual-\($0)", physicalSensorSessionId: "session", timeStamp: minutesAgo($0), mgDl: 100,
                                         overlapWindow: 30, watchCollectedAt: minutesAgo($0))
                }).count, 3)
                XCTAssertTrue(rows().allSatisfy { !$0.isAutomaticWatchReading && $0.valueIsFromWatch })
            } else {
                for minute in [30.0, 20, 10] { _ = ownRow(minute, isLive: kind == "iPhone") }
                XCTAssertTrue(core.saveChangesSynchronously())
            }
            // The import starts the uploads itself.
            if kind == "manual" { try await settle() } else { try await phoneUploads() }
            XCTAssertEqual(StubServer.nightscoutPosts.map(\.count), [3], kind)
            XCTAssertTrue(StubServer.nightscoutPosts.flatMap { $0 }.allSatisfy(\.hasID), kind)
            XCTAssertEqual(StubServer.sharePosts.map(\.count), [3], kind)
            // The answer was lost: Dexcom Share refuses the whole request.
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
            defaults.removeObject(forKey: "dexcomShareDirectWatchBackfillReceipts")
            try await phoneUploads()
            XCTAssertEqual(StubServer.sharePosts.map(\.count), [3, 3], kind)
        }
    }

    /// The iPhone recovered a reading itself, then the Watch delivers its live copy of the same minute. It stays the iPhone's.
    func testAReadingTheIPhoneRecoveredFirst() async throws {
        for watchSent in [true, false] {
            try startOver()
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(60)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(60)
            let row = ownRow(20.1, isLive: false)
            XCTAssertTrue(core.saveChangesSynchronously())
            StubServer.mode = watchSent ? .up : .down
            collect(20)
            try await watchUploads()
            StubServer.mode = .up
            try await syncAll()
            try await phoneUploads()
            XCTAssertFalse(row.isAutomaticWatchReading)
            for dates in [Array(StubServer.nightscout.keys), Array(StubServer.share)] {
                XCTAssertEqual(minutes(dates).map { ($0 * 10).rounded() / 10 }, [watchSent ? 20 : 20.1], "once, by one of them")
            }
        }
    }

    /// The iPhone stores a reading each minute, but uploads one in five. The last ones before the Watch took over were not sent.
    func testNoGapAfterTheLastUploadOfTheIPhone() async throws {
        for minute in stride(from: 80.0, through: 61, by: -1) { _ = ownRow(minute) }
        XCTAssertTrue(core.saveChangesSynchronously())
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(64)
        defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(64)
        StubServer.mode = .down
        for minute in stride(from: 60.0, through: 41, by: -1) { collect(minute) }
        StubServer.mode = .up
        try await syncAll()
        assertServer([44, 49, 54, 59])
    }

    func testTheSpacingBetweenAutomaticAndOtherReadings() {
        func row(_ minutes: Double, isAutomatic: Bool = true, isSent: Bool = false, isHidden: Bool = false) -> BgReading {
            let row = ownRow(minutes)
            if isAutomatic { row.id = BgReading.automaticWatchIDPrefix + row.id }
            row.watchNightscoutOwned = isSent
            row.isSuppressedByFiveMinuteCadence = isHidden
            return row
        }
        func chosen(_ readings: [BgReading], near others: [BgReading] = [], taken: Set<Date> = []) -> [Double] {
            minutes(BgReading.automaticReadingsToUpload(readings, among: readings + others, sent: \.watchNightscoutOwned, taken: taken, minutesApart: 4.75).map(\.timeStamp))
        }
        let ten = (1...10).map { row(Double($0)) }
        XCTAssertEqual(chosen(ten), [5, 10])
        XCTAssertEqual(chosen(ten, near: [row(12, isSent: true)]), [2, 7])
        XCTAssertEqual(chosen(ten, near: [row(12, isSent: true, isHidden: true)]), [2, 7], "Nightscout has it")
        XCTAssertEqual(chosen(ten, near: [row(12, isAutomatic: false), row(11.5)]), [5, 10], "not known to be sent")
        XCTAssertEqual(chosen(ten, near: [row(8, isSent: true)]), [3], "9 and 10 are just before it")
        XCTAssertEqual(chosen(ten, taken: [minutesAgo(5)]), [10])
        XCTAssertEqual(chosen([row(3, isAutomatic: false), row(9, isHidden: true), row(20, isSent: true)]), [])
    }

    func testTwoDaysWithoutTheIPhone() async throws {
        StubServer.mode = .down
        for minute in stride(from: 2 * 24 * 60.0, through: 5, by: -5) { collect(minute) }
        try await watchUploads()
        StubServer.mode = .up
        defaults.timeStampLatestNightscoutUploadedBgReading = now
        defaults.timeStampLatestDexcomShareUploadedBgReading = now
        try await syncAll()
        try await phoneUploads()
        assertServer(Array(stride(from: 5.0, through: 2 * 24 * 60, by: 5)), shareExpected: Array(stride(from: 5.0, through: 475, by: 5)))
    }

    /// The Watch sends the first half, and the iPhone the rest, with readings of its own just before.
    func testTheFiveMinuteSettingAcrossBothDevices() async throws {
        for useFiveMinutes in [false, true] {
            StubServer.reset()
            defaults.useFiveMinuteReadings = useFiveMinutes
            sendSettings()
            (readings, pending) = ([], [])
            let offset = useFiveMinutes ? 0.0 : 200
            for minute in 91...93 {
                let row = BgReading(timeStamp: minutesAgo(Double(minute) + offset), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                                    nsManagedObjectContext: core.mainManagedObjectContext)
                row.calculatedValue = 100
                row.phoneCollectedLive = true
                row.isSuppressedByFiveMinuteCadence = useFiveMinutes && minute != 92
            }
            XCTAssertTrue(core.saveChangesSynchronously())
            defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(91 + offset)
            defaults.timeStampLatestDexcomShareUploadedBgReading = minutesAgo(91 + offset)
            for minute in stride(from: 90.0, through: 46, by: -1) { collect(minute + offset) }
            try await watchUploads()
            StubServer.mode = .down
            for minute in stride(from: 45.0, through: 1, by: -1) { collect(minute + offset) }
            try await watchUploads()
            StubServer.mode = .up
            try await syncAll()
            try await phoneUploads()
            for (name, dates) in [("Nightscout", minutes(StubServer.nightscout.keys)), ("Dexcom Share", minutes(StubServer.share))] {
                let gaps = zip(dates.dropFirst(), dates).map { $0 - $1 }
                XCTAssertGreaterThan(dates.count, 14, name)
                XCTAssertTrue(gaps.allSatisfy { (4.75...9.75).contains($0) }, "\(name), five minutes \(useFiveMinutes): \(dates)")
            }
        }
    }

    /// The newest reading often arrives first, through another channel. What is already shown stays, also after older ones arrive.
    func testVisibleReadingsStayVisibleWhenOlderOnesArrive() async throws {
        defaults.useFiveMinuteReadings = true
        sendSettings()
        StubServer.mode = .down
        for minute in stride(from: 60.0, through: 1, by: -1) { collect(minute) }
        func visible() -> [Double] {
            minutes(accessor.getBgReadings(from: minutesAgo(70), to: now, on: core.mainManagedObjectContext).map(\.timeStamp))
        }
        for newest in [["test-1.0"], ["test-14.0", "test-13.0"]] {
            let first = readings.filter { newest.contains($0.id) }.map { watch.forPhone($0) }
            confirm(try importOnPhone(try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(first))))
        }
        let before = visible()
        XCTAssertEqual(before, [1, 14])
        StubServer.mode = .up
        try await syncAll()
        try await phoneUploads()
        let after = visible()
        XCTAssertTrue(Set(after).isSuperset(of: before), "\(after)")
        XCTAssertTrue(zip(after.dropFirst(), after).allSatisfy { (4.75...9.75).contains($0 - $1) }, "\(after)")
        assertServer(after)
    }

    func testReadingsAreHeldBackWhileTheIPhoneAnswers() async throws {
        collect(10, isReachable: true)
        try await settle()
        XCTAssertEqual(StubServer.requests, 0)
        XCTAssertEqual(watch.nightscoutUploader.pendingCount, 1, "it is only later, in case the iPhone doesn't answer")
        try await syncAll()
        assertServer([10])
        XCTAssertTrue(StubServer.nightscoutPosts.flatMap { $0 }.allSatisfy { !$0.hasID }, "sent by the iPhone")
    }

    /// Both devices recover the same minutes with other times. The Watch never sends its copy, and the iPhone keeps its own.
    func testHistoryIsOnlyUploadedByTheIPhone() async throws {
        let own = BgReading(timeStamp: minutesAgo(20.1), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                            nsManagedObjectContext: core.mainManagedObjectContext)
        own.calculatedValue = 100
        own.phoneCollectedLive = false
        XCTAssertTrue(core.saveChangesSynchronously())
        for minute in [30.0, 20] { collect(minute, isHistory: true) }
        try await watchUploads()
        XCTAssertEqual(StubServer.requests, 0)
        try await syncAll()
        try await phoneUploads()
        XCTAssertFalse(own.watchNightscoutOwned)
        XCTAssertEqual(minutes(StubServer.nightscout.keys).map { ($0 * 10).rounded() / 10 }, [20.1, 30])
    }

    /// Without the mode, the queue holds and sends what it did before.
    func testOtherQueuedReadingsAreUnchanged() async throws {
        defaults.timeStampLatestNightscoutUploadedBgReading = minutesAgo(20)
        let rows = [30.0, 10].map { minute -> BgReading in
            let row = BgReading(timeStamp: minutesAgo(minute), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                                nsManagedObjectContext: core.mainManagedObjectContext)
            row.calculatedValue = 100
            return row
        }
        nightscout.uploadRecoveredDexcomReadings(rows)
        let queue = try XCTUnwrap(defaults.dictionary(forKey: NightscoutSyncManager.historicalBgQueueKey)?["entries"] as? [[String: Any]])
        XCTAssertTrue(queue.allSatisfy { Set($0.keys) == ["timestamp", "payload", "obeysUploadSchedule"] })
        try await settle()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [30], "the newer one waits for the normal upload")
        XCTAssertTrue(rows.allSatisfy { !$0.watchNightscoutOwned })
        try await phoneUploads()
        XCTAssertEqual(minutes(StubServer.nightscout.keys), [10, 30])
        XCTAssertTrue(try XCTUnwrap(StubServer.nightscoutPosts.first { $0.contains { $0.date == minutesAgo(10) } }).allSatisfy(\.hasID), "the normal upload")
    }

    func testAppleHealthOnlyQueuesWhatItsNormalStorageHasPassed() throws {
        let key = UserDefaults.Key.timeStampLatestHealthKitStoreBgReading.rawValue
        let before = defaults.object(forKey: key)
        defer { defaults.set(before, forKey: key) }
        let rows = (0..<20).map { index -> BgReading in
            let row = BgReading(timeStamp: minutesAgo(Double(index)), sensor: sensor, calibration: nil, rawData: 100, deviceName: "test",
                                nsManagedObjectContext: core.mainManagedObjectContext)
            row.calculatedValue = 100
            return row
        }
        defaults.timeStampLatestHealthKitStoreBgReading = nil
        let manager = HealthKitManager(coreDataManager: core)
        manager.takeOverWatchReadings(rows)
        XCTAssertNil(defaults.dictionary(forKey: "pendingHealthKitReplacements"))
        defaults.timeStampLatestHealthKitStoreBgReading = minutesAgo(9.5)
        manager.takeOverWatchReadings(rows)
        let queued = try XCTUnwrap(defaults.dictionary(forKey: "pendingHealthKitReplacements"))
        XCTAssertEqual(Set(queued.keys), Set([rows[10].id, rows[15].id]))
        // Sent again alone, or arriving later: next to one that waits.
        manager.takeOverWatchReadings([rows[12]])
        manager.takeOverWatchReadings([rows[10]])
        XCTAssertEqual(Set(try XCTUnwrap(defaults.dictionary(forKey: "pendingHealthKitReplacements")).keys), Set(queued.keys))
        // Two batches that overlap choose the same readings.
        defaults.removeObject(forKey: "pendingHealthKitReplacements")
        let overlapping = HealthKitManager(coreDataManager: core)
        overlapping.takeOverWatchReadings(Array(rows[11...]))
        overlapping.takeOverWatchReadings(Array(rows[10...]))
        XCTAssertEqual(Set(try XCTUnwrap(defaults.dictionary(forKey: "pendingHealthKitReplacements")).keys), Set([rows[11].id, rows[16].id]))
        let stored = [(id: rows[10].id, date: rows[10].timeStamp)]
        XCTAssertFalse(HealthKitManager.hasRoom(id: rows[12].id, date: rows[12].timeStamp, among: stored))
        XCTAssertTrue(HealthKitManager.hasRoom(id: rows[10].id, date: rows[10].timeStamp, among: stored), "its value can change")
        XCTAssertTrue(HealthKitManager.hasRoom(id: rows[15].id, date: rows[15].timeStamp, among: stored))
        XCTAssertTrue(HealthKitManager.hasRoom(id: rows[12].id, date: rows[12].timeStamp, among: stored, deleting: [rows[10].id]), "it is being removed")
    }
}

/// One server for both devices. It keeps one Nightscout entry per time and type, and refuses another `_id` for it. Dexcom
/// Share refuses a whole request when it has one of its readings. That is the worst case, the real answer is not known.
private final class StubServer: URLProtocol {
    enum Mode { case up, down, answerLost }
    typealias Entry = (date: Date, hasID: Bool)

    private struct State {
        var mode = Mode.up
        var requests = 0
        var nightscout: [Date: (id: String?, json: [String: Any])] = [:]
        var nightscoutPosts: [[Entry]] = []
        var hosts: Set<String> = []
        var share: Set<Date> = []
        var sharePosts: [[Date]] = []
        var holdsWatch = false
        var holdsWatchReads = false
        var held = 0
    }
    private static let lock = NSLock()
    private static var state = State()

    static func reset() { lock.withLock { state = State() } }
    static func forget() { lock.withLock { (state.nightscoutPosts, state.hosts) = ([], []) } }
    static var mode: Mode { get { lock.withLock { state.mode } } set { lock.withLock { state.mode = newValue } } }
    static var holdsWatch: Bool { get { lock.withLock { state.holdsWatch } } set { lock.withLock { state.holdsWatch = newValue } } }
    static var holdsWatchReads: Bool { get { lock.withLock { state.holdsWatchReads } } set { lock.withLock { state.holdsWatchReads = newValue } } }
    static var held: Int { lock.withLock { state.held } }
    static var requests: Int { lock.withLock { state.requests } }
    static var nightscout: [Date: (id: String?, json: [String: Any])] { lock.withLock { state.nightscout } }
    static var nightscoutPosts: [[Entry]] { lock.withLock { state.nightscoutPosts } }
    static var nightscoutHosts: Set<String> { lock.withLock { state.hosts } }
    static var share: Set<Date> { lock.withLock { state.share } }
    static var sharePosts: [[Date]] { lock.withLock { state.sharePosts } }

    @MainActor static func fromWatch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        if request.httpMethod == "POST", holdsWatch {
            lock.withLock { state.held += 1 }
            while holdsWatch { try await Task.sleep(for: .milliseconds(20)) }
        }
        if request.httpMethod == "GET", holdsWatchReads {
            lock.withLock { state.held += 1 }
            while holdsWatchReads { try await Task.sleep(for: .milliseconds(20)) }
        }
        guard let (status, data) = answer(request, body: request.httpBody ?? Data()) else { throw URLError(.networkConnectionLost) }
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    /// Nil when the answer is lost.
    private static func answer(_ request: URLRequest, body: Data) -> (Int, Data)? {
        lock.withLock {
            let path = request.url?.path ?? ""
            let isEntries = path.contains("entries")
            let isShare = path.contains("ShareWebServices")
            guard isEntries || isShare else { return (200, Data("[]".utf8)) }
            state.requests += 1
            guard state.mode != .down else { return nil }
            if isShare { return answerShare(path, body) }
            guard request.httpMethod == "POST" else {
                if state.mode == .answerLost { return nil }
                return (200, (try? JSONSerialization.data(withJSONObject: state.nightscout.values.map(\.json))) ?? Data())
            }
            let entries = ((try? JSONSerialization.jsonObject(with: body)) as? [[String: Any]] ?? []).filter { $0["type"] as? String == "sgv" }
            guard !entries.isEmpty else { return (200, Data("[]".utf8)) }
            state.hosts.insert(request.url?.host ?? "")
            state.nightscoutPosts.append(entries.compactMap { entry in date(entry).map { ($0, entry["_id"] != nil) } })
            for entry in entries {
                guard let date = date(entry) else { continue }
                let id = entry["_id"] as? String
                if let old = state.nightscout[date], let id, old.id != id { return (500, Data()) }
                state.nightscout[date] = (id ?? state.nightscout[date]?.id, entry)
            }
            return state.mode == .answerLost ? nil : (200, body)
        }
    }

    private static func date(_ entry: [String: Any]) -> Date? {
        (entry["date"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
    }

    private static func answerShare(_ path: String, _ body: Data) -> (Int, Data)? {
        guard path.contains("PostReceiverEgvRecords") else { return (200, Data("\"\(UUID().uuidString)\"".utf8)) }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let dates = (json?["Egvs"] as? [[String: Any]] ?? []).compactMap { entry -> Date? in
            (entry["ST"] as? String).flatMap { Double($0.filter(\.isNumber)) }.map { Date(timeIntervalSince1970: $0 / 1000) }
        }
        state.sharePosts.append(dates)
        guard state.share.isDisjoint(with: dates) else { return (500, Data(#"{"Code":"DuplicateEgvPosted"}"#.utf8)) }
        state.share.formUnion(dates)
        return state.mode == .answerLost ? nil : (200, Data())
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".invalid") == true || request.url?.path.contains("ShareWebServices") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer.prefix(count)) }
            stream.close()
        }
        guard let (status, body) = Self.answer(request, body: data) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
