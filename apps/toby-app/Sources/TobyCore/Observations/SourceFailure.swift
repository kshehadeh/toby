import Foundation
import TobyMail

/// How a source's failed check is recorded and shown.
enum SourceFailure {
	/// The Mac had no network, so the check says nothing about the source.
	static func isOffline(_ error: Error) -> Bool {
		if let mail = error as? MailError { return mail == .offline }
		return (error as? URLError)?.code == .notConnectedToInternet || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorNotConnectedToInternet)
	}

	static func message(_ error: Error) -> String {
		if let described = (error as? LocalizedError)?.errorDescription { return described }
		let nsError = error as NSError
		// Swift errors without a description bridge to "error 1" boilerplate.
		return nsError.domain == NSURLErrorDomain || nsError.domain == NSPOSIXErrorDomain || nsError.domain == NSCocoaErrorDomain ? nsError.localizedDescription : "\(error)"
	}

	/// Earlier versions saved offline checks as source errors.
	static func isSavedOffline(_ message: String) -> Bool {
		message.contains("NSURLErrorDomain Code=-1009") || message.hasSuffix("Network is down")
	}
}
