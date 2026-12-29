import AppKit
import Combine
import Network
import SwiftUI

/// Listen only for status changes. The application process has no outbound
/// network entitlement; model requests stay in the isolated service.
struct ControlLifecycle: ViewModifier {
    let session: OpenLibrary
    let windowID: UUID
    @State private var monitor: NWPathMonitor?

    func body(content: Content) -> some View {
        content
            .onAppear {
                let control = session.control
                control.attach(window: windowID, to: session)
                guard monitor == nil else { return }
                let path = NWPathMonitor()
                path.pathUpdateHandler = { [weak control] state in
                    let online = state.status == .satisfied
                    Task { @MainActor in control?.network(online) }
                }
                path.start(queue: DispatchQueue(label: "org.lifeos.connectivity"))
                monitor = path
            }
            .onDisappear {
                monitor?.cancel()
                monitor = nil
                session.control.detach(window: windowID)
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                Task { await session.control.willSleep() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                Task { await session.control.didWake() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                session.control.detach(window: windowID)
            }
    }
}
