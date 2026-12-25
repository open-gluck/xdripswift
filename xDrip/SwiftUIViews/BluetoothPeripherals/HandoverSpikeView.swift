//
//  HandoverSpikeView.swift
//  xdripswift
//

// Debug screen for the automatic handover tests. Texts are not localized because this is not meant to ship.

import SwiftUI

struct HandoverSpikeView: View {
    @State private var usesAgeBasedNumbers = HandoverSpike.usesAgeBasedNumbers
    @State private var lines = HandoverSpike.logLines
    @State private var sensorAge: Int?
    @State private var currentNumber = UserDefaults.standard.libreActiveSensorUnlockCount
    @State private var canReconnect = false

    var body: some View {
        Form {
            Section("Sensor") {
                row("Test version", "\(HandoverSpike.version)")
                row("Sensor age", sensorAge.map { "\($0) min" } ?? "Wait for a reading")
                row("Last unlock number", "\(currentNumber)")
                row("Next with this test", nextNumber.map(String.init) ?? "-")
            }
            Section {
                Toggle("Age-based unlock numbers", isOn: Binding(get: { usesAgeBasedNumbers }, set: {
                    HandoverSpike.usesAgeBasedNumbers = $0
                    reload()
                }))
                .disabled(sensorAge == nil && !usesAgeBasedNumbers)
                Button("Reconnect to the sensor now") {
                    HandoverSpike.log("Reconnect requested")
                    HandoverSpike.transmitter?.disconnect()
                }
                .disabled(!canReconnect)
            } header: {
                Text("Test 1: skipped numbers")
            } footer: {
                Text("Turn the switch on, then reconnect. The log should say ACCEPTED within a few minutes. If it only says NO READING, turn the switch off and scan the sensor again with xDrip.")
            }
            Section {
                Text("1. Finish test 1 and leave its switch on.\n2. Check that the iPhone is collecting.\n3. On the Watch, open Direct to Watch, then Handover spike, and turn on Wait for sensor.\n4. Wait an hour with the Watch app closed.\n5. Turn off Bluetooth in the iPhone's Settings app, not in Control Center, and wait 15 minutes.\n6. Turn Bluetooth back on.")
                    .font(.footnote)
            } header: {
                Text("Test 2: the Watch waits")
            } footer: {
                Text("The Watch lets go of the sensor after its first reading, so the iPhone can take it back.")
            }
            Section("iPhone log, newest first") {
                if lines.isEmpty {
                    Text("Nothing yet").foregroundStyle(.secondary)
                } else {
                    ShareLink("Share log", item: lines.joined(separator: "\n"))
                    Button("Clear log", role: .destructive) { HandoverSpike.clearLog() }
                    ForEach(Array(lines.reversed().enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(ConstantsUI.listBackGroundColor)
        .colorScheme(.dark)
        .navigationTitle("Handover spike")
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: HandoverSpike.changed)) { _ in reload() }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in reload() }
    }

    private var nextNumber: UInt16? {
        sensorAge.flatMap { HandoverSpike.ageBasedCounter(after: currentNumber, sensorAge: $0, device: .phone) }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
    }

    private func reload() {
        usesAgeBasedNumbers = HandoverSpike.usesAgeBasedNumbers
        lines = HandoverSpike.logLines
        currentNumber = UserDefaults.standard.libreActiveSensorUnlockCount
        canReconnect = HandoverSpike.transmitter?.getConnectionStatus() == .connected
        let sensor = HandoverSpike.sensor
        sensorAge = sensor?.uid == UserDefaults.standard.libreSensorUID ? sensor?.age(at: .now) : nil
    }
}
