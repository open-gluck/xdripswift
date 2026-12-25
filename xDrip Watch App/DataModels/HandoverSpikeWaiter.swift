//
//  HandoverSpikeWaiter.swift
//  xDrip4iOS Watch app
//

// Debug test: leave a connection request with watchOS while the iPhone holds the sensor, then log when it is granted.

import CoreBluetooth
import SwiftUI
import WatchKit

/// Waits for the sensor with its own Bluetooth manager. It lets go after one valid reading, so the iPhone can return.
@MainActor
final class HandoverSpikeWaiter: NSObject, ObservableObject,
                                 @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = HandoverSpikeWaiter()
    static let refreshID = "handover-spike"

    private static let armedAtKey = "handoverSpike.armedAt"
    private static let failuresKey = "handoverSpike.failures"
    private static let refreshDueKey = "handoverSpike.refreshDue"
    private static let maximumFailures = 5
    private static let refreshInterval: TimeInterval = 15 * 60

    @Published private(set) var isArmed = false
    @Published private(set) var status = "Off"

    /// Copies spike messages to the Direct to Watch journal, so they are part of the exported Watch logs.
    var journal: ((String) -> Void)?
    var isCollecting: () -> Bool = { false }

    private let service = CBUUID(string: "FDE3")
    private let writeID = CBUUID(string: "F001")
    private let receiveID = CBUUID(string: "F002")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var sentCounter: UInt16?
    private var assembler = Libre2FrameAssembler()

    private var armedAt: Date? { UserDefaults.standard.object(forKey: Self.armedAtKey) as? Date }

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
        HandoverSpike.log("Waiting turned on, sensor age \(sensor.age(at: .now)) min")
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
        HandoverSpike.log("Waiting stopped: \(reason)")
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

    // MARK: - Waiting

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
            central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnConnectionKey: true,
                                                  CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
            return "new request submitted"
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
        HandoverSpike.log("Safety check ran, \(late): \(ensureRequest())")
        if isArmed { scheduleRefresh() }
    }

    /// Keep the Bluetooth task open until the unlock is answered, within the time watchOS allows.
    func holdForReading() async {
        guard armedAt != nil else { return }
        HandoverSpike.log("Woken by Bluetooth, \(appState)")
        resumeIfArmed()
        for _ in 0..<15 {
            guard isArmed, !Task.isCancelled, central?.state == .unknown || peripheral?.state == .connected else { return }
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
        HandoverSpike.log("CONNECTED to the sensor \(waited) s after waiting was turned on, \(appState)")
        status = "Connected"
        sentCounter = nil
        assembler = Libre2FrameAssembler()
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        HandoverSpike.log("Connection failed\(HandoverSpike.describe(error)): \(ensureRequest())")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === self.peripheral else { return }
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
        guard isArmed, sentCounter == nil,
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
        guard isArmed, characteristic.uuid == receiveID, let value = characteristic.value,
              let uid = UserDefaults.standard.libreSensorUID,
              case .complete(let frame, _) = assembler.append(value, arrival: ContinuousClock.now).frameResult else { return }
        guard let decrypted = try? Data(Libre2BLEUtilities.decryptBLE(sensorUID: uid, data: frame)), decrypted.count > 41 else {
            return HandoverSpike.log("A reading arrived but could not be decrypted")
        }
        let minute = UInt16(decrypted[40...41])
        HandoverSpike.log("Reading received at sensor minute \(minute): number \(sentCounter ?? 0) ACCEPTED")
        disarm("Success, sensor released for the iPhone")
    }
}

struct HandoverSpikeWatchView: View {
    @ObservedObject private var waiter = HandoverSpikeWaiter.shared
    @State private var lines = HandoverSpike.logLines

    var body: some View {
        List {
            Section {
                Toggle("Wait for sensor", isOn: Binding(get: { waiter.isArmed }, set: {
                    if $0 { waiter.arm() } else { waiter.disarm("Turned off") }
                }))
                Text(waiter.status).font(.footnote).foregroundStyle(.secondary)
            } footer: {
                Text("First pass test 1 on the iPhone and leave its switch on.")
            }
            Section("Newest first") {
                ForEach(Array(lines.reversed().prefix(60).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 11))
                }
                if !lines.isEmpty { Button("Clear", role: .destructive) { HandoverSpike.clearLog() } }
            }
        }
        .navigationTitle("Handover spike")
        .onReceive(NotificationCenter.default.publisher(for: HandoverSpike.changed)) { _ in lines = HandoverSpike.logLines }
    }
}
