import EventKit
import Foundation

/// Calendar and Reminders change notifications, kept with the other EventKit
/// access so the rest of the app doesn't import EventKit.
enum NativeEventStoreObserver {
	static func observe(_ onChange: @escaping @Sendable () -> Void) -> any NSObjectProtocol {
		NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: nil) { _ in onChange() }
	}
}
