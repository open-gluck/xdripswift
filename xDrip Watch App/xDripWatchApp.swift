//
//  xDripWatchApp.swift
//  xDrip Watch App
//
//  Created by Paul Plant on 11/2/24.
//  Copyright © 2024 Johan Degraeve. All rights reserved.
//

import SwiftUI

#if canImport(WatchKit)
import WatchKit
#endif

@main
struct xDrip_Watch_AppApp: App {
    @StateObject var watchState = WatchStateModel()
    @State private var showsCollectedReadings = false
    @State private var showsDirectWatchAlerts = false
    @State private var showsHandoverSpike = false

    init() {
        HandoverSpikeWaiter.shared.resumeIfArmed()
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                RootView(onCollectedReadings: { showsCollectedReadings = true },
                         onAlerts: { showsDirectWatchAlerts = true },
                         onHandoverSpike: { showsHandoverSpike = true })
                    // Carousel pages are lazy. Register destinations directly at the stack root.
                    .navigationDestination(isPresented: $showsCollectedReadings) {
                        DirectWatchCollectedReadingsView(collector: watchState.directWatchCollector)
                    }
                    .navigationDestination(isPresented: $showsDirectWatchAlerts) {
                        DirectWatchAlertsView(collector: watchState.directWatchCollector)
                    }
                    .navigationDestination(isPresented: $showsHandoverSpike) {
                        HandoverSpikeWatchView(collector: watchState.directWatchCollector)
                    }
            }
            .modifier(DirectWatchCollectionFeedback(collector: watchState.directWatchCollector))
            .environmentObject(watchState)
            .onChange(of: watchState.watchCollectionViewAvailable) { _, available in
                if !available {
                    showsCollectedReadings = false
                    showsDirectWatchAlerts = false
                    showsHandoverSpike = false
                }
            }
        }
        
        #if os(watchOS)
        .backgroundTask(.bluetoothAlert) {
            await HandoverSpikeWaiter.shared.holdForReading()
            await watchState.directWatchCollector.handleBluetoothBackground()
        }
        .backgroundTask(.appRefresh(HandoverSpikeWaiter.refreshID)) {
            await HandoverSpikeWaiter.shared.handleRefresh()
        }
        #endif

        // assign the custom view controller to show all watch notifications with snoozeCategory (which will be most of them)
        #if canImport(WatchKit)
        WKNotificationScene(controller: NotificationController.self, category: "snoozeCategoryIdentifier")
        #endif
    }
}
