import AppKit
import Combine
import SwiftUI

/// Listen only for status changes. The application process has no outbound
/// network entitlement; model requests stay in the isolated service.
struct ControlLifecycle: ViewModifier {
    let session: OpenLibrary
    let windowID: UUID

    func body(content: Content) -> some View {
        content
            .onAppear {
                let control = session.control
                control.attach(window: windowID, to: session)
            }
            .onDisappear {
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
