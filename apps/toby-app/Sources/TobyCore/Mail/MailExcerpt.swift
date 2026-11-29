import Foundation
import GRDB
import TobyMail

/// The start of each message, so The Feed judges mail by what it says.
extension MailService {
	static let excerptLength = 600

	/// A shorter opening than this says too little without what it quotes or forwards.
	static let minimumOpening = 80

	/// Stored for a body with no readable text, so it isn't fetched again.
	/// Mail lists trim it away.
	static let noExcerpt = " "

	/// Readable opening text: no quoted replies, links, rules, or invisible preheader padding.
	static func excerpt(_ body: String) -> String {
		let opening = trimSnippet(body)
		var text = opening.count < minimumOpening ? body : opening
		text = text.replacing(/https?:\/\/[^\s>)\]]+/, with: "")
		text = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .format && $0 != "\u{034F}" }))
		text = text.replacing(/[-*=_.~#]{4,}/, with: " ").replacing(/\[\s*\]|\(\s*\)|<\s*>/, with: " ")
		return String(MemoryText.collapseWhitespace(text).prefix(excerptLength))
	}

	/// Excerpts by UID for messages in the selected inbox. Each body is fetched
	/// once and kept in the cached message's snippet.
	func excerpts(_ messages: [Summary], _ client: IMAPClient) async throws -> [Int: String] {
		let cached = try await cachedExcerpts(messages)
		let missing = messages.filter { cached[$0.uid] == nil }
		let bodies: [IMAPClient.Message]
		do {
			bodies = try await client.fetch(missing.map(\.uid), items: "(UID BODY.PEEK[]<0.32768>)")
		} catch is CancellationError {
			throw CancellationError()
		} catch {
			// Excerpts are optional: the Feed still has headers and flags.
			TobyLog.shared.warn("mail", "feed_excerpts_failed", ["error": .string((error as? LocalizedError)?.errorDescription ?? "\(error)")])
			return cached
		}
		var fetched: [Int: String] = [:]
		for body in bodies {
			guard let source = body.source else { continue }
			fetched[body.uid] = Self.excerpt(MIME.body(of: source).text).nilIfEmpty ?? Self.noExcerpt
		}
		do { try await saveExcerpts(fetched, for: missing) } catch {
			TobyLog.shared.warn("mail", "feed_excerpts_save_failed", ["error": .string(error.localizedDescription)])
		}
		return cached.merging(fetched) { _, new in new }.filter { $0.value != Self.noExcerpt }
	}

	/// UIDs can be reused after a mailbox reset, so the Message-ID must match too.
	private func cachedExcerpts(_ messages: [Summary]) async throws -> [Int: String] {
		let ids = Dictionary(messages.map { ($0.uid, $0.messageID) }, uniquingKeysWith: { a, _ in a })
		guard !ids.isEmpty else { return [:] }
		return try await writer.read { db in
			let rows = try Row.fetchAll(db, sql: """
			SELECT uid, message_id, snippet FROM mail_messages
			WHERE mailbox = ? AND snippet != '' AND uid IN (\(ids.keys.map(String.init).joined(separator: ",")))
			""", arguments: [Self.defaultMailbox])
			var out: [Int: String] = [:]
			for row in rows {
				let uid: Int = row["uid"]
				guard let expected = ids[uid] ?? nil,
				      Self.threadID(references: nil, inReplyTo: nil, messageID: row["message_id"]) == expected else { continue }
				out[uid] = row["snippet"]
			}
			return out
		}
	}

	private func saveExcerpts(_ excerpts: [Int: String], for messages: [Summary]) async throws {
		guard !excerpts.isEmpty else { return }
		try await writer.write { db in
			for message in messages {
				guard let excerpt = excerpts[message.uid], let expected = message.messageID,
				      let stored = try String.fetchOne(db, sql: "SELECT message_id FROM mail_messages WHERE uid = ? AND mailbox = ?", arguments: [message.uid, Self.defaultMailbox]),
				      Self.threadID(references: nil, inReplyTo: nil, messageID: stored) == expected else { continue }
				try db.execute(sql: "UPDATE mail_messages SET snippet = ? WHERE uid = ? AND mailbox = ?", arguments: [excerpt, message.uid, Self.defaultMailbox])
			}
		}
	}
}
