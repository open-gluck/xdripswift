//
//  DirectWatchAutoHandoverController.swift
//  xDrip4iOS Watch app
//

// Runs the automatic Libre 2 handover on the Watch: wait, take over, hold, release. The rules are in DirectWatchAutoHandover.

import Foundation

#if os(iOS)
@testable import xdrip
#endif

extension DirectWatchAutoHandover {
    enum LinkState: String, Sendable { case disconnected, connecting, connected, disconnecting }

    /// Delivered on the main queue, in the order in which they happened.
    enum RadioEvent {
        case bluetooth(isOn: Bool)
        /// The stock transmitter wants to connect, or a check asked for the state of the link.
        case requestNeeded(LinkState)
        /// watchOS doesn't know the saved Bluetooth identifier.
        case sensorUnknown
        case connected
        /// The app was relaunched while the sensor kept sending.
        case stillStreaming
        case numberReserved(UInt16, previous: UInt16)
        case numberRefused(NumberRefusal, previous: UInt16)
        case failed(String)
        case disconnected(String)
        /// The newest sample of a frame comes first, then the history in it.
        case sample(DirectWatchBgReading)
        case frameFinished
    }
}

@MainActor protocol DirectWatchAutoHandoverRadio: AnyObject {
    var onEvent: ((DirectWatchAutoHandover.RadioEvent) -> Void)? { get set }
    /// Without `mayUnlock`, it is only started to cancel a request left by an earlier run.
    func begin(anchor: DirectWatchAutoHandover.Anchor, mayUnlock: Bool)
    func updateAnchor(_ anchor: DirectWatchAutoHandover.Anchor)
    /// Answered with `requestNeeded`.
    func checkConnection()
    /// Does nothing while a request is pending or the link is up.
    func requestConnection(startDelay: Int)
    func disconnect()
    /// Disconnects and cancels a pending request.
    func end() async
}

@MainActor final class DirectWatchAutoHandoverController {
    typealias Auto = DirectWatchAutoHandover
    typealias Alerts = DirectWatchMessages.GrantRequest.Settings.Alerts

    struct Saved: Codable, Equatable {
        var record: Auto.WatchRecord
        /// watchOS can keep a request while the app is not running, and would relaunch the app for it.
        var mayHavePendingRequest = false
        var alerts: Alerts?
        var adjustment: WatchCollectionAdjustment?
        /// Names the upload settings that belong to this mode. The settings themselves are kept by the uploaders.
        var uploadRevision: Double?
    }

    /// What arrives with a message from the iPhone. Nil means unchanged.
    struct Settings {
        var alerts: Alerts?
        var adjustment: WatchCollectionAdjustment?
        var uploadRevision: Double?
    }

    private struct Connection {
        var hasReading = false
        var wasRefused = false
        var lastFrameAt: Date?
    }

    var log: (String) -> Void = { _ in }
    /// Stores a reading of the given collection period. Returns false when it could not be saved.
    var deliver: (DirectWatchBgReading, UUID) -> Bool = { _, _ in true }
    var onChange: () -> Void = {}
    var onEpisodeEnded: (UUID) -> Void = { _ in }
    /// The mode is off and its last request is cancelled, so the Watch can no longer take the sensor.
    var onStopped: () -> Void = {}
    var battery: () -> String = { "" }

    private(set) var saved: Saved?
    private let url: URL
    private let now: () -> Date
    private let makeRadio: (Data, UUID, @escaping @MainActor @Sendable (String) -> Void) -> (any DirectWatchAutoHandoverRadio)?
    private var radio: (any DirectWatchAutoHandoverRadio)?
    private var ending: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var loadFailed = false
    private var isLinkKnown = false
    private var isSensorUnknown = false
    private var isReleasing = false
    private var connection: Connection?
    private var frame: (time: Date, gap: TimeInterval)?
    private var lastReason: String?

    init(
        directory: URL, now: @escaping () -> Date = { Date() },
        makeRadio: @escaping (Data, UUID, @escaping @MainActor @Sendable (String) -> Void) -> (any DirectWatchAutoHandoverRadio)?
    ) {
        url = directory.appendingPathComponent("direct-watch-auto-handover.json")
        self.now = now
        self.makeRadio = makeRadio
        do { saved = try Auto.load(Saved.self, from: url) } catch { loadFailed = true }
    }

    // MARK: - State for the collector and the screens

    var isEnabled: Bool { saved?.record.mode.isEnabled == true }
    var isHolding: Bool { isEnabled && saved?.record.phase == .holding }
    /// Set only while the Watch collects.
    var collectingEpisode: UUID? { isHolding ? saved?.record.episode : nil }
    var holdStartedAt: Date? { isHolding ? saved?.record.holdStartedAt : nil }
    var alerts: Alerts? { isEnabled ? saved?.alerts : nil }
    var profile: DirectWatchLibre2Profile? {
        guard isEnabled, let data = saved?.record.mode.profile else { return nil }
        return try? JSONDecoder().decode(DirectWatchLibre2Profile.self, from: data)
    }

    /// Nil when the mode was never used.
    var state: Auto.WatchState? {
        if loadFailed { return .unreadable }
        guard let record = saved?.record else { return nil }
        guard isEnabled else { return .off }
        guard record.peripheralID != nil, !isSensorUnknown else { return .notMet }
        switch record.phase {
        case .holding: return .holding
        case .released: return .released
        case .waiting: return .waiting
        }
    }

    // MARK: - First meeting

    /// Set while the Watch needs to see the sensor once.
    var sensorToMeet: (generation: UUID, name: String)? {
        guard state == .notMet, let mode = saved?.record.mode, let profile else { return nil }
        return (mode.generation, profile.advertisementName)
    }

    func sensorMet(_ peripheralID: UUID, generation: UUID) {
        guard let sensorToMeet, sensorToMeet.generation == generation, var next = saved else { return }
        next.record.met(peripheralID, at: now())
        guard save(next) else { return }
        write("MET the sensor, the iPhone gets it back first")
        endRadio()
        startRadio()
        onChange()
    }

    // MARK: - On and off

    /// Call once at launch. `isAllowed` is false while another Watch collection is set up.
    func launch(isAllowed: Bool) {
        if loadFailed { write("OFF, the saved state could not be read") }
        guard let saved else { return }
        if isEnabled, !isAllowed { return turnOff("another Watch collection is set up") }
        guard isEnabled || saved.mayHavePendingRequest else { return }
        write("app started, \(isEnabled ? saved.record.phase.rawValue : "off, cancelling the pending request")")
        startRadio()
    }

    func turnOn(_ record: Auto.WatchRecord, alerts: Alerts? = nil, adjustment: WatchCollectionAdjustment? = nil) -> Bool {
        if isEnabled { turnOff("replaced") }
        let mayHavePendingRequest = saved?.mayHavePendingRequest ?? false
        guard save(Saved(record: record, mayHavePendingRequest: mayHavePendingRequest, alerts: alerts, adjustment: adjustment,
                         uploadRevision: saved?.uploadRevision)) else { return false }
        loadFailed = false
        write("ON, \(record.canConnect ? "waiting for the sensor" : "NOT MET: the Watch has not met this sensor yet"), \(battery())")
        startRadio()
        onChange()
        return true
    }

    func turnOff(_ reason: String) {
        guard isEnabled, var next = saved else { return }
        let episode = collectingEpisode
        next.record.turnOff()
        // Stop also when this cannot be saved. The next launch then starts again.
        if !save(next) { saved = next }
        recheck?.cancel()
        write("OFF: \(reason), \(battery())")
        if isLinkKnown { endRadio() } else { startRadio() }
        if let episode { onEpisodeEnded(episode) }
        onChange()
    }

    // MARK: - Messages from the iPhone

    /// `knownPeripheralID` must belong to the sensor of the message. `isAllowed` is false while the Watch collects in another way.
    func receive(_ message: Auto.PhoneMessage, settings: Settings?, knownPeripheralID: UUID?, isAllowed: Bool) {
        let now = now()
        let mode = message.mode
        guard isAllowed || !mode.isEnabled else {
            return write("message ignored, another Watch collection is set up")
        }
        if saved == nil || loadFailed {
            let record = Auto.WatchRecord(mode: mode, peripheralID: knownPeripheralID, anchor: message.anchor)
            if mode.isEnabled {
                _ = turnOn(record, alerts: settings?.alerts, adjustment: settings?.adjustment)
            } else if save(Saved(record: record)) {
                loadFailed = false
            }
        } else if var record = saved?.record, record.apply(mode) {
            changeMode(to: record, isNewCollection: record.mode.generation != saved?.record.mode.generation, settings: settings)
        }
        guard isEnabled, var next = saved, next.record.mode.generation == mode.generation else { return }

        if let anchor = message.anchor { next.record.apply(anchor, at: now) }
        if next.record.peripheralID == nil { next.record.peripheralID = knownPeripheralID }
        if next.record.apply(message.evidence, at: now) {
            let news = message.evidence
            let reading = news.lastOwnReadingAt.map { "\(Int(now.timeIntervalSince($0))) s ago" } ?? "none"
            write("iPhone news, \(Int(now.timeIntervalSince(news.measuredAt))) s old: Bluetooth \(news.isBluetoothOn ? "on" : "off"), "
                + "sensor link \(news.isLinkEnabled ? "on" : "off"), last own reading \(reading)")
        }
        if let settings {
            next.alerts = settings.alerts ?? next.alerts
            next.adjustment = settings.adjustment ?? next.adjustment
            next.uploadRevision = settings.uploadRevision ?? next.uploadRevision
        }
        guard next != saved else { return }
        if !save(next) { saved = next }
        if let anchor = next.record.anchor { radio?.updateAnchor(anchor) }
        startRadio()
        onChange()
    }

    private func changeMode(to record: Auto.WatchRecord, isNewCollection: Bool, settings: Settings?) {
        guard var next = saved else { return }
        guard record.mode.isEnabled else {
            turnOff("the iPhone turned it off")
            // Keep the revision, so that the report confirms this message and an older one cannot turn it on again.
            guard var off = saved else { return }
            off.record = record
            off.record.turnOff()
            if !save(off) { saved = off }
            return
        }
        guard isEnabled, !isNewCollection else {
            _ = turnOn(record, alerts: settings?.alerts ?? next.alerts, adjustment: settings?.adjustment ?? next.adjustment)
            return
        }
        let needsNewRadio = record.mode.profile != next.record.mode.profile
        next.record = record
        guard save(next) else { return }
        write("settings of the iPhone changed")
        guard needsNewRadio, radio != nil else { return }
        endRadio()
        startRadio()
    }

    /// Sent to the iPhone with other messages.
    func report(lastNumber: UInt16) -> Auto.WatchReport? {
        guard let mode = saved?.record.mode else { return nil }
        // A request that is still being cancelled could connect once more.
        let isStopped = !isEnabled && saved?.mayHavePendingRequest != true
        return Auto.WatchReport(generation: mode.generation, revision: mode.revision, isEnabled: !isStopped,
                                sensorUID: mode.sensorUID, lastNumber: lastNumber, state: state ?? .off)
    }

    /// Keeps the revision of uploads that may still have to be delivered after the mode was turned off.
    func uploadsFinished() {
        guard !isEnabled, var next = saved, next.uploadRevision != nil else { return }
        next.uploadRevision = nil
        _ = save(next)
    }

    private func startRadio() {
        // The previous radio uses the same restoration identifier, so it has to be gone first.
        if let ending {
            Task { [weak self] in
                await ending.value
                self?.startRadio()
            }
            return
        }
        guard radio == nil, var next = saved, isEnabled || next.mayHavePendingRequest,
              next.record.peripheralID != nil, let anchor = next.record.anchor, let id = next.record.peripheralID else { return }
        guard let radio = makeRadio(next.record.mode.profile, id, { [weak self] in self?.log($0) }) else {
            return turnOff("the saved sensor data cannot be used")
        }
        next.mayHavePendingRequest = true
        guard save(next) else { return }
        (isLinkKnown, isSensorUnknown, isReleasing, connection, frame, lastReason) = (false, false, false, nil, nil, nil)
        self.radio = radio
        radio.onEvent = { [weak self] in self?.handle($0) }
        radio.begin(anchor: anchor, mayUnlock: isEnabled)
    }

    private func endRadio() {
        guard let radio else { return }
        self.radio = nil
        radio.onEvent = nil
        isLinkKnown = false
        connection = nil
        ending = Task { [weak self] in
            await radio.end()
            guard let self else { return }
            self.ending = nil
            guard !self.isEnabled, var next = self.saved else { return }
            next.mayHavePendingRequest = false
            _ = self.save(next)
            self.write("pending request cancelled")
            self.onStopped()
        }
    }

    // MARK: - Checks

    /// Call when the app is opened, and after a Bluetooth wake.
    func check(_ trigger: String) {
        guard isEnabled, var record = saved?.record else { return }
        if record.resumeDelaysIfDue(at: now()) {
            write("delayed requests are tried again")
            update(record)
        }
        radio?.checkConnection()
        let gap = record.gapWhileConnected(at: now())
        guard connection != nil, !isReleasing, gap > Auto.Limits.maximumGapWhileConnected else { return }
        write("UNHEALTHY: connected without a reading for \(Int(gap)) s (\(trigger))")
        if record.phase == .holding { decide(gap: gap) } else { radio?.disconnect() }
    }

    /// Keeps the Bluetooth task open until a reading is handled or a release is confirmed, within the time watchOS allows.
    func handleWake() async {
        guard radio != nil || ending != nil else { return }
        for _ in 0..<15 {
            guard isBusy, !Task.isCancelled else { break }
            do { try await Task.sleep(for: .seconds(1)) } catch { break }
        }
        check("Bluetooth wake")
        // The answer to the check can submit a new request.
        try? await Task.sleep(for: .milliseconds(300))
    }

    private var isBusy: Bool {
        guard radio != nil else { return ending != nil }
        guard isLinkKnown || isSensorUnknown, !isReleasing else { return true }
        guard let connection else { return false }
        return connection.lastFrameAt.map { now().timeIntervalSince($0) > 20 } ?? true
    }

    // MARK: - Radio events

    private func handle(_ event: Auto.RadioEvent) {
        guard var record = saved?.record else { return }
        let now = now()
        guard isEnabled else {
            // Turned off before Bluetooth was ready. Only the pending request is left to cancel.
            switch event {
            case .requestNeeded, .sensorUnknown, .connected: endRadio()
            default: break
            }
            return
        }
        switch event {
        case .bluetooth(let isOn):
            write("Bluetooth \(isOn ? "on" : "off or unavailable")")
            guard !isOn else { return }
            // Core Bluetooth forgets every request and connection, without a callback.
            isLinkKnown = false
            isReleasing = false
            connection = nil
            record.linkLost()
            update(record)

        case .requestNeeded(let state):
            isLinkKnown = true
            isSensorUnknown = false
            requestNeeded(state, record: record, at: now)

        case .sensorUnknown:
            guard !isSensorUnknown else { return }
            isSensorUnknown = true
            write("NOT MET: watchOS doesn't know this sensor")
            onChange()

        case .connected:
            isLinkKnown = true
            isReleasing = false
            connection = Connection()
            var detail = ""
            if let release = record.pendingRelease {
                detail = ", \(Int(now.timeIntervalSince(release.releasedAt))) s after the release, "
                    + "delay \(Int(Auto.Limits.releaseDelay)) s, \(Int(now.timeIntervalSince(release.endsAt))) s after its end"
            }
            write("connected\(detail)")
            let timing = record.connected(at: now)
            update(record)
            if timing != .expected { write("EARLY: watchOS connected before the delay was over (\(record.delayReason?.rawValue ?? ""))") }
            if timing == .delayStoppedWorking { write("DELAYS OFF: too many early connections, the Watch keeps the sensor for 24 h") }

        case .stillStreaming:
            adoptConnection(record, at: now)
            write("the sensor kept sending while the app was restarted")

        case .numberReserved(let number, let previous):
            write("sending unlock number \(number) (previous \(previous))")

        case .numberRefused(let refusal, let previous):
            connection?.wasRefused = true
            record.numberRefused(refusal, at: now)
            update(record)
            write("NO UNLOCK: \(refusal.rawValue) (previous \(previous))")

        case .failed(let error):
            connection = nil
            if case .delayed = record.nextRequest(at: now) {
                record.delayRefused(at: now)
                write("DELAYS OFF: the delayed request failed\(error), the Watch keeps the sensor for 24 h")
            } else {
                record.connectionEndedWithoutReading(at: now)
                write("connection failed\(error)")
            }
            record.linkLost()
            update(record)

        case .disconnected(let error):
            disconnected(error, record: record, at: now)

        case .sample(let reading):
            received(reading, record: record)

        case .frameFinished:
            connection?.lastFrameAt = now
            guard let frame else { return }
            self.frame = nil
            decide(gap: frame.gap)
        }
    }

    private func requestNeeded(_ state: Auto.LinkState, record: Auto.WatchRecord, at now: Date) {
        switch state {
        case .connecting:
            write("request still pending")
        case .disconnecting:
            break // The disconnect callback asks again.
        case .connected:
            // A release that was saved but not carried out before the app ended, or whose callback was missed.
            if isReleasing || (connection == nil && record.phase == .released && record.nextRequest(at: now) != .now) {
                isReleasing = true
                write("still connected after the release, disconnecting again")
                radio?.disconnect()
            } else {
                adoptConnection(record, at: now)
            }
        case .disconnected:
            isReleasing = false
            connection = nil
            let reason = record.delayReason.map { ", \($0.rawValue)" } ?? ""
            switch record.nextRequest(at: now) {
            case .now:
                write("request submitted")
                radio?.requestConnection(startDelay: 0)
            case .delayed(let seconds):
                write("request submitted with a \(seconds) s delay\(reason)")
                radio?.requestConnection(startDelay: seconds)
            case .notBefore(let date):
                let seconds = max(1, date.timeIntervalSince(now))
                write("NO REQUEST for \(Int(seconds)) s, because delayed requests don't work\(reason)")
                // Only helps while the app happens to be awake. Each wake checks again anyway.
                recheck?.cancel()
                recheck = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    self?.check("timer")
                }
            }
        }
    }

    private func adoptConnection(_ record: Auto.WatchRecord, at now: Date) {
        guard connection == nil else { return }
        var record = record
        connection = Connection()
        record.adoptConnection(at: now)
        update(record)
    }

    private func disconnected(_ error: String, record: Auto.WatchRecord, at now: Date) {
        var record = record
        let ended = connection
        connection = nil
        frame = nil
        if isReleasing {
            isReleasing = false
            write("released, the iPhone goes first")
        } else {
            if let ended, !ended.hasReading, !ended.wasRefused {
                record.connectionEndedWithoutReading(at: now)
                write("disconnected WITHOUT A READING\(error)\(record.delayReason == .noReadings ? ", pausing" : "")")
            } else {
                write("disconnected\(error)")
            }
        }
        record.linkLost()
        update(record)
        onChange()
    }

    private func received(_ reading: DirectWatchBgReading, record: Auto.WatchRecord) {
        // A frame can still arrive between a release and the disconnect. It must not take the sensor back.
        guard !isReleasing else { return }
        var record = record
        if reading.isWatchBackfill {
            guard frame != nil, let episode = record.episode, let start = record.holdStartedAt,
                  Auto.permitsBackfill(measuredAt: reading.timeStamp, takenOverAt: start,
                                       lastPhoneReadingAt: record.evidence?.lastOwnReadingAt) else { return }
            store(reading, episode: episode)
            return
        }
        guard let prefix = profile?.readingIDPrefix,
              let minute = Auto.sensorMinute(ofReadingID: reading.id, prefix: prefix) else { return }
        let gap = record.gapWhileConnected(at: reading.timeStamp)
        let wasHolding = record.phase == .holding
        let previousEpisode = record.episode
        record.readingReceived(sensorMinute: minute, at: reading.timeStamp)
        update(record)
        connection?.hasReading = true
        frame = (reading.timeStamp, gap)
        if let anchor = record.anchor { radio?.updateAnchor(anchor) }
        if !wasHolding {
            write("\(record.episode == previousEpisode ? "collecting again, same hold" : "TAKEOVER") at sensor minute \(minute), "
                + "failed tries \(record.failedTries), costly returns \(record.costlyReturns), \(battery())")
            lastReason = nil
        }
        if gap > Auto.Limits.maximumGapWhileConnected { write("UNHEALTHY: \(Int(gap)) s without a reading while connected") }
        guard let episode = record.episode else { return }
        store(reading, episode: episode)
        if !wasHolding { onChange() }
    }

    private func store(_ reading: DirectWatchBgReading, episode: UUID) {
        // Without storage the Watch would only keep the sensor from the iPhone.
        if isEnabled, !deliver(reading, episode) { turnOff("a reading could not be saved") }
    }

    private func decide(gap: TimeInterval) {
        guard isHolding, !isReleasing, var record = saved?.record else { return }
        let now = now()
        if record.resumeDelaysIfDue(at: now) {
            write("delayed requests are tried again")
            update(record)
        }
        let decision = record.releaseDecision(at: now, gap: gap)
        if decision.releases || decision.reason != lastReason { write(decision.summary) }
        lastReason = decision.reason
        guard decision.releases, var next = saved else { return }
        let episode = record.episode
        record.release(at: now)
        next.record = record
        // Without the saved delay, a relaunch would take the sensor back at once.
        guard save(next) else { return write("NOT RELEASED: the state could not be saved") }
        isReleasing = true
        write("RELEASE, \(battery())")
        radio?.disconnect()
        if let episode { onEpisodeEnded(episode) }
        onChange()
    }

    // MARK: - Storage

    private func update(_ record: Auto.WatchRecord) {
        guard var next = saved, next.record != record else { return }
        next.record = record
        // Continue with the new state in memory. Only a release depends on the saved copy.
        if !save(next) { saved = next }
    }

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

    private func write(_ message: String) { log("Auto handover: \(message)") }
}
