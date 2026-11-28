import CloudKit
import Foundation
import Observation

/// 아이폰 쪽 iCloud. 맥 iGate(`iGate/CloudSync.swift`)와 같은 컨테이너 · 영역 · 기록 형식을 쓴다 — 칸 이름을 바꾸면 양쪽을 같이.
/// - `AllowEntry`: 허용 목록 (모든 기기가 같이 쓰는 하나)
/// - `MacStatus` "status-<맥 id>": 맥이 쓰는 상태 (읽기만)
/// - `MacCommand` "command-<맥 id>": 아이폰이 쓰는 명령 (off · on · pause + minutes, sentAt)
enum CloudKeys {
	static let containerID = "iCloud.com.moimz.iGate"
	static let zoneID = CKRecordZone.ID(zoneName: "Gate", ownerName: CKCurrentUserDefaultName)
	static let allowType = "AllowEntry", statusType = "MacStatus", commandType = "MacCommand"
}

struct AllowItem: Identifiable, Hashable {
	var id: UUID
	var name: String
	var address: String
	var expires: Date?
	var addedBy: String
	var added: Date
	var isExpired: Bool { expires.map { $0 < Date() } ?? false }
}

struct MacItem: Identifiable, Hashable {
	var id: String          // 맥 아이디
	var name: String
	var state: String       // on · off · paused · needsHelper · error
	var pausedUntil: Date?
	var publicIP: String
	var blockedToday: Int
	var reportedAt: Date
	var commandHandled: Date?
}

/// 보낸 명령 (맥이 처리할 때까지 화면에 "보내는 중" 을 보인다)
struct SentCommand: Hashable {
	var action: String
	var minutes: Int
	var sentAt: Date
}

@MainActor @Observable
final class Cloud {
	static let shared = Cloud()
	private let db = CKContainer(identifier: CloudKeys.containerID).privateCloudDatabase

	private(set) var macs: [MacItem] = []
	private(set) var allow: [AllowItem] = []
	private(set) var lastError: String?
	private(set) var lastRefresh: Date?
	/// 맥 아이디 → 보낸 명령 (맥 상태의 commandHandled 가 sentAt 이상이 되면 반영됨)
	private(set) var sent: [String: SentCommand] = [:]
	private var refreshing = false

	// MARK: 읽기

	/// 영역 전체를 읽는다 (기록이 몇십 개라 매번 전부)
	func refresh() async {
		guard !refreshing else { return }
		refreshing = true
		defer { refreshing = false }
		do {
			var macs: [MacItem] = [], allow: [AllowItem] = []
			var token: CKServerChangeToken?
			var more = true
			while more {
				let r = try await db.recordZoneChanges(inZoneWith: CloudKeys.zoneID, since: token)
				for (_, result) in r.modificationResultsByID {
					guard let rec = try? result.get().record else { continue }
					switch rec.recordType {
					case CloudKeys.allowType: if let a = Self.allowItem(rec) { allow.append(a) }
					case CloudKeys.statusType: if let m = Self.macItem(rec) { macs.append(m) }
					default: break
					}
				}
				token = r.changeToken
				more = r.moreComing
			}
			self.macs = macs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
			self.allow = allow.sorted { $0.added > $1.added }
			lastRefresh = Date()
			lastError = nil
		} catch let e as CKError where e.code == .zoneNotFound {
			// 아직 맥이 한 번도 안 붙음
			macs = []; allow = []
			lastError = "아직 iCloud 에 iGate 맥이 없습니다. 맥에서 iGate 를 먼저 켜 주세요."
		} catch {
			lastError = error.localizedDescription
		}
	}

	/// 보낸 명령이 반영됐는지
	func handled(_ mac: MacItem) -> Bool {
		guard let s = sent[mac.id] else { return true }
		return (mac.commandHandled ?? .distantPast) >= s.sentAt.addingTimeInterval(-0.5)
	}

	// MARK: 명령

	/// off · on · pause(minutes, 0 = 다시 켤 때까지)
	func send(_ action: String, minutes: Int = 0, to mac: MacItem) async {
		let now = Date()
		let rec = CKRecord(recordType: CloudKeys.commandType, recordID: CKRecord.ID(recordName: "command-\(mac.id)", zoneID: CloudKeys.zoneID))
		rec["macID"] = mac.id
		rec["action"] = action
		rec["minutes"] = minutes
		rec["sentAt"] = now
		do {
			_ = try await db.modifyRecords(saving: [rec], deleting: [], savePolicy: .allKeys)
			sent[mac.id] = SentCommand(action: action, minutes: minutes, sentAt: now)
		} catch {
			lastError = "명령을 보내지 못함: \(error.localizedDescription)"
		}
	}

	// MARK: 허용 목록

	func add(name: String, address: String, hours: Int?) async {
		let item = AllowItem(id: UUID(), name: name.isEmpty ? address : name, address: address,
		                     expires: hours.map { Date().addingTimeInterval(TimeInterval($0 * 3600)) },
		                     addedBy: UIDeviceName.current, added: Date())
		let r = CKRecord(recordType: CloudKeys.allowType, recordID: CKRecord.ID(recordName: item.id.uuidString, zoneID: CloudKeys.zoneID))
		r["address"] = item.address
		r["name"] = item.name
		r["expires"] = item.expires
		r["addedBy"] = item.addedBy
		r["added"] = item.added
		do {
			_ = try await db.modifyRecords(saving: [r], deleting: [], savePolicy: .allKeys)
			allow.insert(item, at: 0)
		} catch {
			lastError = "허용 목록에 넣지 못함: \(error.localizedDescription)"
		}
	}

	func delete(_ items: [AllowItem]) async {
		do {
			_ = try await db.modifyRecords(saving: [], deleting: items.map { CKRecord.ID(recordName: $0.id.uuidString, zoneID: CloudKeys.zoneID) })
			let ids = Set(items.map(\.id))
			allow.removeAll { ids.contains($0.id) }
		} catch {
			lastError = "지우지 못함: \(error.localizedDescription)"
		}
	}

	// MARK: 기록 → 항목

	private static func allowItem(_ r: CKRecord) -> AllowItem? {
		guard let addr = r["address"] as? String, let id = UUID(uuidString: r.recordID.recordName) else { return nil }
		return AllowItem(id: id, name: r["name"] as? String ?? addr, address: addr, expires: r["expires"] as? Date,
		                 addedBy: r["addedBy"] as? String ?? "", added: r["added"] as? Date ?? .distantPast)
	}

	private static func macItem(_ r: CKRecord) -> MacItem? {
		guard let id = r["macID"] as? String else { return nil }
		return MacItem(id: id, name: r["name"] as? String ?? "Mac", state: r["state"] as? String ?? "off",
		               pausedUntil: r["pausedUntil"] as? Date, publicIP: r["publicIP"] as? String ?? "",
		               blockedToday: r["blockedToday"] as? Int ?? 0, reportedAt: r["reportedAt"] as? Date ?? .distantPast,
		               commandHandled: r["commandHandled"] as? Date)
	}

	// MARK: 지금 내 공인 IP

	static func myPublicIP() async -> String? {
		var req = URLRequest(url: URL(string: "https://api.ipify.org")!)
		req.timeoutInterval = 8
		guard let (d, _) = try? await URLSession.shared.data(for: req),
		      let s = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty
		else { return nil }
		return s
	}
}

import UIKit
enum UIDeviceName {
	@MainActor static var current: String { UIDevice.current.name }
}
