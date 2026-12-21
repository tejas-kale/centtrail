#if os(macOS)
import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class BridgeStatusMonitor: ObservableObject {
    @Published private(set) var isConnected = false

    var statusLabel: String {
        isConnected ? "Bridge connected" : "Bridge offline"
    }

    private let healthCheck: @Sendable () async -> Bool
    private var refreshTask: Task<Void, Never>?

    init(healthCheck: @escaping @Sendable () async -> Bool = BridgeStatusMonitor.defaultHealthCheck) {
        self.healthCheck = healthCheck
    }

    deinit {
        refreshTask?.cancel()
    }

    private static func defaultHealthCheck() async -> Bool {
        guard let client = try? DecisionBridgeClient() else { return false }
        return await client.checkHealth()
    }

    func refresh() async {
        let healthy = await healthCheck()
        guard !Task.isCancelled else { return }
        isConnected = healthy
    }

    func triggerRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }
}

struct BridgeStatusIndicator: View {
    @ObservedObject var monitor: BridgeStatusMonitor

    var body: some View {
        Button {
            monitor.triggerRefresh()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(monitor.isConnected ? AnyShapeStyle(.ayuPositive) : AnyShapeStyle(.ayuError))
                    .frame(width: 8, height: 8)
                Text(monitor.statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(monitor.statusLabel)
        .accessibilityHint("Checks whether decision-bridge is reachable on this Mac.")
        .task {
            await monitor.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { break }
                await monitor.refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            monitor.triggerRefresh()
        }
    }
}
#endif
