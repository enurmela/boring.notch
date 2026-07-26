//
//  T3NotificationManager.swift
//  boringNotch
//
//  Turns T3ThreadStore transitions into macOS user notifications, and opens the
//  corresponding thread in the T3 web UI when one is clicked.
//
//  Kept separate from T3ThreadStore so the store stays dependency-free and
//  testable without a notification centre.
//

import AppKit
import Foundation
import UserNotifications

final class T3NotificationManager: NSObject {
    static let shared = T3NotificationManager()

    private var isStarted = false
    private var isAuthorized = false

    private override init() { super.init() }

    /// Wires the store to the notification centre and begins polling.
    func start() {
        guard !isStarted else { return }
        isStarted = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            if let error {
                NSLog("[T3] notification authorization failed: \(error.localizedDescription)")
            }
            self?.isAuthorized = granted
        }

        T3ThreadStore.shared.onEvents = { [weak self] events in
            self?.post(events)
        }
        T3ThreadStore.shared.start()
    }

    private func post(_ events: [T3ThreadEvent]) {
        guard isAuthorized else { return }

        for event in events {
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = event.body
            content.sound = .default
            if let url = event.thread.url() {
                content.userInfo = ["url": url.absoluteString]
            }

            // Coalesce per thread: a newer state for the same thread replaces the
            // previous banner rather than stacking another one.
            let request = UNNotificationRequest(
                identifier: "t3.thread.\(event.thread.id)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request) { error in
                if let error {
                    NSLog("[T3] failed to post notification: \(error.localizedDescription)")
                }
            }
        }
    }
}

extension T3NotificationManager: UNUserNotificationCenterDelegate {
    /// The notch app is usually frontmost-adjacent, so present banners anyway.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let raw = response.notification.request.content.userInfo["url"] as? String,
           let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
        }
        completionHandler()
    }
}
