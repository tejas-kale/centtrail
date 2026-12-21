import AppIntents
import CenttrailShell
import SwiftUI

/// iOS host for the shared CenttrailShell screens. Capture, this month's total,
/// and the other tabs all live in that package; this target only opens them.
@main
struct CenttrailIOSApp: App {
    init() {
        CenttrailShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            CaptureRoot()
        }
    }
}

struct HostAppIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] {
        [CenttrailAppIntentsPackage.self]
    }
}

struct CenttrailShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AddExpenseIntent(),
            phrases: [
                "Add expense in \(.applicationName)",
                "Record an entry in \(.applicationName)",
            ],
            shortTitle: "Add expense",
            systemImageName: "plus"
        )
        AppShortcut(
            intent: RecordEntryIntent(),
            phrases: [
                "Quick entry in \(.applicationName)",
                "Log expense in \(.applicationName)",
            ],
            shortTitle: "Record entry",
            systemImageName: "mic.fill"
        )
    }
}
