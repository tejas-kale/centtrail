import AppIntents
import CenttrailShell
import SwiftUI

@main
struct CenttrailMacApp: App {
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
                "Ask \(.applicationName)",
                "Check spending in \(.applicationName)",
            ],
            shortTitle: "Ask spending",
            systemImageName: "questionmark.bubble"
        )
    }
}
