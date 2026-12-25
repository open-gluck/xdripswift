//
//  DirectWatchAutoHandoverPhone.swift
//  xdripswift
//

// The iPhone's side of the automatic Libre 2 handover: which sensor the Watch may take over, and what it must know for that.
// The iPhone keeps its own connection request open all the time, so it never has to give or take the sensor itself.

import CoreBluetooth
import Foundation
import UIKit

extension DirectWatchAutoHandover {
    /// Keeps the app awake for a short time. iOS ends an app that doesn't give this time back, so it always ends:
    /// with `end()`, or when iOS takes it back.
    @MainActor final class BackgroundTime {
        private var id = UIBackgroundTaskIdentifier.invalid

        init(_ name: String, onExpiration: @escaping @MainActor () -> Void = {}) {
            id = UIApplication.shared.beginBackgroundTask(withName: name) {
                MainActor.assumeIsolated {
                    onExpiration()
                    self.end()
                }
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    /// What the iPhone's Libre 2 transmitter did. Posted on the main queue, and only while the mode is used for its sensor.
    enum PhoneEvent {
        case bluetooth(isOn: Bool)
        case unlock(UInt16, previous: UInt16)
        case refused(NumberRefusal)
        case frame(sensorMinute: UInt16)
        case disconnected(String)

        static let notification = Notification.Name("DirectWatchAutoHandoverPhoneEvent")

        static func post(_ event: @autoclosure () -> Self) {
            guard PhoneNumbers.shared.current != nil else { return }
            let event = event()
            DispatchQueue.main.async { NotificationCenter.default.post(name: notification, object: nil, userInfo: ["event": event]) }
        }
    }

    /// The iPhone's own lines. They are added to the Watch log when that is exported, so that one file shows both sides.
    @MainActor final class PhoneJournal {
        static let maximumLines = 2000
        private let url: URL
        private var lines: [String] = []
        private var isLoaded = false

        init(directory: URL) {
            url = directory.appendingPathComponent("direct-watch-auto-phone.log")
            loadIfNeeded()
        }

        /// Reading can fail for a moment. The file is only replaced once its lines are known.
        private func loadIfNeeded() {
            guard !isLoaded else { return }
            do {
                lines = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n").map(String.init) + lines
                isLoaded = true
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                isLoaded = true
            } catch {}
        }

        func write(_ message: String, at date: Date) {
            loadIfNeeded()
            lines.append("\(date.ISO8601Format()) iPhone auto handover: \(message)")
            if lines.count > Self.maximumLines { lines.removeFirst(lines.count - Self.maximumLines) }
            guard isLoaded else { return }
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
        }

        func appended(to watchLog: Data) -> Data {
            guard !lines.isEmpty else { return watchLog }
            let watchLines = String(decoding: watchLog, as: UTF8.self).split(separator: "\n").map(String.init)
            return DirectWatchLogReply.snapshot(lines: watchLines + ["--- iPhone side of the automatic handover, \(DirectWatchAutoHandover.build) ---"] + lines)
        }
    }
}

@MainActor final class DirectWatchAutoHandoverPhone {
    typealias Auto = DirectWatchAutoHandover

    enum Sensor {
        case ready(DirectWatchLibre2Profile)
        /// For example just after a launch, or during a scan. Nothing changes until it is known.
        case unknown
        /// No Libre 2 sensor, or one that this mode cannot use.
        case unavailable
    }

    enum Status {
        case manual, otherSetup, noSensor, notStarted, noAnswer, watchStopped, otherVersion, notMet, ageUnknown, phoneHasSensor, watchHasSensor, searching, turningOff
    }

    private struct Saved: Codable, Equatable {
        /// The user's choice. The mode can still be off, for example during a manual handover.
        var isOn = false
        /// Kept after the mode is turned off, to accept readings that the Watch still has.
        var mode: Auto.Mode?
        var watchReport: Auto.WatchReport?
        /// The modes of the last sensors, newest first. The Watch can still have readings of them.
        var earlierModes: [Auto.Mode]?
        /// Without secrets. The last known ones, for when they can't be read, for example just after a launch.
        var essentials: Auto.EssentialSettings?
    }

    static let maximumEarlierModes = 3

    static let newsInterval: TimeInterval = 15 * 60
    /// The Watch can be unable to follow a change for a while. Its reports must not start an endless exchange.
    static let repeatInterval: TimeInterval = 60

    var readSensor: () -> Sensor = { .unknown }
    /// True from the start of a manual handover until the iPhone has the sensor back.
    var isManualHandoverActive: () -> Bool = { false }
    /// The Watch still has a Dexcom setup, and would ignore this mode.
    var hasOtherSetup: () -> Bool = { false }
    var isLinkEnabled: () -> Bool = { false }
    /// Nil while it isn't known, for example just after a launch.
    var readBluetooth: () -> Bool? = { nil }
    var readSettings: () -> Data? = { nil }
    var readEssentials: () -> Auto.EssentialSettings? = { nil }
    /// When a sensor ended: nil while it has not, and `.distantPast` for a deleted one, whose readings have no place any more.
    /// Throws when that can't be read now.
    var readSensorEnd: (String) throws -> Date? = { _ in nil }
    /// Sends now when the Watch is reachable, and otherwise replaces the message that is still waiting for it.
    /// Returns false when nothing can be sent yet.
    var send: ([String: Any]) -> Bool = { _ in false }
    /// Only for a Watch that is open now.
    var sendLive: ([String: Any]) -> Void = { _ in }
    /// The latest glucose value of the active sensor as the user sees it, in mg/dL, with its date.
    var latestReading: () -> (mgDl: Double, date: Date)? = { nil }
    var lowLimit: () -> Double = { .infinity }
    /// Disconnects, and asks for the sensor again after this time at the latest. Returns false when it isn't connected.
    var letGo: (TimeInterval) -> Bool = { _ in false }
    var takeBack: () -> Void = {}
    /// The last number used for this sensor and unlock code, or zero.
    var readStockNumber: (Data, UInt32) -> UInt16 = { _, _ in 0 }
    /// The stock number of this sensor must continue above this one.
    var raiseStockNumber: (UInt16, Data) -> Void = { _, _ in }

    let journal: Auto.PhoneJournal
    private let numbers: Auto.PhoneNumbers
    private let url: URL
    private let now: () -> Date
    private var saved = Saved()
    /// The saved state exists but can't be read now. Nothing may change until it can.
    private var loadFailed = false
    /// From the last event. There are none while the mode is off.
    private var isBluetoothOn = true
    private var sentBluetoothOn: Bool?
    private var isConnected = false
    private var lastNewsAt: Date?
    private var lastMeetingAt: Date?
    private var lastSettings: Data?
    /// Refusals repeat until the next sensor minute, and are written down once.
    private var isRefused = false

    init(directory: URL, numbers: Auto.PhoneNumbers, now: @escaping () -> Date = { Date() }) {
        url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        self.numbers = numbers
        self.now = now
        journal = Auto.PhoneJournal(directory: directory)
        load()
    }

    private func load() {
        do {
            saved = try Auto.load(Saved.self, from: url) ?? Saved()
            if loadFailed { write("the saved state can be read again") }
            loadFailed = false
        } catch is DecodingError {
            loadFailed = false
            write("OFF, the saved state is damaged")
        } catch {
            if !loadFailed { write("the saved state can't be read yet, nothing changes until then") }
            loadFailed = true
            return
        }
        // Before the transmitter asks for a number. The mode still knows which sensor it was.
        if numbers.needsRecovery, let mode = saved.mode, let profile = Self.profile(of: mode) {
            write("the unlock numbers could not be read, continuing with the sensor's age")
            _ = numbers.turnOn(sensorUID: mode.sensorUID, unlockCode: profile.unlockCode, sensorStartDate: profile.sensorStartDate)
            if !mode.isEnabled { _ = numbers.turnOff() }
        }
    }

    /// Returns false while the saved state can't be read.
    private func isLoaded() -> Bool {
        if loadFailed { load() }
        return !loadFailed
    }

    private static func profile(of mode: Auto.Mode?) -> DirectWatchLibre2Profile? {
        mode.flatMap { try? JSONDecoder().decode(DirectWatchLibre2Profile.self, from: $0.profile) }
    }

    var isOn: Bool { saved.isOn }
    var isActive: Bool { saved.mode?.isEnabled == true }
    var watchReport: Auto.WatchReport? { saved.watchReport.flatMap { $0.generation == saved.mode?.generation ? $0 : nil } }

    /// The switch is only shown for a sensor that can use it, or to turn it off.
    var isAvailable: Bool {
        if isOn { return true }
        if case .ready = readSensor() { return true }
        return false
    }

    /// Nil when it is off and nothing is left to do.
    var status: Status? {
        guard isOn else { return numbers.current?.awaitsWatchOff == true ? .turningOff : nil }
        guard let mode = saved.mode, mode.isEnabled else {
            if isManualHandoverActive() { return .manual }
            if hasOtherSetup() { return .otherSetup }
            if case .ready = readSensor() { return .notStarted }
            return .noSensor
        }
        guard let report = watchReport, report.revision == mode.revision else { return .noAnswer }
        if report.version != Auto.version { return .otherVersion }
        guard report.isEnabled else { return .watchStopped }
        if report.state == .notMet { return .notMet }
        if report.state == .ageUnknown { return .ageUnknown }
        if isConnected { return .phoneHasSensor }
        return report.state == .holding ? .watchHasSensor : .searching
    }

    // MARK: - Mode

    @discardableResult func setOn(_ isOn: Bool) -> Bool {
        guard isLoaded() else { return false }
        guard isOn != saved.isOn else { return true }
        var next = saved
        next.isOn = isOn
        // Saved in one step, so that "off" is never only half done.
        let turnsOff = !isOn && isActive
        if turnsOff { next.mode = disabledMode }
        guard save(next) else { return false }
        write(isOn ? "turned on by the user, \(Auto.build)" : "turned off by the user")
        if turnsOff { finishDisabling("the user turned it off") }
        refresh()
        return true
    }

    /// Call when the sensor, its connection or any setting may have changed. Sends only what is new.
    func refresh() {
        guard isLoaded() else { return }
        switch readSensor() {
        case _ where !saved.isOn: disable("the user turned it off")
        case _ where isManualHandoverActive(): disable("a manual handover is active")
        case _ where hasOtherSetup(): disable("the Watch is set up for a Dexcom sensor")
        case .unavailable: disable("no usable Libre 2 sensor")
        case .unknown: break
        case .ready(let profile): enable(profile)
        }
        guard isActive else { return repeatOff() }
        if essentials != saved.essentials {
            var next = saved
            next.essentials = essentials
            _ = save(next)
        }
        // Settings contain credentials, so they are only compared here and never saved.
        if let settings = readSettings(), settings != lastSettings { sendMessage() }
    }

    /// The Watch must hear that the mode is off, whatever message was lost. Its confirmation ends this.
    private func repeatOff() {
        guard let state = numbers.current else {
            // A manual handover starts with the stock number, so that one has to follow.
            if !isManualHandoverActive(), case .ready(let profile) = readSensor(),
               let number = numbers.highestNumber(sensorUID: profile.sensorUID, unlockCode: profile.unlockCode) {
                raiseStockNumber(number, profile.sensorUID)
            }
            return
        }
        if !state.awaitsWatchOff { _ = numbers.turnOff() }
        if isDue(after: Self.newsInterval) { sendMessage() }
    }

    /// After a new NFC scan the Watch starts again with the sensor's data of that scan.
    func sensorWasScanned() {
        guard isLoaded(), isActive, case .ready(let profile) = readSensor() else { return refresh() }
        enable(profile, startsAgain: true)
    }

    private func enable(_ profile: DirectWatchLibre2Profile, startsAgain: Bool = false) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(profile) else { return }
        let old = saved.mode
        // Another Watch gets its own generation, so that reports of the earlier one can't be mistaken for its own.
        let isSameCollection = old?.isEnabled == true && old?.sensorUID == profile.sensorUID && !startsAgain
            && Self.profile(of: old)?.binding.watchID == profile.binding.watchID
        guard !isSameCollection || old?.profile != data || numbers.current?.sensorUID != profile.sensorUID else { return }
        // First the numbers: the Watch must not start while the iPhone still counts in the stock way.
        guard numbers.turnOn(sensorUID: profile.sensorUID, unlockCode: profile.unlockCode,
                             stockNumber: readStockNumber(profile.sensorUID, profile.unlockCode),
                             sensorStartDate: profile.sensorStartDate) else {
            return write("NOT ON: the unlock numbers could not be saved")
        }
        guard !isSameCollection || old?.profile != data else { return }
        let mode = Auto.Mode(generation: isSameCollection ? old?.generation ?? UUID() : UUID(), revision: nextRevision, isEnabled: true,
                             sensorUID: profile.sensorUID, profile: data)
        var next = saved
        next.mode = mode
        if old?.sensorUID != profile.sensorUID {
            // The adjustment belongs to one sensor.
            next.essentials = saved.essentials.map { .init(alerts: $0.alerts, adjustment: nil) }
        }
        next.essentials = readEssentials() ?? next.essentials
        if let old, let session = Self.profile(of: old)?.physicalSensorSessionId, session != profile.physicalSensorSessionId {
            next.earlierModes = Array(([old] + (next.earlierModes ?? [])).prefix(Self.maximumEarlierModes))
        }
        guard save(next) else { return }
        write("\(isSameCollection ? "sensor settings changed" : "ON"), revision \(mode.revision)")
        sendMessage()
    }

    private func disable(_ reason: String) {
        guard isActive else { return }
        var next = saved
        next.mode = disabledMode
        guard save(next) else { return }
        finishDisabling(reason)
    }

    private var disabledMode: Auto.Mode? {
        saved.mode.map { .init(generation: $0.generation, revision: nextRevision, isEnabled: false, sensorUID: $0.sensorUID, profile: $0.profile) }
    }

    private func finishDisabling(_ reason: String) {
        // Tried again by `repeatOff` when this fails or the app ends here.
        if !numbers.turnOff() { write("the unlock numbers could not be saved") }
        write("OFF: \(reason)")
        sendMessage()
    }

    private var nextRevision: Double { max(now().timeIntervalSince1970, (saved.mode?.revision ?? 0) + 1) }

    // MARK: - News for the Watch

    private var essentials: Auto.EssentialSettings? { readEssentials() ?? saved.essentials }

    /// Goes with every answer to the Watch, so without the upload settings. `report` is what came with the question.
    func replyPayload(to report: Auto.WatchReport?) -> [String: Any] {
        guard isLoaded(), isActive || numbers.current?.awaitsWatchOff == true || watchReport?.isEnabled == true else { return [:] }
        guard let message else { return [:] }
        // The Watch may learn of this mode only from here, and must not collect without its alerts. An earlier report proves
        // nothing, because the Watch can have lost its state since.
        let isKnown = report?.generation == message.mode.generation && report?.revision == message.mode.revision && report?.needsSettings != true
        guard message.mode.isEnabled, !isKnown, let essentials else { return message.payload }
        return message.payload.merging(essentials.payload, uniquingKeysWith: { _, new in new })
    }

    private var message: Auto.PhoneMessage? {
        guard let mode = saved.mode else { return nil }
        let state = numbers.current.flatMap { $0.sensorUID == mode.sensorUID ? $0 : nil }
        let evidence = Auto.PhoneEvidence(generation: mode.generation, sensorUID: mode.sensorUID, measuredAt: now(), isBluetoothOn: readBluetooth() ?? isBluetoothOn,
                                          isLinkEnabled: isLinkEnabled(), lastOwnReadingAt: state?.lastReadingAt)
        return Auto.PhoneMessage(mode: mode, anchor: state?.anchor, evidence: evidence, phoneNumber: unlockCode(of: mode.sensorUID).flatMap { numbers.highestNumber(sensorUID: mode.sensorUID, unlockCode: $0) })
    }

    private func sendMessage() {
        guard let message else { return }
        var payload = message.payload
        let settings = readSettings()
        if message.mode.isEnabled {
            if let settings { payload[Auto.PhoneMessage.settingsKey] = settings }
            else if let essentials { payload.merge(essentials.payload, uniquingKeysWith: { _, new in new }) }
        }
        guard send(payload) else { return }
        lastSettings = settings
        sentBluetoothOn = message.evidence.isBluetoothOn
        lastNewsAt = now()
    }

    private func isDue(after interval: TimeInterval) -> Bool {
        lastNewsAt.map { now().timeIntervalSince($0) >= interval || $0 > now() } ?? true
    }

    func handle(_ event: Auto.PhoneEvent) {
        guard isLoaded(), saved.mode != nil else { return }
        switch event {
        case .bluetooth(let isOn):
            isBluetoothOn = isOn
            if !isOn { isConnected = false }
            guard isOn != sentBluetoothOn else { return }
            write("Bluetooth \(isOn ? "on" : "off or unavailable")")
        case .unlock(let number, let previous):
            isRefused = false
            return write("connected, sending unlock number \(number) (previous \(previous))")
        case .refused(let refusal):
            if !isRefused { write("NO UNLOCK: \(refusal.rawValue), trying again until it works") }
            isRefused = true
            return
        case .frame(let minute):
            let isFirst = !isConnected
            isConnected = true
            if isFirst { write("the iPhone has the sensor, sensor minute \(minute)") }
            guard isFirst || isDue(after: Self.newsInterval) || watchReport?.state == .ageUnknown else { return }
        case .disconnected(let error):
            isConnected = false
            // The end of a refused connection is not news.
            if isRefused { return }
            write("disconnected\(error)")
        }
        if isActive { sendMessage() }
    }

    func receive(_ report: Auto.WatchReport) {
        // The number counts for the sensor, also when the Watch still follows an older mode.
        if let code = unlockCode(of: report.sensorUID) { numbers.watchUsed(report.lastNumber, sensorUID: report.sensorUID, unlockCode: code) }
        guard isLoaded() else { return }
        guard let mode = saved.mode, report.generation == mode.generation, report.sensorUID == mode.sensorUID,
              report.revision <= mode.revision else { return correct(report) }
        // During a manual handover the number is part of what both devices agreed on. A later report confirms it again.
        if report.revision == mode.revision, !report.isEnabled, !mode.isEnabled, !isManualHandoverActive(),
           let floor = numbers.watchIsOff(sensorUID: report.sensorUID, lastNumber: report.lastNumber) {
            raiseStockNumber(floor, report.sensorUID)
            write("the Watch confirmed that it stopped, stock unlock numbers continue above \(floor)")
        }
        if report.state != saved.watchReport?.state || report.version != saved.watchReport?.version {
            write("Watch says: \(report.state.rawValue), last number \(report.lastNumber), handover version \(report.version)")
        }
        var next = saved
        next.watchReport = report
        if next != saved { _ = save(next) }
        if report.revision < mode.revision || (isActive && report.needsSettings == true && lastSettings != nil) { repeatMessage() }
    }

    private func unlockCode(of sensorUID: Data) -> UInt32? {
        if let state = numbers.current, state.sensorUID == sensorUID { return state.unlockCode }
        if let profile = savedProfiles.first(where: { $0.sensorUID == sensorUID }) { return profile.unlockCode }
        guard case .ready(let profile) = readSensor(), profile.sensorUID == sensorUID else { return nil }
        return profile.unlockCode
    }

    /// The Watch follows another mode: it missed a change, or this iPhone lost its own, for example with a new installation.
    private func correct(_ report: Auto.WatchReport) {
        if !isActive, !isManualHandoverActive() { raiseStockNumber(report.lastNumber, report.sensorUID) }
        guard isActive || report.isEnabled else { return }
        var next = saved
        let mode = saved.mode ?? .init(generation: report.generation, revision: 0, isEnabled: false, sensorUID: report.sensorUID, profile: Data())
        if mode.revision <= report.revision {
            // The Watch ignores a message that isn't newer than what it follows.
            next.mode = .init(generation: mode.generation, revision: max(nextRevision, report.revision + 1), isEnabled: mode.isEnabled,
                              sensorUID: mode.sensorUID, profile: mode.profile)
            guard save(next) else { return }
        }
        repeatMessage()
    }

    private func repeatMessage() {
        if isDue(after: Self.repeatInterval) { sendMessage() }
    }

    // MARK: - First meeting

    /// A connected sensor is invisible to the Watch, so the iPhone lets go for a moment.
    func receive(_ request: Auto.MeetingRequest) {
        guard isLoaded(), isActive, request.generation == saved.mode?.generation else { return }
        if request.isFinished {
            write("the Watch stopped looking for the sensor")
            return takeBack()
        }
        let now = now()
        let isTooSoon = lastMeetingAt.map { abs(now.timeIntervalSince($0)) < Auto.Limits.meetingInterval } ?? false
        var refusal: Auto.MeetingRefusal?
        if isTooSoon { refusal = .tooSoon }
        else if let reading = latestReading(), abs(now.timeIntervalSince(reading.date)) <= Auto.Limits.meetingReadingAge {
            if reading.mgDl <= lowLimit() { refusal = .glucoseIsLow }
        } else { refusal = .noRecentReading }
        // Without the sensor's age the Watch could not connect after the meeting.
        if refusal == nil, numbers.current?.anchor == nil { refusal = .noRecentReading }
        if refusal == nil, !letGo(Auto.Limits.meetingPause) { refusal = .notConnected }
        if let refusal {
            write("the Watch wants to meet the sensor, NOT letting go: \(refusal.rawValue)")
            return sendLive(Auto.MeetingAnswer(generation: request.generation, refusal: refusal).payload)
        }
        lastMeetingAt = now
        write("letting go of the sensor for at most \(Int(Auto.Limits.meetingPause)) s, so that the Watch can meet it")
    }

    // MARK: - Readings from the Watch

    /// Nil without readings of this mode for the active sensor. A manual handover checks its own readings.
    /// Also accepts readings from before the mode was turned off.
    func importableReadings(_ readings: [DirectWatchBgReading], activeSensorID: String, sensorStartDate: Date) -> DirectWatchImportBatch? {
        let readings = readings.filter { $0.isAutomatic == true }
        guard !readings.isEmpty, isLoaded(), let profile = Self.profile(of: saved.mode), profile.binding.sensorSessionID == activeSensorID else { return nil }
        let latest = now().addingTimeInterval(Auto.Limits.clockTolerance)
        let accepted = readings.filter {
            $0.matchesImportSession(profile.physicalSensorSessionId, latestAllowedMeasurement: latest, earliestAllowedMeasurement: sensorStartDate)
                && Self.isUsable($0, of: profile)
        }
        guard !accepted.isEmpty else { return nil }
        return DirectWatchImportBatch(readings: accepted, source: .init(transmitterType: .Libre2, deviceName: profile.advertisementName),
                                      historyOnly: false)
    }

    /// Without the values: the log can be shared.
    func readingsImported(_ readings: [DirectWatchBgReading]) {
        let dates = readings.filter { $0.isAutomatic == true }.map(\.timeStamp)
        guard let first = dates.min(), let last = dates.max() else { return }
        write("saved \(dates.count) readings of the Watch, measured \(first.ISO8601Format()) to \(last.ISO8601Format())")
    }

    /// Readings of sensors that are no longer active, with the sensor session they belong to. They only complete the history.
    func earlierReadings(_ readings: [DirectWatchBgReading], activeSensorID: String) -> [(sensorID: String, deviceName: String, readings: [DirectWatchBgReading])] {
        guard isLoaded() else { return [] }
        return savedProfiles.filter { $0.binding.sensorSessionID != activeSensorID }.compactMap { profile in
            // While the end can't be read, the Watch keeps them.
            guard let end = try? lastAllowedDate(of: profile) else { return nil }
            let accepted = readings.filter {
                $0.isAutomatic == true && $0.physicalSensorSessionId == profile.physicalSensorSessionId && Self.isUsable($0, of: profile)
                    && $0.timeStamp >= profile.sensorStartDate && $0.timeStamp <= end
            }
            return accepted.isEmpty ? nil : (profile.binding.sensorSessionID, profile.advertisementName, accepted)
        }
    }

    /// Without an end, readings can still not be from the future.
    private func lastAllowedDate(of profile: DirectWatchLibre2Profile) throws -> Date {
        min(try readSensorEnd(profile.binding.sensorSessionID) ?? now(), now()).addingTimeInterval(Auto.Limits.clockTolerance)
    }

    /// Readings that can never be accepted: of a sensor that is certainly unknown or deleted, from after its end, or without
    /// a usable value.
    func refusedReadings(_ readings: [DirectWatchBgReading], activeSensorID: String?) -> [String] {
        // Without any known sensor, the saved state was lost, and the mode will learn the active sensor again.
        guard isLoaded(), let activeSensorID, !savedProfiles.isEmpty else { return [] }
        let profiles = savedProfiles
        return readings.filter { reading in
            guard reading.isAutomatic == true else { return false }
            guard let profile = profiles.first(where: { $0.physicalSensorSessionId == reading.physicalSensorSessionId }) else {
                return !reading.physicalSensorSessionId.hasSuffix(activeSensorID)
            }
            if !Self.isUsable(reading, of: profile) { return true }
            guard let end = try? readSensorEnd(profile.binding.sensorSessionID) else { return false }
            return reading.timeStamp > end.addingTimeInterval(Auto.Limits.clockTolerance)
        }.map(\.id)
    }

    private var savedProfiles: [DirectWatchLibre2Profile] {
        ([saved.mode].compactMap { $0 } + (saved.earlierModes ?? [])).compactMap { Self.profile(of: $0) }
    }

    private static func isUsable(_ reading: DirectWatchBgReading, of profile: DirectWatchLibre2Profile) -> Bool {
        Auto.sensorMinute(ofReadingID: reading.id, prefix: profile.readingIDPrefix) != nil
            && reading.mgDl > 0 && reading.mgDl <= ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit
            && reading.watchAdjustment?.isValid != false
    }

    // MARK: - Storage

    private func save(_ next: Saved) -> Bool {
        guard !loadFailed else { return false }
        do {
            try DirectWatchSettings.writeJSONAtomically(next, to: url)
            saved = next
            return true
        } catch {
            write("the state could not be saved: \(error.localizedDescription)")
            return false
        }
    }

    private func write(_ message: String) { journal.write(message, at: now()) }
}
