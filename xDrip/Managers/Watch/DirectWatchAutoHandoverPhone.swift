//
//  DirectWatchAutoHandoverPhone.swift
//  xdripswift
//

// The iPhone's side of the automatic Libre 2 handover: which sensor the Watch may take over, and what it must know for that.
// The iPhone keeps its own connection request open all the time, so it never has to give or take the sensor itself.

import CoreBluetooth
import Foundation

extension DirectWatchAutoHandover {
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
        private var lines: [String]

        init(directory: URL) {
            url = directory.appendingPathComponent("direct-watch-auto-phone.log")
            lines = (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        }

        func write(_ message: String, at date: Date) {
            lines.append("\(date.ISO8601Format()) iPhone auto handover: \(message)")
            if lines.count > Self.maximumLines { lines.removeFirst(lines.count - Self.maximumLines) }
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
        case manual, noSensor, notStarted, noAnswer, watchStopped, otherVersion, notMet, phoneHasSensor, watchHasSensor, searching, turningOff
    }

    private struct Saved: Codable, Equatable {
        /// The user's choice. The mode can still be off, for example during a manual handover.
        var isOn = false
        /// Kept after the mode is turned off, to accept readings that the Watch still has.
        var mode: Auto.Mode?
        var watchReport: Auto.WatchReport?
    }

    static let newsInterval: TimeInterval = 15 * 60
    /// The Watch can be unable to follow a change for a while. Its reports must not start an endless exchange.
    static let repeatInterval: TimeInterval = 60

    var readSensor: () -> Sensor = { .unknown }
    /// True from the start of a manual handover until the iPhone has the sensor back.
    var isManualHandoverActive: () -> Bool = { false }
    var isLinkEnabled: () -> Bool = { false }
    var readSettings: () -> Data? = { nil }
    /// Sends now when the Watch is reachable, and otherwise replaces the message that is still waiting for it.
    var send: ([String: Any]) -> Void = { _ in }
    /// The latest glucose value in mg/dL, with its date.
    var latestReading: () -> (mgDl: Double, date: Date)? = { nil }
    var lowLimit: () -> Double = { .infinity }
    /// Disconnects, and asks for the sensor again after this time at the latest.
    var letGo: (TimeInterval) -> Void = { _ in }
    var takeBack: () -> Void = {}
    /// The stock number must continue above this one.
    var raiseStockNumber: (UInt16) -> Void = { _ in }

    let journal: Auto.PhoneJournal
    private let numbers: Auto.PhoneNumbers
    private let url: URL
    private let now: () -> Date
    private var saved = Saved()
    private var isBluetoothOn = true
    private var isConnected = false
    private var lastNewsAt: Date?
    private var lastMeetingAt: Date?
    private var lastSettings: Data?

    init(directory: URL, numbers: Auto.PhoneNumbers, now: @escaping () -> Date = { Date() }) {
        url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        self.numbers = numbers
        self.now = now
        journal = Auto.PhoneJournal(directory: directory)
        do { saved = try Auto.load(Saved.self, from: url) ?? Saved() }
        catch { write("OFF, the saved state could not be read") }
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
            if case .ready = readSensor() { return .notStarted }
            return .noSensor
        }
        guard let report = watchReport, report.revision == mode.revision else { return .noAnswer }
        if report.version != Auto.version { return .otherVersion }
        guard report.isEnabled else { return .watchStopped }
        if report.state == .notMet { return .notMet }
        if isConnected { return .phoneHasSensor }
        return report.state == .holding ? .watchHasSensor : .searching
    }

    // MARK: - Mode

    @discardableResult func setOn(_ isOn: Bool) -> Bool {
        guard isOn != saved.isOn else { return true }
        var next = saved
        next.isOn = isOn
        guard save(next) else { return false }
        write(isOn ? "turned on by the user, \(Auto.build)" : "turned off by the user")
        refresh()
        return true
    }

    /// Call when the sensor, its connection or any setting may have changed. Sends only what is new.
    func refresh() {
        switch readSensor() {
        case _ where !saved.isOn: disable("the user turned it off")
        case _ where isManualHandoverActive(): disable("a manual handover is active")
        case .unavailable: disable("no usable Libre 2 sensor")
        case .unknown: break
        case .ready(let profile): enable(profile)
        }
        guard isActive else { return }
        // Settings contain credentials, so they are only compared here and never saved.
        if let settings = readSettings(), settings != lastSettings { sendMessage() }
    }

    /// After a new NFC scan the Watch starts again with the sensor's data of that scan.
    func sensorWasScanned() {
        guard isActive, case .ready(let profile) = readSensor() else { return refresh() }
        enable(profile, startsAgain: true)
    }

    private func enable(_ profile: DirectWatchLibre2Profile, startsAgain: Bool = false) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(profile) else { return }
        let old = saved.mode
        let isSameCollection = old?.isEnabled == true && old?.sensorUID == profile.sensorUID && !startsAgain
        guard !isSameCollection || old?.profile != data else { return }
        // First the numbers: the Watch must not start while the iPhone still counts in the stock way.
        guard numbers.turnOn(sensorUID: profile.sensorUID, unlockCode: profile.unlockCode) else {
            return write("NOT ON: the unlock numbers could not be saved")
        }
        let mode = Auto.Mode(generation: isSameCollection ? old?.generation ?? UUID() : UUID(), revision: nextRevision, isEnabled: true,
                             sensorUID: profile.sensorUID, profile: data)
        var next = saved
        next.mode = mode
        guard save(next) else { return }
        write("\(isSameCollection ? "sensor settings changed" : "ON"), revision \(mode.revision)")
        sendMessage()
    }

    private func disable(_ reason: String) {
        guard let old = saved.mode, old.isEnabled else { return }
        var next = saved
        next.mode = Auto.Mode(generation: old.generation, revision: nextRevision, isEnabled: false, sensorUID: old.sensorUID, profile: old.profile)
        guard save(next) else { return }
        if !numbers.turnOff() { write("the unlock numbers could not be saved") }
        write("OFF: \(reason)")
        sendMessage()
    }

    private var nextRevision: Double { max(now().timeIntervalSince1970, (saved.mode?.revision ?? 0) + 1) }

    // MARK: - News for the Watch

    /// Goes with every answer to the Watch, so without the settings.
    var replyPayload: [String: Any] {
        guard isActive || watchReport?.isEnabled == true else { return [:] }
        return message?.payload ?? [:]
    }

    private var message: Auto.PhoneMessage? {
        guard let mode = saved.mode else { return nil }
        let state = numbers.current.flatMap { $0.sensorUID == mode.sensorUID ? $0 : nil }
        // The anchor comes from the iPhone's own frames only, so its time is also that of the last own reading.
        let evidence = Auto.PhoneEvidence(generation: mode.generation, sensorUID: mode.sensorUID, measuredAt: now(), isBluetoothOn: isBluetoothOn,
                                          isLinkEnabled: isLinkEnabled(), lastOwnReadingAt: state?.anchor?.receivedAt)
        return Auto.PhoneMessage(mode: mode, anchor: state?.anchor, evidence: evidence)
    }

    private func sendMessage() {
        guard let message else { return }
        var payload = message.payload
        lastSettings = readSettings()
        if message.mode.isEnabled, let lastSettings { payload[Auto.PhoneMessage.settingsKey] = lastSettings }
        lastNewsAt = now()
        send(payload)
    }

    func handle(_ event: Auto.PhoneEvent) {
        guard saved.mode != nil else { return }
        switch event {
        case .bluetooth(let isOn):
            guard isOn != isBluetoothOn else { return }
            isBluetoothOn = isOn
            isConnected = false
            write("Bluetooth \(isOn ? "on" : "off or unavailable")")
        case .unlock(let number, let previous):
            return write("connected, sending unlock number \(number) (previous \(previous))")
        case .refused(let refusal):
            return write("NO UNLOCK: \(refusal.rawValue)")
        case .frame(let minute):
            let isFirst = !isConnected
            isConnected = true
            if isFirst { write("the iPhone has the sensor, sensor minute \(minute)") }
            guard isFirst || lastNewsAt.map({ now().timeIntervalSince($0) >= Self.newsInterval || $0 > now() }) ?? true else { return }
        case .disconnected(let error):
            isConnected = false
            write("disconnected\(error)")
        }
        if isActive { sendMessage() }
    }

    func receive(_ report: Auto.WatchReport) {
        guard let mode = saved.mode, report.generation == mode.generation, report.sensorUID == mode.sensorUID else {
            // The Watch missed a change, for example because its app was installed again.
            if isActive { repeatMessage() }
            return
        }
        numbers.watchUsed(report.lastNumber, sensorUID: report.sensorUID)
        // During a manual handover the number is part of what both devices agreed on. A later report confirms it again.
        if report.revision == mode.revision, !report.isEnabled, !mode.isEnabled, !isManualHandoverActive(),
           let floor = numbers.watchIsOff(sensorUID: report.sensorUID, lastNumber: report.lastNumber) {
            raiseStockNumber(floor)
            write("the Watch confirmed that it stopped, stock unlock numbers continue above \(floor)")
        }
        if report.state != saved.watchReport?.state || report.version != saved.watchReport?.version {
            write("Watch says: \(report.state.rawValue), last number \(report.lastNumber), handover version \(report.version)")
        }
        var next = saved
        next.watchReport = report
        if next != saved { _ = save(next) }
        if report.revision < mode.revision { repeatMessage() }
    }

    private func repeatMessage() {
        guard lastNewsAt.map({ now().timeIntervalSince($0) >= Self.repeatInterval || $0 > now() }) ?? true else { return }
        sendMessage()
    }

    // MARK: - First meeting

    /// A connected sensor is invisible to the Watch, so the iPhone lets go for a moment.
    func receive(_ request: Auto.MeetingRequest) {
        guard isActive, request.generation == saved.mode?.generation else { return }
        if request.isFinished {
            write("the Watch stopped looking for the sensor")
            return takeBack()
        }
        let now = now()
        let isTooSoon = lastMeetingAt.map { abs(now.timeIntervalSince($0)) < Auto.Limits.meetingInterval } ?? false
        let refusal: String?
        if !isConnected { refusal = "the iPhone isn't connected to it" }
        else if isTooSoon { refusal = "it was asked a short time ago" }
        else if let reading = latestReading(), abs(now.timeIntervalSince(reading.date)) <= Auto.Limits.meetingReadingAge {
            refusal = reading.mgDl > lowLimit() ? nil : "glucose is low"
        } else { refusal = "there is no recent reading" }
        if let refusal { return write("the Watch wants to meet the sensor, NOT letting go: \(refusal)") }
        lastMeetingAt = now
        write("letting go of the sensor for at most \(Int(Auto.Limits.meetingPause)) s, so that the Watch can meet it")
        letGo(Auto.Limits.meetingPause)
    }

    // MARK: - Readings from the Watch

    /// Nil when this mode was never used for the active sensor. Also accepts readings from before the mode was turned off.
    func importableReadings(_ readings: [DirectWatchBgReading], activeSensorID: String, sensorStartDate: Date) -> DirectWatchImportBatch? {
        guard let data = saved.mode?.profile, let profile = try? JSONDecoder().decode(DirectWatchLibre2Profile.self, from: data),
              profile.binding.sensorSessionID == activeSensorID else { return nil }
        let latest = now().addingTimeInterval(Auto.Limits.clockTolerance)
        let accepted = readings.filter {
            $0.matchesImportSession(profile.physicalSensorSessionId, latestAllowedMeasurement: latest, earliestAllowedMeasurement: sensorStartDate)
                && Auto.sensorMinute(ofReadingID: $0.id, prefix: profile.readingIDPrefix) != nil
                && $0.mgDl > 0 && $0.mgDl <= ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit
                && $0.watchAdjustment?.isValid != false
        }
        return DirectWatchImportBatch(readings: accepted, source: .init(transmitterType: .Libre2, deviceName: profile.advertisementName),
                                      historyOnly: false, uploadsLateReadings: true)
    }

    // MARK: - Storage

    private func save(_ next: Saved) -> Bool {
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
