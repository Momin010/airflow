import SwiftUI

@main
struct AirflowApp: App {
    var body: some Scene {
        WindowGroup("Airflow") {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
