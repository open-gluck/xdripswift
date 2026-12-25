//
//  HandoverSpike.swift
//  xdripswift
//

// Debug tests for an automatic Libre 2 handover between the iPhone and the Watch. Everything is off by default.

import Foundation

/// Answers two questions with a real sensor: does it accept skipped unlock numbers, and does watchOS keep waiting for it?
enum HandoverSpike {
    enum Device: UInt16 { case phone = 0, watch = 1 }

    /// What a device needs to reach the sensor on its own. Each device saves its own Bluetooth identifier.
    struct Sensor: Codable, Equatable {
        let uid: Data
        let peripheralID: UUID
        let name: String?
        let startDate: Date

        /// Rounded to the nearest minute. Connections happen close to the second on which a sensor minute starts,
        /// so rounding down could give the same minute twice and let one device send a lower number than the other.
        func age(at date: Date) -> Int { Int((date.timeIntervalSince(startDate) / 60).rounded()) }
    }

    static let changed = Notification.Name("HandoverSpikeChanged")
    static let maximumLogLines = 400

    private static let ageBasedKey = "handoverSpike.ageBasedNumbers"
    private static let sensorKey = "handoverSpike.sensor"
    private static let logKey = "handoverSpike.log"

    static var device: Device {
        #if os(watchOS)
        .watch
        #else
        .phone
        #endif
    }

    /// Shown on both screens and in the log, because the iPhone can reinstall an older Watch app.
    static let version = 4

    // MARK: - Unlock numbers

    /// Both devices derive the number from the sensor age, so neither needs to know what the other used.
    /// The iPhone uses even numbers and the Watch odd ones. Two per minute stay below the 16-bit limit for 22 days.
    static func ageBasedCounter(after current: UInt16, sensorAge: Int, device: Device) -> UInt16? {
        guard current < UInt16.max, sensorAge >= 0,
              let base = UInt16(exactly: sensorAge * 2), base < UInt16.max - 1 else { return nil }
        let fromAge = base + device.rawValue
        guard fromAge <= current else { return fromAge }
        // A retry within the same minute must stay on this device's own even or odd numbers.
        let step: UInt16 = (current + 1) % 2 == device.rawValue ? 1 : 2
        let (next, overflow) = current.addingReportingOverflow(step)
        return overflow ? nil : next
    }

    static var usesAgeBasedNumbers: Bool {
        get { UserDefaults.standard.bool(forKey: ageBasedKey) }
        set {
            guard newValue != usesAgeBasedNumbers else { return }
            UserDefaults.standard.set(newValue, forKey: ageBasedKey)
            log("Age-based unlock numbers turned \(newValue ? "on" : "off")")
        }
    }

    /// Returns the stock next number unless the test is on and the age of this exact sensor is known.
    static func nextCounter(after current: UInt16, sensorUID: Data, now: Date = .now) -> UInt16 {
        guard usesAgeBasedNumbers else { return current + 1 }
        guard let sensor, sensor.uid == sensorUID,
              let counter = ageBasedCounter(after: current, sensorAge: sensor.age(at: now), device: device) else {
            log("Sensor age unknown, using the normal next number")
            return current + 1
        }
        return counter
    }

    // MARK: - Saved sensor

    static var sensor: Sensor? {
        UserDefaults.standard.data(forKey: sensorKey).flatMap { try? JSONDecoder().decode(Sensor.self, from: $0) }
    }

    static func save(_ sensor: Sensor) {
        guard let data = try? JSONEncoder().encode(sensor) else { return }
        UserDefaults.standard.set(data, forKey: sensorKey)
    }

    // MARK: - Connection events from the stock transmitter

    /// The state of the current connection. Only used on the main queue.
    private static var attempt: (counter: UInt16, startedAt: Date, lastMinute: UInt16?)?
    private(set) static weak var transmitter: CGMLibre2Transmitter?

    static func unlockSent(_ counter: UInt16, previous: UInt16, by transmitter: CGMLibre2Transmitter) {
        let now = Date()
        DispatchQueue.main.async { [weak transmitter] in
            self.transmitter = transmitter
            attempt = (counter, now, nil)
            log("Connected, sending unlock number \(counter) (previous \(previous), skipped \(Int(counter) - Int(previous) - 1))", at: now)
        }
    }

    static func frameReceived(sensorMinute: UInt16, sensorUID: Data, address: String?, name: String?, at date: Date,
                              by transmitter: CGMLibre2Transmitter) {
        DispatchQueue.main.async { [weak transmitter] in
            self.transmitter = transmitter
            if let id = address.flatMap(UUID.init(uuidString:)) {
                save(.init(uid: sensorUID, peripheralID: id, name: name,
                           startDate: date.addingTimeInterval(-Double(sensorMinute) * 60)))
            }
            guard let current = attempt else { return }
            attempt?.lastMinute = sensorMinute
            if current.lastMinute == nil {
                log("Reading received at sensor minute \(sensorMinute): number \(current.counter) ACCEPTED", at: date)
            }
        }
    }

    static func bluetoothChanged(isOn: Bool) {
        let now = Date()
        DispatchQueue.main.async {
            let last = attempt?.lastMinute.map { ", last reading at sensor minute \($0)" } ?? ""
            log("Bluetooth is \(isOn ? "on" : "off or unavailable")\(last)", at: now)
        }
    }

    static func disconnected(error: Error?) {
        let now = Date()
        DispatchQueue.main.async {
            guard let ended = attempt else { return }
            attempt = nil
            let seconds = Int(now.timeIntervalSince(ended.startedAt))
            let result = ended.lastMinute.map { "last reading at sensor minute \($0)" }
                ?? "NO READING with number \(ended.counter)"
            log("Disconnected after \(seconds) s, \(result)\(describe(error))", at: now)
        }
    }

    static func describe(_ error: Error?) -> String {
        (error as NSError?).map { ", error \($0.domain)/\($0.code)" } ?? ""
    }

    // MARK: - Log

    static var logLines: [String] { UserDefaults.standard.stringArray(forKey: logKey) ?? [] }

    static func log(_ message: String, at date: Date = .now) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { log(message, at: date) }
            return
        }
        var lines = logLines
        lines.append("\(date.formatted(.iso8601)) \(message)")
        UserDefaults.standard.set(Array(lines.suffix(maximumLogLines)), forKey: logKey)
        #if os(watchOS)
        MainActor.assumeIsolated { HandoverSpikeWaiter.shared.journal?("Handover spike: \(message)") }
        #endif
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static func clearLog() {
        UserDefaults.standard.removeObject(forKey: logKey)
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
