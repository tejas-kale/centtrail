import AppIntents
import CenttrailShell
import SwiftUI

@main
struct CenttrailMacApp: App {
    init() {
        CenttrailShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            CaptureRoot()
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("New entry") {
                    NotificationCenter.default.post(name: .centtrailNewEntry, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.command])
            }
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
        AppShortcut(
            intent: AskSpendingIntent(),
            phrases: [
                "Check spending in \(.applicationName)",
                "Check my spending in \(.applicationName)",
                "Ask \(.applicationName) about spending",
            ],
            shortTitle: "Ask spending",
            systemImageName: "questionmark.bubble"
        )
    }
}
