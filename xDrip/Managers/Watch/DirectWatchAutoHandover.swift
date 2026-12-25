//
//  DirectWatchAutoHandover.swift
//  xdripswift
//

// Decides when the Watch takes a Libre 2 sensor over from the iPhone and when it gives it back, without user action.
// Nothing here uses Bluetooth, timers or messages: the callers save the record first, then act on it.

import Foundation

enum DirectWatchAutoHandover {
    enum Device: UInt16, Codable { case phone = 0, watch = 1 }

    /// Written to the logs of both devices, because the iPhone can reinstall an older Watch app. Raise it when they change.
    static let version = 9

    static var build: String {
        let info = Bundle.main.infoDictionary
        return "handover version \(version), app \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    static func describe(_ error: Error?) -> String {
        (error as NSError?).map { ", error \($0.domain)/\($0.code)" } ?? ""
    }

    /// The last Libre 2 sensor this Watch met. Each device has its own Bluetooth identifier for a sensor.
    struct KnownSensor: Codable, Equatable {
        private static let key = "directWatchAutoKnownSensor"
        /// Where the test version kept it, with more fields.
        private static let oldKey = "handoverSpike.sensor"

        let uid: Data
        let peripheralID: UUID

        static func load(from defaults: UserDefaults = .standard) -> Self? {
            if let data = defaults.data(forKey: key), let sensor = try? JSONDecoder().decode(Self.self, from: data) { return sensor }
            guard let data = defaults.data(forKey: oldKey), let sensor = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
            sensor.save(to: defaults)
            defaults.removeObject(forKey: oldKey)
            return sensor
        }

        func save(to defaults: UserDefaults = .standard) {
            guard let data = try? JSONEncoder().encode(self) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    /// All timings in one place. They are starting values, to be adjusted with real logs.
    enum Limits {
        /// How long the Watch keeps the sensor before a try, by number of failed tries, with recent news from the iPhone.
        static let holdWithEvidence: [TimeInterval] = [10 * 60, 20 * 60, 40 * 60, 60 * 60]
        /// The same without news. WatchConnectivity is unreliable in the background, so silence must not block a try.
        static let holdWithoutEvidence: [TimeInterval] = [20 * 60, 40 * 60, 60 * 60]
        /// The head start the iPhone gets after a release. In tests watchOS connected about 5 minutes after the delay
        /// had ended, so a failed try costs about 7 minutes without readings.
        static let releaseDelay: TimeInterval = 135
        /// News from the iPhone counts as recent for this long after it was written.
        static let evidenceIsRecentFor: TimeInterval = 15 * 60
        /// "The iPhone cannot collect" postpones tries for this long, in case the correction never arrives.
        static let refusalIsRecentFor: TimeInterval = 2 * 60 * 60
        /// A try without news is costly when the Watch comes back later than this after the delay ended, but too soon
        /// to assume that the iPhone had the sensor. In tests, failed tries came back 163 to 286 s after the delay.
        static let costlyReturnAfter: TimeInterval = 2 * 60
        static let maximumCostlyReturns = 2
        /// After that many costly tries without news. The iPhone still gets the sensor back if its news never arrives,
        /// and an absent iPhone costs about 7 minutes of readings in each of these periods.
        static let holdAfterCostlyReturns: TimeInterval = 2 * 60 * 60
        /// Without news, assume the iPhone had the sensor when the Watch was away for longer than this.
        static let assumePhoneCollectedAfter: TimeInterval = 10 * 60
        /// The iPhone must collect for this long before earlier failed tries are forgotten.
        static let sustainedPhoneCollection: TimeInterval = 10 * 60
        /// A Watch that stays connected but handles no reading for this long blocks the iPhone for nothing.
        static let maximumGapWhileConnected: TimeInterval = 5 * 60
        static let maximumConnectionsWithoutReading = 3
        /// A new link that gives no reading within this time is closed before the app is suspended. Nothing may wake it again.
        static let firstReadingWait: TimeInterval = 12
        static let pauseWithoutReading: TimeInterval = 10 * 60
        static let earlyConnectionTolerance: TimeInterval = 5
        static let maximumEarlyConnections = 3
        /// How long the Watch does without delayed requests after they failed, before it tries them again.
        static let delayRetryAfter: TimeInterval = 24 * 60 * 60
        static let clockTolerance: TimeInterval = 60
        /// In sensor minutes, a little more than any Libre 2 lasts. An older sensor means that the clock was changed.
        static let longestSensorLife = 16 * 24 * 60
        /// Only a message written this recently may start the mode again after the Watch lost its saved state.
        static let messageIsFreshFor: TimeInterval = 60
        /// After a refused unlock number the iPhone asks for the sensor again this much later.
        static let refusedReconnectDelay: TimeInterval = 10
        /// Refusals that a new sensor minute doesn't solve. After this many the iPhone asks with a start delay instead, so
        /// that it can sleep in between.
        static let maximumQuickRefusals = 6
        static let lastingRefusalDelay: TimeInterval = 5 * 60
        /// How long the iPhone lets go of a new sensor, so that the Watch can see it once.
        static let meetingPause: TimeInterval = 90
        /// Asking for the sensor again takes a few seconds. The pause ends early while iOS still allows that much time.
        static let reconnectTime: TimeInterval = 10
        /// Shorter than the pause, so that the iPhone's request doesn't hide the sensor during the search.
        static let meetingSearch: TimeInterval = 75
        static let meetingInterval: TimeInterval = 10 * 60
        /// The Watch asks again this long after the iPhone refused, while its app is open.
        static let meetingRetryAfter: TimeInterval = 60
        /// The iPhone only lets go while it knows that glucose isn't low.
        static let meetingReadingAge: TimeInterval = 6 * 60
    }

    // MARK: - Sensor age

    /// Ties a sensor minute to a clock time. Taken from each frame, because the sensor's minute is not exactly 60 seconds.
    struct Anchor: Codable, Equatable {
        let sensorMinute: UInt16
        let receivedAt: Date

        /// Rounded to the nearest minute, as connections happen close to the second on which a sensor minute starts.
        /// Nil for an impossible age.
        func minute(at date: Date) -> UInt16? {
            let minute = (Double(sensorMinute) + date.timeIntervalSince(receivedAt) / 60).rounded()
            return minute >= 0 && minute <= Double(Limits.longestSensorLife) ? UInt16(minute) : nil
        }

        /// When `minute(at:)` changes, half a minute before the next sensor minute starts.
        func nextMinuteStart(after date: Date) -> Date {
            let minutes = date.timeIntervalSince(receivedAt) / 60 + 0.5
            return receivedAt.addingTimeInterval((minutes.rounded(.down) + 0.5) * 60)
        }
    }

    // MARK: - Unlock numbers

    struct Reservation: Codable, Equatable {
        let number: UInt16
        /// The sensor minute the number was reserved in.
        let minute: UInt16
    }

    enum NumberRefusal: String, Error, Equatable {
        case ageUnknown = "sensor age unknown"
        case minuteAlreadyUsed = "a number was already used this minute"
        case outOfRange = "numbers used up"
        case storage = "the number could not be saved"
    }

    /// How the iPhone goes on after refused numbers.
    struct RefusalPacing {
        private var lastingRefusals = 0

        mutating func refused(_ refusal: NumberRefusal) { if refusal != .minuteAlreadyUsed { lastingRefusals += 1 } }
        mutating func reset() { lastingRefusals = 0 }
        /// Zero while the app itself waits for a short time.
        var startDelay: TimeInterval { lastingRefusals >= Limits.maximumQuickRefusals ? Limits.lastingRefusalDelay : 0 }
    }

    /// The iPhone uses even numbers and the Watch odd ones, once per sensor minute, always above every known number.
    /// Two numbers per minute stay below the 16-bit limit for 22 days.
    static func nextNumber(
        after last: Reservation?, otherKnownNumber: UInt16 = 0, anchor: Anchor?, at now: Date, device: Device
    ) -> Result<Reservation, NumberRefusal> {
        guard let anchor else { return .failure(.ageUnknown) }
        guard let minute = anchor.minute(at: now) else {
            // Impossible age: the clock was changed. Count on from the highest known number. The next frame corrects the age.
            let above = Int(max(last?.number ?? 0, otherKnownNumber)) + 1
            let number = above + (above % 2 == Int(device.rawValue) ? 0 : 1)
            guard above > 1 else { return .failure(.ageUnknown) }
            guard number < Int(UInt16.max) else { return .failure(.outOfRange) }
            return .success(.init(number: UInt16(number), minute: UInt16(number / 2)))
        }
        // A second number in the same minute could overtake the one the other device uses in the next minute.
        guard last?.minute != minute else { return .failure(.minuteAlreadyUsed) }
        let highest = Int(max(last?.number ?? 0, otherKnownNumber))
        var number = Int(minute) * 2 + Int(device.rawValue)
        if number <= highest {
            // The other device was here in this same minute. The next minute gives a higher number.
            guard highest != number + 1 else { return .failure(.minuteAlreadyUsed) }
            // Older numbers can be ahead of the sensor age, for example after a clock change.
            number = highest + 1
            if number % 2 != Int(device.rawValue) { number += 1 }
        }
        guard number < Int(UInt16.max) else { return .failure(.outOfRange) }
        return .success(.init(number: UInt16(number), minute: minute))
    }

    /// Where a manual collection of the Watch keeps its last number.
    static func manualNumberURL(directory: URL, sensorUID: Data, unlockCode: UInt32) -> URL {
        directory.appendingPathComponent("direct-watch-libre2-counter-\(sensorUID.hexEncodedString())-\(unlockCode).json")
    }

    /// Keeps the last number of one sensor. It is saved before use, so a crash can skip a number but never repeat one.
    struct NumberStore {
        let url: URL
        private let manualURL: URL

        struct SavedNumbers {
            /// The last one of this mode.
            var last: Reservation?
            /// Also counts a manual collection.
            var highest: UInt16 = 0
            /// A damaged file counts as empty, because it must not lock the sensor out for good.
            var isDamaged = false
        }

        init(directory: URL, sensorUID: Data, unlockCode: UInt32) {
            url = directory.appendingPathComponent("direct-watch-auto-number-\(sensorUID.hexEncodedString())-\(unlockCode).json")
            manualURL = manualNumberURL(directory: directory, sensorUID: sensorUID, unlockCode: unlockCode)
        }

        /// The only place that answers what this device saved for the sensor. Throws when a file can't be read now.
        func saved() throws -> SavedNumbers {
            var saved = SavedNumbers()
            do { saved.last = try DirectWatchAutoHandover.load(Reservation.self, from: url) } catch is DecodingError { saved.isDamaged = true }
            var manual: UInt16?
            do { manual = try DirectWatchAutoHandover.load(UInt16.self, from: manualURL) } catch is DecodingError { saved.isDamaged = true }
            saved.highest = max(saved.last?.number ?? 0, manual ?? 0)
            return saved
        }

        func reserve(otherKnownNumber: UInt16 = 0, anchor: Anchor?, at now: Date, device: Device) -> Result<Reservation, NumberRefusal> {
            do {
                let saved = try saved()
                // The caller keeps the last number as well.
                if saved.isDamaged, otherKnownNumber == 0 { return .failure(.storage) }
                let next = nextNumber(after: saved.last, otherKnownNumber: max(otherKnownNumber, saved.highest), anchor: anchor, at: now, device: device)
                if case .success(let reservation) = next { try DirectWatchSettings.writeJSONAtomically(reservation, to: url) }
                return next
            } catch { return .failure(.storage) }
        }
    }

    /// The iPhone's side of the numbers. The transmitter asks on its Bluetooth queue, the settings change on the main queue.
    final class PhoneNumbers: @unchecked Sendable {
        static let shared = PhoneNumbers(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])

        struct State: Codable, Equatable {
            let sensorUID: Data
            let unlockCode: UInt32
            /// Unknown until the first frame of a new sensor.
            var anchor: Anchor?
            /// After the mode is turned off, the Watch may not have heard of it and can still use higher numbers.
            var awaitsWatchOff = false
            /// The highest number the Watch reported.
            var watchNumber: UInt16 = 0
            /// The last number this iPhone used, for the Watch.
            var phoneNumber: UInt16?
            /// The last reading the iPhone accepted from the sensor itself.
            var lastReadingAt: Date?
            /// Set when the Watch has stopped: stock numbers continue above this one. Kept, so that no crash can lose it.
            var stockFloor: UInt16?

            var highestNumber: UInt16 { max(watchNumber, phoneNumber ?? 0, stockFloor ?? 0) }
        }

        enum Choice: Equatable {
            /// The mode is not used for this sensor: number as without it.
            case stock
            case number(UInt16)
            case refused(NumberRefusal)
        }

        private let lock = NSLock()
        private let directory: URL
        private let url: URL
        private var state: State?
        /// Also kept while the mode is off, so that it can start with the sensor's age.
        private var latestFrame: (sensorUID: Data, anchor: Anchor)?
        private var loadFailed = false
        /// The file was read but makes no sense. Only then may it be replaced. Otherwise a later read can still work.
        private var isDamaged = false

        init(directory: URL) {
            self.directory = directory
            url = directory.appendingPathComponent("direct-watch-auto-phone-numbers.json")
            loadFailed = true
            reloadIfNeeded()
        }

        /// Nil when the mode is off and the Watch has confirmed it.
        var current: State? {
            lock.withLock {
                reloadIfNeeded()
                return state?.stockFloor == nil ? state : nil
            }
        }

        var needsRecovery: Bool {
            lock.withLock {
                reloadIfNeeded()
                return loadFailed && isDamaged
            }
        }

        /// The number that stock numbers must stay above, after the mode was turned off.
        var stockFloor: (number: UInt16, sensorUID: Data)? {
            lock.withLock { state.flatMap { state in state.stockFloor.map { ($0, state.sensorUID) } } }
        }

        /// The highest number known for the sensor of the mode, for the Watch.
        func highestNumber(sensorUID: Data) -> UInt16? {
            lock.withLock {
                reloadIfNeeded()
                guard let state, state.sensorUID == sensorUID else { return nil }
                let highest = (try? highestNumber(state)) ?? state.highestNumber
                return highest > 0 ? highest : nil
            }
        }

        /// The file of reservations is written first, so it can be ahead of the state. Throws while it can't be read.
        private func highestNumber(_ state: State) throws -> UInt16 { max(state.highestNumber, try store(of: state).saved().highest) }

        private func store(of state: State) -> NumberStore { .init(directory: directory, sensorUID: state.sensorUID, unlockCode: state.unlockCode) }

        /// Returns false when it could not be saved. The mode must then stay off.
        func turnOn(sensorUID: Data, unlockCode: UInt32, stockNumber: UInt16 = 0, sensorStartDate: Date? = nil) -> Bool {
            change(replacesDamaged: true) { state in
                if var old = state, old.sensorUID == sensorUID, old.unlockCode == unlockCode {
                    old.watchNumber = max(old.watchNumber, old.stockFloor ?? 0)
                    old.awaitsWatchOff = false
                    old.stockFloor = nil
                    state = old
                } else {
                    state = State(sensorUID: sensorUID, unlockCode: unlockCode)
                    // The lost numbers followed the sensor's age. Its start date gives that age until the next frame.
                    if loadFailed { state?.anchor = sensorStartDate.map { Anchor(sensorMinute: 0, receivedAt: $0) } }
                }
                if let latestFrame, latestFrame.sensorUID == sensorUID { state?.anchor = latestFrame.anchor }
                if stockNumber > state?.phoneNumber ?? 0 { state?.phoneNumber = stockNumber }
            }
        }

        func turnOff() -> Bool { change { if $0?.stockFloor == nil { $0?.awaitsWatchOff = true } } }

        /// The Watch no longer competes, so the stock numbers can go on. Returns the number they must stay above, or nil
        /// when it isn't certain or not saved. The Watch then confirms it again later.
        func watchIsOff(sensorUID: Data, lastNumber: UInt16) -> UInt16? {
            var floor: UInt16?
            let saved = change { state in
                guard var old = state, old.awaitsWatchOff, old.sensorUID == sensorUID, let highest = try? highestNumber(old) else { return }
                floor = max(highest, lastNumber)
                old.awaitsWatchOff = false
                old.stockFloor = floor
                state = old
            }
            return saved ? floor : nil
        }

        func watchUsed(_ number: UInt16, sensorUID: Data) {
            _ = change { state in
                guard let old = state, old.sensorUID == sensorUID, number > old.watchNumber else { return }
                state?.watchNumber = number
            }
        }

        func frameReceived(sensorMinute: UInt16, sensorUID: Data, at date: Date) {
            let anchor = Anchor(sensorMinute: sensorMinute, receivedAt: date)
            lock.withLock { latestFrame = (sensorUID, anchor) }
            _ = change { if $0?.sensorUID == sensorUID, $0?.stockFloor == nil { $0?.anchor = anchor } }
        }

        /// Separate from the frame, which can hold values that are not usable.
        func readingAccepted(sensorUID: Data, at date: Date) {
            _ = change { if $0?.sensorUID == sensorUID, $0?.stockFloor == nil { $0?.lastReadingAt = date } }
        }

        func next(after stockNumber: UInt16, sensorUID: Data, unlockCode: UInt32, at now: Date = Date()) -> Choice {
            lock.withLock {
                reloadIfNeeded()
                let store = NumberStore(directory: directory, sensorUID: sensorUID, unlockCode: unlockCode)
                // Nothing is known until the file can be read. The transmitter tries again.
                if loadFailed, !isDamaged { return .refused(.storage) }
                // This sensor used the mode, so the Watch may be ahead of the stock numbers.
                if state == nil, loadFailed, FileManager.default.fileExists(atPath: store.url.path) {
                    state = State(sensorUID: sensorUID, unlockCode: unlockCode, awaitsWatchOff: true)
                    loadFailed = false
                }
                guard var next = state, next.sensorUID == sensorUID, next.unlockCode == unlockCode else { return .stock }
                let choice: Choice
                do { choice = try choose(after: stockNumber, state: next, store: store, at: now) } catch { return .refused(.storage) }
                switch choice {
                case .stock: next.phoneNumber = stockNumber < .max ? stockNumber + 1 : stockNumber
                case .number(let number): next.phoneNumber = number
                case .refused: return choice
                }
                do { try DirectWatchSettings.writeJSONAtomically(next, to: url) } catch {
                    // Only the store protects a number against a second use. Without it, this file has to.
                    if next.anchor == nil || next.stockFloor != nil { return .refused(.storage) }
                }
                state = next
                return choice
            }
        }

        private func choose(after stockNumber: UInt16, state: State, store: NumberStore, at now: Date) throws -> Choice {
            if state.stockFloor != nil {
                let floor = try highestNumber(state)
                if stockNumber >= floor { return .stock }
                return floor < .max - 1 ? .number(floor + 1) : .refused(.outOfRange)
            }
            guard let anchor = state.anchor else {
                // Only a frame tells the age of a new sensor. The Watch can know it already, from an earlier use of the mode.
                let known = try highestNumber(state)
                // The Watch never used this sensor, and the stock number is the latest one.
                if state.watchNumber == 0, try store.saved().last == nil, stockNumber >= known { return .stock }
                let above = Int(max(known, stockNumber)) + 1
                let even = above + above % 2
                return even < Int(UInt16.max) ? .number(UInt16(even)) : .refused(.outOfRange)
            }
            let known = max(stockNumber, state.highestNumber)
            switch store.reserve(otherKnownNumber: known, anchor: anchor, at: now, device: .phone) {
            case .success(let reservation): return .number(reservation.number)
            case .failure(let refusal): return .refused(refusal)
            }
        }

        /// Reading can fail for a moment, for example before the first unlock after a restart.
        private func reloadIfNeeded() {
            guard loadFailed else { return }
            do {
                state = try DirectWatchAutoHandover.load(State.self, from: url)
                loadFailed = false
            } catch { isDamaged = error is DecodingError }
        }

        private func change(replacesDamaged: Bool = false, _ body: (inout State?) -> Void) -> Bool {
            lock.withLock {
                reloadIfNeeded()
                guard !loadFailed || (replacesDamaged && isDamaged) else { return false }
                var next = state
                body(&next)
                guard next != state else { return !loadFailed }
                guard let next, (try? DirectWatchSettings.writeJSONAtomically(next, to: url)) != nil else { return false }
                state = next
                loadFailed = false
                return true
            }
        }
    }

    /// Returns nil only when nothing was saved. An unreadable file is an error, never an empty state.
    static func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    // MARK: - Mode and news from the iPhone

    /// The iPhone's permission for one Watch and one sensor. A new sensor gets a new generation.
    struct Mode: Codable, Equatable {
        let generation: UUID
        let revision: Double
        let isEnabled: Bool
        let sensorUID: Data
        /// An encoded `DirectWatchLibre2Profile`.
        let profile: Data
    }

    /// What the iPhone last said about itself. Dates are from when it was measured, because messages can arrive late.
    struct PhoneEvidence: Codable, Equatable {
        let generation: UUID
        let sensorUID: Data
        let measuredAt: Date
        let isBluetoothOn: Bool
        let isLinkEnabled: Bool
        /// The latest live reading the iPhone received from the sensor itself.
        let lastOwnReadingAt: Date?

        var canCollect: Bool { isBluetoothOn && isLinkEnabled }
    }

    // MARK: - Messages

    /// From the iPhone. Alert and upload settings travel next to it, because they contain credentials.
    struct PhoneMessage: Codable, Equatable {
        static let key = "directWatchAuto"
        static let settingsKey = "directWatchAutoSettings"

        let mode: Mode
        let anchor: Anchor?
        let evidence: PhoneEvidence
        /// The last unlock number of the iPhone. The Watch must stay above it.
        var phoneNumber: UInt16?

        /// When the iPhone wrote it. Messages can arrive late and in another order.
        var sentAt: Date { evidence.measuredAt }

        var payload: [String: Any] { DirectWatchAutoHandover.payload(self, key: Self.key) }
        static func decode(_ payload: [String: Any]) -> Self? { DirectWatchAutoHandover.decode(payload, key: key) }
    }

    /// What the Watch needs before it collects. It has no secrets, so it can go with every message that can start the mode.
    struct EssentialSettings: Codable, Equatable {
        static let key = "directWatchAutoEssentials"

        let alerts: DirectWatchMessages.GrantRequest.Settings.Alerts
        let adjustment: WatchCollectionAdjustment?

        var payload: [String: Any] { DirectWatchAutoHandover.payload(self, key: Self.key, limit: 24_576) }
        static func decode(_ payload: [String: Any]) -> Self? {
            let settings: Self? = DirectWatchAutoHandover.decode(payload, key: key, limit: 24_576)
            return settings.flatMap { $0.alerts.isValid && $0.adjustment?.isValid != false ? $0 : nil }
        }
    }

    /// The IDs of readings that the iPhone will never accept, so that the Watch stops sending them.
    static let refusedReadingsKey = "directWatchAutoRefusedReadings"

    /// The refused readings of an answer that still wait on the Watch. Only the automatic mode has such refusals.
    static func refusedReadings(in payload: [String: Any], readings: [DirectWatchBgReading], pendingIDs: Set<String>) -> Set<String> {
        guard let ids = payload[refusedReadingsKey] as? [String], !ids.isEmpty else { return [] }
        return pendingIDs.intersection(ids).intersection(readings.lazy.filter { $0.isAutomatic == true }.map(\.id))
    }

    /// The iPhone repeats "off" until it is confirmed, and its news until the Watch knows the age.
    static func answersWithReport(isNewer: Bool, isEnabled: Bool, from old: WatchState?, to new: WatchState?) -> Bool {
        isNewer || !isEnabled || (old == .ageUnknown && new != .ageUnknown)
    }

    enum GeneralUploadSettings {
        case apply, ignore, forbid
        /// A general message says that uploads are off when there is no Dexcom setup. The automatic mode has its own upload
        /// settings, which stay, unless the user doesn't allow uploads at all.
        init(isEnabled: Bool?, isAllowed: Bool?, revision: Double, automaticRevision: Double?) {
            if isAllowed == false, revision >= automaticRevision ?? 0 { self = .forbid }
            else { self = isEnabled != true && automaticRevision != nil ? .ignore : .apply }
        }
    }

    /// After a relaunch iOS can report the restored connection twice. The sensor is unlocked already, and another number in the
    /// same minute would be refused. Without the mode, nothing changes.
    static func isUnlockedAlready(_ isUnlocked: Bool, sensorUID: Data, modeSensorUID: Data?) -> Bool {
        isUnlocked && modeSensorUID == sensorUID
    }

    /// Where an upload service was before Watch readings were imported.
    struct UploadPosition {
        /// The normal upload continues after this reading.
        let cursor: Date?
        /// The newest reading that is on its way. The cursor moves there once that has succeeded.
        let submitted: Date?
        /// Counts the normal uploads.
        let uploads: Int

        /// Only readings before this date need the late upload. The normal one covers the others, and thins them in its own way.
        func lateReadingsEnd(uploadsNow: Int) -> Date? {
            uploadsNow != uploads ? cursor : [cursor, submitted].compactMap { $0 }.max()
        }
    }

    /// From a Watch that is open and has not met the sensor. Only sent live: a late one would interrupt the iPhone for nothing.
    struct MeetingRequest: Codable, Equatable {
        static let key = "directWatchAutoMeeting"

        let generation: UUID
        /// The Watch has seen the sensor, or stopped looking.
        let isFinished: Bool

        var payload: [String: Any] { DirectWatchAutoHandover.payload(self, key: Self.key) }
        static func decode(_ payload: [String: Any]) -> Self? { DirectWatchAutoHandover.decode(payload, key: key) }
    }

    /// Whether the iPhone must ask for the sensor again now. In the background, iOS suspends the app long before the pause ends.
    static func endsMeeting(startedAt: Date, now: Date, backgroundTime: TimeInterval) -> Bool {
        abs(now.timeIntervalSince(startedAt)) >= Limits.meetingPause || backgroundTime <= Limits.reconnectTime
    }

    enum MeetingRefusal: String, Codable {
        case notConnected = "the iPhone isn't connected to it"
        case tooSoon = "it was asked a short time ago"
        case glucoseIsLow = "glucose is low"
        case noRecentReading = "there is no recent reading"
    }

    /// The iPhone's answer when it doesn't let go of the sensor. Only sent live, like the request.
    struct MeetingAnswer: Codable, Equatable {
        static let key = "directWatchAutoMeetingAnswer"

        let generation: UUID
        let refusal: MeetingRefusal

        var payload: [String: Any] { DirectWatchAutoHandover.payload(self, key: Self.key) }
        static func decode(_ payload: [String: Any]) -> Self? { DirectWatchAutoHandover.decode(payload, key: key) }
    }

    enum WatchState: String, Codable {
        case off, unreadable, waiting, holding, released
        /// The Watch needs the sensor's age and the alert settings from the iPhone before it can connect.
        case ageUnknown
        /// The Watch doesn't know the Bluetooth identifier of this sensor.
        case notMet
    }

    /// From the Watch, so that the iPhone knows whether the mode really runs there, or has really stopped.
    struct WatchReport: Codable, Equatable {
        static let key = "directWatchAutoReport"

        let generation: UUID
        let revision: Double
        let isEnabled: Bool
        let sensorUID: Data
        let lastNumber: UInt16
        let state: WatchState
        var version = DirectWatchAutoHandover.version
        /// The Watch learned of this sensor from a message without alert and upload settings.
        var needsSettings: Bool?

        var payload: [String: Any] { DirectWatchAutoHandover.payload(self, key: Self.key) }
        static func decode(_ payload: [String: Any]) -> Self? { DirectWatchAutoHandover.decode(payload, key: key) }
    }

    private static let maximumMessageBytes = 8192

    private static func payload(_ value: some Encodable, key: String, limit: Int = maximumMessageBytes) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value), data.count <= limit else { return [:] }
        return [key: data]
    }

    private static func decode<T: Decodable>(_ payload: [String: Any], key: String, limit: Int = maximumMessageBytes) -> T? {
        guard let data = payload[key] as? Data, data.count <= limit else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    enum PhoneNews: String { case ready = "iPhone ready", unable = "iPhone cannot collect", none = "no recent news" }

    // MARK: - Watch record

    enum Phase: String, Codable { case waiting, holding, released }

    enum DelayReason: String, Codable {
        case phoneFirst = "iPhone goes first"
        case noReadings = "connections without a reading"
        case minuteUsed = "number already used this minute"
        case numberRefused = "no safe unlock number"
    }

    struct Release: Codable, Equatable {
        let releasedAt: Date
        /// True when there was no recent news from the iPhone.
        let isBlind: Bool
        var endsAt: Date { releasedAt.addingTimeInterval(Limits.releaseDelay) }
    }

    /// The last time the Watch got the sensor back. Kept so that late news can correct what was assumed.
    struct Return: Codable, Equatable {
        let releasedAt: Date
        let returnedAt: Date
        let failedTriesBefore: Int
        let costlyReturnsBefore: Int
        let isBlind: Bool
        /// True when the Watch was away for so long that the iPhone probably had the sensor.
        let assumesPhoneCollected: Bool
    }

    enum NextRequest: Equatable {
        case now
        /// Submit the request with this start delay, in whole seconds.
        case delayed(Int)
        /// Submit nothing before this date while the app is awake, and a request without a delay before it is suspended.
        /// For when delayed requests don't work, or a wait so short that watchOS would carry them out much too late.
        case notBefore(Date)
    }

    enum ConnectionTiming: Equatable {
        case expected, early
        /// Too many early connections: the Watch stops using delays, and so stops giving the sensor back for a while.
        case delayStoppedWorking
    }

    struct Decision: Equatable {
        let releases: Bool
        /// Without counters, so that only a real change is logged.
        let reason: String
        let summary: String
    }

    /// Everything the Watch must remember. A saved copy is enough to continue after a relaunch.
    struct WatchRecord: Codable, Equatable {
        private(set) var mode: Mode
        /// Core Bluetooth gives each device its own identifier, so the Watch must have met the sensor once.
        var peripheralID: UUID?
        private(set) var anchor: Anchor?
        /// The highest unlock number the iPhone reported for this sensor.
        private(set) var phoneNumber: UInt16?
        private(set) var phase = Phase.waiting
        private(set) var holdStartedAt: Date?
        /// The last reading of the Watch before this hold.
        private(set) var readingBeforeHoldAt: Date?
        /// Identifies one period of Watch collection, also on its readings.
        private(set) var episode: UUID?
        private(set) var lastWatchReadingAt: Date?
        private(set) var evidence: PhoneEvidence?
        private(set) var pendingRelease: Release?
        private(set) var lastReturn: Return?
        private(set) var failedTries = 0
        private(set) var costlyReturns = 0
        private(set) var connectedAt: Date?
        private(set) var connectionsWithoutReading = 0
        private(set) var earlyConnections = 0
        private(set) var delayUnavailableUntil: Date?
        private(set) var notBefore: Date?
        private(set) var delayReason: DelayReason?

        init(mode: Mode, peripheralID: UUID? = nil, anchor: Anchor? = nil, phoneNumber: UInt16? = nil) {
            self.mode = mode
            self.peripheralID = peripheralID
            self.anchor = anchor
            self.phoneNumber = phoneNumber
        }

        var canConnect: Bool { mode.isEnabled && peripheralID != nil && anchor != nil }

        // MARK: Mode and news

        /// Returns false for an old message. Another sensor starts from nothing, and another generation with what belongs to the sensor.
        mutating func apply(_ next: Mode) -> Bool {
            guard next.revision.isFinite, next.revision > mode.revision else { return false }
            if next.sensorUID != mode.sensorUID {
                self = Self(mode: next)
            } else if next.generation != mode.generation {
                self = Self(mode: next, peripheralID: peripheralID, anchor: anchor, phoneNumber: phoneNumber)
            } else if next.isEnabled {
                mode = next
            } else {
                // An iPhone that lost its own copy turns the mode off without the sensor's data.
                mode = Mode(generation: next.generation, revision: next.revision, isEnabled: false, sensorUID: mode.sensorUID, profile: mode.profile)
            }
            return true
        }

        mutating func apply(phoneNumber next: UInt16?) {
            if let next, next > phoneNumber ?? 0 { phoneNumber = next }
        }

        /// Turned off on the Watch itself. An old message from the iPhone cannot turn it on again.
        mutating func turnOff() {
            mode = Mode(generation: mode.generation, revision: mode.revision, isEnabled: false, sensorUID: mode.sensorUID, profile: mode.profile)
            phase = .waiting
            holdStartedAt = nil
            connectedAt = nil
            pendingRelease = nil
            clearDelay()
        }

        /// Takes the iPhone's anchor when it is newer, or when the clock was set back since the saved one.
        mutating func apply(_ next: Anchor, at now: Date) {
            guard !Self.isInFuture(next.receivedAt, now),
                  anchor.map({ next.receivedAt > $0.receivedAt || Self.isInFuture($0.receivedAt, now) }) ?? true else { return }
            anchor = next
        }

        private static func isInFuture(_ date: Date, _ now: Date) -> Bool {
            date > now.addingTimeInterval(Limits.clockTolerance)
        }

        /// Returns false for news about something else, from the future, or older than what is known.
        mutating func apply(_ news: PhoneEvidence, at now: Date) -> Bool {
            guard news.generation == mode.generation, news.sensorUID == mode.sensorUID,
                  !Self.isInFuture(news.measuredAt, now),
                  evidence.map({ news.measuredAt > $0.measuredAt || Self.isInFuture($0.measuredAt, now) }) ?? true else { return false }
            evidence = news
            // Before the correction, which can count the last return as costly after all.
            if news.canCollect, news.measuredAt > lastReturn?.returnedAt ?? .distantPast { costlyReturns = 0 }
            correctLastReturn()
            return true
        }

        func phoneNews(at now: Date) -> PhoneNews {
            guard let evidence, !Self.isInFuture(evidence.measuredAt, now) else { return .none }
            let age = now.timeIntervalSince(evidence.measuredAt)
            if evidence.canCollect { return age <= Limits.evidenceIsRecentFor ? .ready : .none }
            return age <= Limits.refusalIsRecentFor ? .unable : .none
        }

        /// The Watch saw the sensor for the first time, while the iPhone let go of it. The iPhone gets it back first.
        mutating func met(_ id: UUID, at now: Date) {
            peripheralID = id
            delay(until: now.addingTimeInterval(Limits.releaseDelay), .phoneFirst)
        }

        // MARK: Readings

        /// Call for each live reading of the Watch, before deciding on a release.
        mutating func readingReceived(sensorMinute: UInt16, at now: Date) {
            anchor = Anchor(sensorMinute: sensorMinute, receivedAt: now)
            connectionsWithoutReading = 0
            clearDelay()
            if phase != .holding { takeOver(at: now) }
            // A clock that was set back would otherwise keep this hold open until it catches up.
            if let holdStartedAt, Self.isInFuture(holdStartedAt, now) { self.holdStartedAt = now }
            lastWatchReadingAt = now
        }

        private mutating func takeOver(at now: Date) {
            phase = .holding
            let previousReading = lastWatchReadingAt
            if let release = pendingRelease {
                pendingRelease = nil
                let late = now.timeIntervalSince(release.endsAt)
                let last = Return(releasedAt: release.releasedAt, returnedAt: now, failedTriesBefore: failedTries,
                                  costlyReturnsBefore: costlyReturns, isBlind: release.isBlind,
                                  assumesPhoneCollected: late > Limits.assumePhoneCollectedAfter)
                lastReturn = last
                failedTries = last.assumesPhoneCollected ? 0 : failedTries + 1
                let isCostly = release.isBlind && late > Limits.costlyReturnAfter && !last.assumesPhoneCollected
                costlyReturns = isCostly ? costlyReturns + 1 : 0
                correctLastReturn()
            } else if let previousReading, holdStartedAt != nil, !phoneCollected(after: previousReading, before: now),
                      now.timeIntervalSince(previousReading) <= Limits.assumePhoneCollectedAfter {
                // The link dropped and the Watch got it back. The same hold goes on.
                return
            } else if let previousReading, phoneCollectedLong(after: previousReading) {
                failedTries = 0
            }
            holdStartedAt = now
            readingBeforeHoldAt = previousReading
            episode = UUID()
        }

        /// For readings from the sensor's history. The ones after the last known reading are missing on both devices, also
        /// those from before this hold.
        func permitsBackfill(measuredAt date: Date) -> Bool {
            guard let holdStartedAt else { return false }
            return date > min(holdStartedAt, evidence?.lastOwnReadingAt ?? readingBeforeHoldAt ?? holdStartedAt)
        }

        private func phoneCollected(after start: Date, before end: Date) -> Bool {
            evidence?.lastOwnReadingAt.map { $0 > start && $0 < end } ?? false
        }

        private func phoneCollectedLong(after start: Date) -> Bool {
            evidence?.lastOwnReadingAt.map { $0.timeIntervalSince(start) >= Limits.sustainedPhoneCollection } ?? false
        }

        /// The iPhone's own reading times are better than guessing from how long the Watch was away.
        private mutating func correctLastReturn() {
            guard let last = lastReturn, let evidence else { return }
            if phoneCollected(after: last.releasedAt, before: last.returnedAt) {
                costlyReturns = 0
                failedTries = phoneCollectedLong(after: last.releasedAt) ? 0 : last.failedTriesBefore
                lastReturn = nil
            } else if evidence.measuredAt > last.returnedAt {
                // A still later reading of the iPhone hides whether it also had one during the try.
                if (evidence.lastOwnReadingAt ?? .distantPast) <= last.releasedAt {
                    failedTries = last.failedTriesBefore + 1
                    if last.assumesPhoneCollected, last.isBlind { costlyReturns = last.costlyReturnsBefore + 1 }
                }
                lastReturn = nil
            }
        }

        /// Readings from before this can also be on the iPhone, which then uploads them.
        var uploadsSince: Date? {
            holdStartedAt.map { max($0, connectedAt ?? $0) }
        }

        /// The last reading of this Watch, until the iPhone reports a newer one of its own. A release or a lost link
        /// doesn't change it, because the iPhone may not have the sensor yet.
        var lastReadingWithoutSuccessor: Date? {
            guard mode.isEnabled, let last = lastWatchReadingAt else { return nil }
            return evidence?.lastOwnReadingAt.map { $0 > last } == true ? nil : last
        }

        // MARK: Giving back

        /// How long the link has been up without a reading. Read it before `readingReceived`.
        func gapWhileConnected(at now: Date) -> TimeInterval {
            connectedAt.map { max(0, now.timeIntervalSince(max($0, lastWatchReadingAt ?? $0))) } ?? 0
        }

        /// Evaluated on each reading and wake, so it needs no timer.
        func releaseDecision(at now: Date, gap: TimeInterval = 0) -> Decision {
            guard phase == .holding, let holdStartedAt else { return .init(releases: false, reason: "not holding", summary: "not holding") }
            let held = now.timeIntervalSince(holdStartedAt)
            let news = phoneNews(at: now)
            let age = evidence.map { ", \(Int(now.timeIntervalSince($0.measuredAt))) s old" } ?? ""
            func decision(_ releases: Bool, _ reason: String) -> Decision {
                .init(releases: releases, reason: "\(reason), \(news.rawValue)", summary: "\(releases ? "release" : "keep"): \(reason); held \(Int(held)) s, "
                    + "\(news.rawValue)\(age), failed tries \(failedTries), costly returns \(costlyReturns)")
            }
            guard !delayIsUnavailable(at: now) else { return decision(false, "delayed requests don't work") }
            let isUnhealthy = gap > Limits.maximumGapWhileConnected
            let steps: [TimeInterval]
            switch news {
            case .unable: return decision(false, "postponed")
            case _ where isUnhealthy: return decision(true, "connected without readings for \(Int(gap)) s")
            case .ready: steps = Limits.holdWithEvidence
            case .none:
                steps = costlyReturns < Limits.maximumCostlyReturns ? Limits.holdWithoutEvidence : [Limits.holdAfterCostlyReturns]
            }
            let required = steps[min(failedTries, steps.count - 1)]
            return decision(held >= required, "hold time \(Int(required)) s")
        }

        /// Save the record after this and before disconnecting. The next connect request then carries the delay.
        mutating func release(at now: Date) {
            guard phase == .holding else { return }
            phase = .released
            holdStartedAt = nil
            connectedAt = nil
            pendingRelease = Release(releasedAt: now, isBlind: phoneNews(at: now) == .none)
            // A correction of an older try must not change the count while this one is running.
            lastReturn = nil
            delay(until: now.addingTimeInterval(Limits.releaseDelay), .phoneFirst)
        }

        // MARK: Connections

        /// The link dropped without a release. Ask for it again at once: either device may get it.
        mutating func linkLost() {
            connectedAt = nil
            if phase == .holding { phase = .waiting }
        }

        mutating func connected(at now: Date) -> ConnectionTiming {
            connectedAt = now
            // Without a delay, a request is submitted early on purpose.
            guard let notBefore, usesStartDelay(at: now) else { return .expected }
            guard notBefore.timeIntervalSince(now) > Limits.earlyConnectionTolerance else {
                earlyConnections = 0
                return .expected
            }
            earlyConnections += 1
            // Without a working delay, each release would take the sensor away from the iPhone again.
            guard earlyConnections >= Limits.maximumEarlyConnections else { return .early }
            stopUsingDelays(at: now)
            return .delayStoppedWorking
        }

        /// A link found without its connect callback, for example after a relaunch. Without a start time, a silent link
        /// would never be closed. A hold that continues keeps its own.
        mutating func adoptConnection(at now: Date) {
            if connectedAt.map({ Self.isInFuture($0, now) }) ?? true { connectedAt = now }
        }

        /// Call when a connection ended after an unlock but before a reading. A refused number looks the same.
        mutating func connectionEndedWithoutReading(at now: Date) {
            connectionsWithoutReading += 1
            guard connectionsWithoutReading >= Limits.maximumConnectionsWithoutReading else { return }
            connectionsWithoutReading = 0
            delay(until: now.addingTimeInterval(Limits.pauseWithoutReading), .noReadings)
        }

        mutating func numberRefused(_ refusal: NumberRefusal, at now: Date) {
            if refusal == .minuteAlreadyUsed {
                delay(until: anchor?.nextMinuteStart(after: now) ?? now.addingTimeInterval(60), .minuteUsed)
            } else {
                delay(until: now.addingTimeInterval(Limits.pauseWithoutReading), .numberRefused)
            }
        }

        /// Call when a request fails before its delay is over. One failure can have any cause, several in a row mean that
        /// watchOS refuses the delay. Returns true when delays are not used any more.
        mutating func delayedRequestFailed(at now: Date) -> Bool {
            earlyConnections += 1
            guard earlyConnections >= Limits.maximumEarlyConnections else { return false }
            delayRefused(at: now)
            return true
        }

        private mutating func delayRefused(at now: Date) {
            stopUsingDelays(at: now)
            // Ask again at once: without a request, the sensor could be left alone if the iPhone is away.
            if delayReason == .phoneFirst { clearDelay() }
        }

        private mutating func stopUsingDelays(at now: Date) {
            delayUnavailableUntil = now.addingTimeInterval(Limits.delayRetryAfter)
            earlyConnections = 0
        }

        func delayIsUnavailable(at now: Date) -> Bool {
            guard let remaining = delayUnavailableUntil?.timeIntervalSince(now) else { return false }
            // More than the full period left means that the clock was set back.
            return remaining > 0 && remaining <= Limits.delayRetryAfter + Limits.clockTolerance
        }

        /// The wait for the next sensor minute lasts at most a minute. In tests watchOS connected about 5 minutes after a delay.
        private func usesStartDelay(at now: Date) -> Bool { !delayIsUnavailable(at: now) && delayReason != .minuteUsed }

        /// Returns true once, when delays may be tried again, so that the change can be logged.
        mutating func resumeDelaysIfDue(at now: Date) -> Bool {
            guard delayUnavailableUntil != nil, !delayIsUnavailable(at: now) else { return false }
            delayUnavailableUntil = nil
            return true
        }

        /// Use for every connect request, also after a relaunch.
        func nextRequest(at now: Date) -> NextRequest {
            // A clock that was set back must not keep the Watch away for longer than the longest delay.
            guard let notBefore, case let remaining = min(notBefore.timeIntervalSince(now), Limits.pauseWithoutReading),
                  remaining > 0 else { return .now }
            return usesStartDelay(at: now) ? .delayed(Int(remaining.rounded(.up))) : .notBefore(now.addingTimeInterval(remaining))
        }

        private mutating func delay(until date: Date, _ reason: DelayReason) {
            // A short delay must not cut a longer one that is still running.
            if let notBefore, notBefore > date { return }
            notBefore = date
            delayReason = reason
        }

        private mutating func clearDelay() {
            notBefore = nil
            delayReason = nil
        }
    }

    // MARK: - Readings on the iPhone

    /// Watch reading IDs end with the sensor minute.
    static func sensorMinute(ofReadingID id: String, prefix: String) -> UInt16? {
        guard id.hasPrefix(prefix) else { return nil }
        return UInt16(id.dropFirst(prefix.count))
    }
}
