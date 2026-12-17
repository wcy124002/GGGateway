import Foundation
import SwiftUI

@main
struct GGGatewayApp: App {
    private let isTestHost: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestBundlePath"] != nil || environment["XCTestConfigurationFilePath"] != nil
    }()

    var body: some Scene {
        WindowGroup {
            if isTestHost {
                Color.clear
            } else {
                ApplicationRoot()
            }
        }
    }
}

private struct ApplicationRoot: View {
    @StateObject private var container = AppContainer()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        RootView()
            .environmentObject(container)
            .environmentObject(container.quotaStore)
            .environmentObject(container.updateChecker)
            .environmentObject(container.server)
            .environmentObject(container.tunnel)
            .environmentObject(container.pool)
            .environmentObject(container.keepAlive)
            .environmentObject(container.logger)
            .environmentObject(container.rawCaptures)
            .environmentObject(container.invocations)
            .onAppear {
             if scenePhase == .active {
                 container.handleDidBecomeActive()
             }
         }
         .onChange(of: scenePhase) { newPhase in
             if newPhase == .active {
                 container.handleDidBecomeActive()
             } else if newPhase == .background {
                 container.handleDidEnterBackground()
             }
         }
    }
}
