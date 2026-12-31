//
//  AppLifecycleObserver.swift
//  Construct Messenger
//

#if os(iOS)
import UIKit

/// Runs the app's work on the lifecycle notifications.
///
/// UIKit calls `applicationDidBecomeActive` and its siblings on the delegate only in an app without
/// scenes; ours has them. The notifications are posted either way.
@MainActor
final class AppLifecycleObserver {
    private let becameActive: @MainActor () -> Void
    private let willTerminate: @MainActor () -> Void

    init(
        center: NotificationCenter = .default,
        becameActive: @escaping @MainActor () -> Void,
        willTerminate: @escaping @MainActor () -> Void
    ) {
        self.becameActive = becameActive
        self.willTerminate = willTerminate
        // Selectors, not a queue or a stream: the process ends when the terminate handler returns,
        // so it has to run inside the post.
        center.addObserver(self, selector: #selector(active), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(terminate), name: UIApplication.willTerminateNotification, object: nil)
    }

    @objc private func active() { becameActive() }
    @objc private func terminate() { willTerminate() }
}
#endif
