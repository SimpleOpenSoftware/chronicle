import Foundation
import UIKit
import UserNotifications

/// Sends a single local notification when an active relay drops unexpectedly while Chronicle
/// is not active in the foreground.
@MainActor
final class DropNotifier {
    private static let relayFailedIdentifier = "com.simpleoss.chronicle.relay-failed"
    private static let wearableDropIdentifier = "com.simpleoss.chronicle.wearable-dropped"

    private let center = UNUserNotificationCenter.current()

    /// Requests alert and sound notification permission. Returns `true` if authorized.
    func requestAuthorization() async -> Bool {
        do {
            return try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    /// Fires immediately when a relay fails while the app is not active in the foreground.
    func notifyRelayFailedIfBackgrounded(reason: String) {
        cancelPendingWearableDrop()
        guard ChronicleStore.shared.notifyOnUnexpectedDrop,
              UIApplication.shared.applicationState != .active else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Chronicle relay stopped"
        content.body = reason.isEmpty ? "The audio relay stopped unexpectedly." : reason
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: Self.relayFailedIdentifier,
            content: content,
            trigger: nil
        )
        center.add(request)
    }

    /// Schedules a delayed local notification when a streaming wearable disconnects unexpectedly
    /// while Chronicle is backgrounded. Cancelled immediately on reconnect, Stop, or foreground return.
    func scheduleWearableDropNotification(wearableName: String, delaySeconds: TimeInterval = 60) {
        cancelPendingWearableDrop()
        guard ChronicleStore.shared.notifyOnUnexpectedDrop,
              UIApplication.shared.applicationState != .active else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Chronicle relay stopped"
        content.body = "\(wearableName) disconnected and did not reconnect within \(Int(delaySeconds))s."
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delaySeconds, repeats: false)
        let request = UNNotificationRequest(
            identifier: Self.wearableDropIdentifier,
            content: content,
            trigger: trigger
        )
        center.add(request)
    }

    func cancelPendingWearableDrop() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.wearableDropIdentifier])
    }
}
