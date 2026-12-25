//
//  HandoverSpikeWaiter.swift
//  xDrip4iOS Watch app
//

// Debug test: leave a connection request with watchOS while the iPhone holds the sensor, then log when it is granted.

import CoreBluetooth
import SwiftUI
import WatchKit

/// Waits for the sensor with its own Bluetooth manager. It lets go after one valid reading, so the iPhone can return.
/// With "Keep going" it then leaves a delayed request, so the iPhone gets the first chance to reconnect.
@MainActor
final class HandoverSpikeWaiter: NSObject, ObservableObject,
                                 @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = HandoverSpikeWaiter()
    static let refreshID = "handover-spike"

    private static let armedAtKey = "handoverSpike.armedAt"
    private static let failuresKey = "handoverSpike.failures"
    private static let refreshDueKey = "handoverSpike.refreshDue"
    private static let releasedAtKey = "handoverSpike.releasedAt"
    private static let earlyReturnsKey = "handoverSpike.earlyReturns"
    private static let keepGoingKey = "handoverSpike.keepGoing"
    private static let maximumFailures = 5
    private static let maximumEarlyReturns = 3
    private static let releaseDelay: TimeInterval = 135
    private static let refreshInterval: TimeInterval = 15 * 60

    @Published private(set) var isArmed = false
    @Published private(set) var status = "Off"
    @Published var keepsGoing = UserDefaults.standard.bool(forKey: keepGoingKey) {
        didSet { UserDefaults.standard.set(keepsGoing, forKey: Self.keepGoingKey) }
    }

    /// Copies spike messages to the Direct to Watch journal, so they are part of the exported Watch logs.
    var journal: ((String) -> Void)?
    var isCollecting: () -> Bool = { false }

    private let service = CBUUID(string: "FDE3")
    private let writeID = CBUUID(string: "F001")
    private let receiveID = CBUUID(string: "F002")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var sentCounter: UInt16?
    private var isReleasing = false
    private var assembler = Libre2FrameAssembler()

    private var armedAt: Date? { UserDefaults.standard.object(forKey: Self.armedAtKey) as? Date }
    private var releasedAt: Date? { UserDefaults.standard.object(forKey: Self.releasedAtKey) as? Date }

    // MARK: - Control

    func arm() {
        guard !isArmed else { return }
        guard !isCollecting() else { return refuse("Return collection to the iPhone first") }
        guard let sensor = HandoverSpike.sensor, sensor.uid == UserDefaults.standard.libreSensorUID,
              UserDefaults.standard.librePatchInfo != nil else {
            return refuse("Collect one reading on the Watch with this build first")
        }
        // The iPhone may have used any lower number, so only an age-based number is safe here.
        HandoverSpike.usesAgeBasedNumbers = true
        UserDefaults.standard.set(Date(), forKey: Self.armedAtKey)
        UserDefaults.standard.set(0, forKey: Self.failuresKey)
        UserDefaults.standard.set(0, forKey: Self.earlyReturnsKey)
        UserDefaults.standard.removeObject(forKey: Self.releasedAtKey)
        HandoverSpike.log("Waiting turned on, test version \(HandoverSpike.version), sensor age \(sensor.age(at: .now)) min, keep going \(keepsGoing ? "on" : "off"), \(battery)")
        begin()
        scheduleRefresh()
    }

    func disarm(_ reason: String) {
        guard isArmed || armedAt != nil else { return }
        UserDefaults.standard.removeObject(forKey: Self.armedAtKey)
        isArmed = false
        status = reason
        if let central {
            if central.isScanning { central.stopScan() }
            if let peripheral, central.state == .poweredOn { central.cancelPeripheralConnection(peripheral) }
            central.delegate = nil
        }
        peripheral?.delegate = nil
        peripheral = nil
        central = nil
        sentCounter = nil
        isReleasing = false
        HandoverSpike.log("Waiting stopped: \(reason), \(battery)")
    }

    /// watchOS can relaunch the app in the background to deliver the connection.
    func resumeIfArmed() {
        guard armedAt != nil, !isArmed else { return }
        HandoverSpike.log("App started while waiting, \(appState)")
        begin()
    }

    private func refuse(_ reason: String) {
        status = reason
        HandoverSpike.log("Cannot wait: \(reason)")
    }

    private func begin() {
        isArmed = true
        status = "Waiting for the sensor"
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: "xdrip.watch.handover-spike",
            CBCentralManagerOptionShowPowerAlertKey: false
        ])
    }

    private var appState: String {
        switch WKApplication.shared().applicationState {
        case .active: "app active"
        case .inactive: "app inactive"
        case .background: "app in background"
        @unknown default: "app state unknown"
        }
    }

    private var battery: String {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = false }
        return device.batteryLevel < 0 ? "battery unknown" : "battery \(Int((device.batteryLevel * 100).rounded()))%"
    }

    // MARK: - Waiting

    /// Seconds left of the iPhone's first chance after a release. Zero when the Watch may connect at once.
    private var remainingDelay: Int {
        guard let releasedAt else { return 0 }
        let elapsed = max(0, Date().timeIntervalSince(releasedAt))
        return elapsed < Self.releaseDelay ? Int((Self.releaseDelay - elapsed).rounded(.up)) : 0
    }

    /// Returns what was found, and submits a new request only when none is pending.
    @discardableResult private func ensureRequest() -> String {
        guard isArmed, let central else { return "off" }
        guard central.state == .poweredOn else { return "Bluetooth unavailable (state \(central.state.rawValue))" }
        if peripheral == nil, let id = HandoverSpike.sensor?.peripheralID {
            peripheral = central.retrievePeripherals(withIdentifiers: [id]).first
        }
        guard let peripheral else {
            if central.isScanning { return "still scanning" }
            central.scanForPeripherals(withServices: [service])
            return "sensor unknown to watchOS, scan started"
        }
        peripheral.delegate = self
        switch peripheral.state {
        case .connecting: return "request still pending"
        case .connected:
            if sentCounter == nil { peripheral.discoverServices([service]) }
            return "connected"
        default:
            var options: [String: Any] = [CBConnectPeripheralOptionNotifyOnConnectionKey: true,
                                          CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]
            let delay = remainingDelay
            // watchOS keeps this time itself, so the app doesn't have to stay awake for it.
            if delay > 0 { options[CBConnectPeripheralOptionStartDelayKey] = NSNumber(value: delay) }
            central.connect(peripheral, options: options)
            return delay > 0 ? "new request submitted with a \(delay) s delay" : "new request submitted"
        }
    }

    private func scheduleRefresh() {
        let due = Date().addingTimeInterval(Self.refreshInterval)
        UserDefaults.standard.set(due, forKey: Self.refreshDueKey)
        WKApplication.shared().scheduleBackgroundRefresh(withPreferredDate: due, userInfo: Self.refreshID as NSString) { error in
            if let error { HandoverSpike.log("Safety check could not be scheduled\(HandoverSpike.describe(error))") }
        }
    }

    func handleRefresh() async {
        guard armedAt != nil else { return }
        resumeIfArmed()
        // A manager created by this wake needs a moment to report its state.
        for _ in 0..<10 where central?.state == .unknown { try? await Task.sleep(for: .milliseconds(200)) }
        let due = UserDefaults.standard.object(forKey: Self.refreshDueKey) as? Date
        let late = due.map { "\(Int(Date().timeIntervalSince($0))) s late" } ?? "unscheduled"
        HandoverSpike.log("Safety check ran, \(late), \(battery): \(ensureRequest())")
        if isArmed { scheduleRefresh() }
    }

    /// Keep the Bluetooth task open until the unlock is answered, within the time watchOS allows.
    func holdForReading() async {
        guard armedAt != nil else { return }
        HandoverSpike.log("Woken by Bluetooth, \(appState)")
        resumeIfArmed()
        for _ in 0..<15 {
            // Also stay awake until a release has been confirmed and the delayed request is submitted.
            guard isArmed, !Task.isCancelled,
                  central?.state == .unknown || peripheral?.state == .connected || isReleasing else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    // MARK: - Bluetooth

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central === self.central else { return }
        peripheral = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?
            .first { $0.identifier == HandoverSpike.sensor?.peripheralID }
        HandoverSpike.log("watchOS restored the request: \(peripheral == nil ? "no sensor" : "sensor state \(peripheral!.state.rawValue)")")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        HandoverSpike.log("Bluetooth state \(central.state.rawValue): \(ensureRequest())")
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard central === self.central, let expected = HandoverSpike.sensor?.name,
              name?.caseInsensitiveCompare(expected) == .orderedSame else { return }
        central.stopScan()
        self.peripheral = peripheral
        HandoverSpike.log("Sensor found by scanning, signal \(RSSI): \(ensureRequest())")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral === self.peripheral else { return }
        let waited = armedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let sinceRelease = releasedAt.map { Int(Date().timeIntervalSince($0)) }
        let release = sinceRelease.map { ", \($0) s after the last release" } ?? ""
        HandoverSpike.log("CONNECTED (test version \(HandoverSpike.version)) to the sensor \(waited) s after waiting was turned on\(release), \(appState)")
        // If watchOS ignores the delay, stop instead of taking the sensor from the iPhone every minute.
        if let sinceRelease, sinceRelease < Int(Self.releaseDelay) - 5 {
            let early = UserDefaults.standard.integer(forKey: Self.earlyReturnsKey) + 1
            UserDefaults.standard.set(early, forKey: Self.earlyReturnsKey)
            HandoverSpike.log("DELAY NOT RESPECTED (\(early) of \(Self.maximumEarlyReturns))")
            guard early < Self.maximumEarlyReturns else { return disarm("Stopped, watchOS ignores the delay") }
        }
        status = "Connected"
        sentCounter = nil
        assembler = Libre2FrameAssembler()
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        // Some watches may refuse the delay. Retrying the same request at once would loop.
        guard remainingDelay == 0 else {
            HandoverSpike.log("DELAYED REQUEST FAILED\(HandoverSpike.describe(error))")
            return disarm("Stopped, the delayed request failed")
        }
        HandoverSpike.log("Connection failed\(HandoverSpike.describe(error)): \(ensureRequest())")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === self.peripheral else { return }
        if isReleasing {
            isReleasing = false
            sentCounter = nil
            status = "Released, waiting again"
            HandoverSpike.log("Released for the iPhone: \(ensureRequest())")
            return
        }
        let failures = UserDefaults.standard.integer(forKey: Self.failuresKey) + 1
        UserDefaults.standard.set(failures, forKey: Self.failuresKey)
        let number = sentCounter.map { "NO READING with number \($0)" } ?? "before the number was sent"
        sentCounter = nil
        HandoverSpike.log("Disconnected, \(number)\(HandoverSpike.describe(error))")
        guard failures < Self.maximumFailures else { return disarm("Stopped after \(failures) connections without a reading") }
        status = "Waiting for the sensor"
        ensureRequest()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isArmed, let found = peripheral.services?.first(where: { $0.uuid == service }) else {
            return HandoverSpike.log("Sensor service not found\(HandoverSpike.describe(error))")
        }
        peripheral.discoverCharacteristics([writeID, receiveID], for: found)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let defaults = UserDefaults.standard
        // A restored connection can be discovered twice.
        guard sentCounter == nil else { return }
        guard isArmed,
              let write = service.characteristics?.first(where: { $0.uuid == writeID }),
              let receive = service.characteristics?.first(where: { $0.uuid == receiveID }),
              let uid = defaults.libreSensorUID, uid.count >= 6, let info = defaults.librePatchInfo, info.count >= 6 else {
            return HandoverSpike.log("Sensor could not be unlocked\(HandoverSpike.describe(error))")
        }
        let previous = defaults.libreActiveSensorUnlockCount
        guard previous < UInt16.max else { return disarm("Unlock numbers are used up") }
        let counter = HandoverSpike.nextCounter(after: previous, sensorUID: uid)
        let code = defaults.libreActiveSensorUnlockCode
        guard UInt32(counter) <= UInt32.max - code else { return disarm("Unlock number is out of range") }
        defaults.libreActiveSensorUnlockCount = counter
        sentCounter = counter
        // Same order as the stock transmitter: subscribe, then unlock straight away.
        peripheral.setNotifyValue(true, for: receive)
        peripheral.writeValue(Data(Libre2BLEUtilities.streamingUnlockPayload(
            sensorUID: uid, info: info, enableTime: code, unlockCount: counter)), for: write, type: .withResponse)
        HandoverSpike.log("Sending unlock number \(counter) (last used by the Watch \(previous))")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if error != nil { HandoverSpike.log("Unlock write failed\(HandoverSpike.describe(error))") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isArmed, !isReleasing, characteristic.uuid == receiveID, let value = characteristic.value,
              let uid = UserDefaults.standard.libreSensorUID,
              case .complete(let frame, _) = assembler.append(value, arrival: ContinuousClock.now).frameResult else { return }
        guard let decrypted = try? Data(Libre2BLEUtilities.decryptBLE(sensorUID: uid, data: frame)), decrypted.count > 41 else {
            return HandoverSpike.log("A reading arrived but could not be decrypted")
        }
        let minute = UInt16(decrypted[40...41])
        HandoverSpike.log("Reading received at sensor minute \(minute): number \(sentCounter ?? 0) ACCEPTED")
        guard keepsGoing, let central else { return disarm("Success, sensor released for the iPhone") }
        UserDefaults.standard.set(0, forKey: Self.failuresKey)
        UserDefaults.standard.set(Date(), forKey: Self.releasedAtKey)
        isReleasing = true
        central.cancelPeripheralConnection(peripheral)
    }
}

struct HandoverSpikeWatchView: View {
    @ObservedObject var collector: DirectWatchCollector
    @ObservedObject private var waiter = HandoverSpikeWaiter.shared
    @State private var testProblem: String?
    @State private var lines = HandoverSpike.logLines

    var body: some View {
        List {
            #if DEBUG
            Section {
                Toggle("Automatic handover", isOn: Binding(get: { collector.autoHandover.isEnabled }, set: {
                    testProblem = nil
                    if $0 { testProblem = collector.turnOnAutoHandoverForTest() } else { collector.autoHandover.turnOff("turned off on the Watch") }
                }))
                if let text = testProblem ?? collector.autoHandover.status { Text(text).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("Test only. Readings stay on the Watch. Leave the switch of test 1 on the iPhone on.")
            }
            #endif
            Section {
                Toggle("Wait for sensor", isOn: Binding(get: { waiter.isArmed }, set: {
                    if $0 { waiter.arm() } else { waiter.disarm("Turned off") }
                }))
                Toggle("Keep going", isOn: $waiter.keepsGoing)
                Text(waiter.status).font(.footnote).foregroundStyle(.secondary)
            } footer: {
                Text("First pass test 1 on the iPhone and leave its switch on. With Keep going, the Watch gives the iPhone 135 seconds after each reading, then waits again. Test version \(HandoverSpike.version).")
            }
            Section("Newest first") {
                ForEach(Array(lines.reversed().prefix(60).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 11))
                }
                if !lines.isEmpty { Button("Clear", role: .destructive) { HandoverSpike.clearLog() } }
            }
        }
        .navigationTitle("Handover spike")
        .onReceive(collector.objectWillChange) { _ in testProblem = nil }
        .onReceive(NotificationCenter.default.publisher(for: HandoverSpike.changed)) { _ in lines = HandoverSpike.logLines }
    }
}
