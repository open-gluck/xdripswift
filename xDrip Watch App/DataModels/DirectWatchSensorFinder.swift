//
//  DirectWatchSensorFinder.swift
//  xDrip4iOS Watch app
//

// Finds the Bluetooth identifier of one Libre 2 sensor while the app is open. It never connects, so it uses no unlock number.

import CoreBluetooth
import Foundation

@MainActor final class DirectWatchSensorFinder: NSObject, @preconcurrency CBCentralManagerDelegate {
    private let name: String
    private var central: CBCentralManager?
    private var timeout: Task<Void, Never>?
    private var onEnd: ((UUID?) -> Void)?

    /// `onEnd` is called once, with nil when the sensor was not found in time.
    init(name: String, duration: TimeInterval, onEnd: @escaping (UUID?) -> Void) {
        self.name = name
        self.onEnd = onEnd
        super.init()
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            self?.end(nil)
        }
    }

    func stop() { end(nil) }

    private func end(_ id: UUID?) {
        guard let onEnd else { return }
        self.onEnd = nil
        timeout?.cancel()
        if central?.state == .poweredOn { central?.stopScan() }
        central?.delegate = nil
        central = nil
        onEnd(id)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [CBUUID(string: "FDE3")])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let found = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard found?.caseInsensitiveCompare(name) == .orderedSame else { return }
        end(peripheral.identifier)
    }
}
