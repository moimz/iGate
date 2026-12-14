import BackgroundTasks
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

struct AllowItem: Identifiable, Hashable, Codable {
	var id: UUID
	var name: String
	var address: String
	var expires: Date?
	var addedBy: String
	var added: Date
	var isExpired: Bool { expires.map { $0 < Date() } ?? false }
}

struct MacItem: Identifiable, Hashable, Codable {
	var id: String          // 맥 아이디
	var name: String
	var state: String       // on · off · paused · needsHelper · error
	var pausedUntil: Date?
	var publicIP: String
	var blockedToday: Int
	var reportedAt: Date
	var commandHandled: Date?
	/// 기종 이름 "Mac mini (2024)" (맥 1.0.2 부터, 없으면 "")
	var model: String = ""
	/// 최근 차단한 IP (새것부터, 맥 1.0.2 부터 최대 60개)
	var recent: [RecentBlock] = []
}

/// `MacStatus.recentBlocked` (JSON 글자) 한 줄. 맥 CloudSync 와 같은 형식 — 바꾸면 양쪽.
/// [{"a":"45.115.26.12","c":"CN","n":4890,"t":1764400000,"p":[5900],"u":[]}]
struct RecentBlock: Codable, Hashable, Identifiable {
	var a: String        // IP
	var c: String?       // 나라 코드 (맥이 RIR 자료로 찾음)
	var n: Int           // 전체 횟수
	var d: Int?          // 오늘 횟수 (맥이 올린 때 기준. 최근 접속이 오늘이 아니면 0 으로 본다)
	var t: Double        // 마지막 시각 (1970 기준 초)
	var p: [Int]?        // TCP 포트
	var u: [Int]?        // UDP 포트
	var id: String { a }
	var last: Date { Date(timeIntervalSince1970: t) }
	var today: Int { Calendar.current.isDateInToday(last) ? (d ?? 0) : 0 }
	var flag: String {
		guard let c, c.count == 2 else { return "" }
		return String(String.UnicodeScalarView(c.uppercased().unicodeScalars.compactMap { Unicode.Scalar(127397 + $0.value) }))
	}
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
	@ObservationIgnored private lazy var db = CKContainer(identifier: CloudKeys.containerID).privateCloudDatabase

	private(set) var macs: [MacItem] = []
	private(set) var allow: [AllowItem] = []
	private(set) var lastError: String?
	private(set) var lastRefresh: Date?
	/// 맥 아이디 → 보낸 명령 (맥 상태의 commandHandled 가 sentAt 이상이 되면 반영됨)
	private(set) var sent: [String: SentCommand] = [:]
	/// 지금 iCloud 에서 받는 중 (설정 탭의 동기화 표시)
	private(set) var refreshing = false
	/// 저장해 둔 목록도 없고 iCloud 에서도 아직 한 번도 못 받음 → "불러오는 중"
	var loading: Bool { lastRefresh == nil && lastError == nil }

	/// 마지막으로 받은 목록을 아이폰에 저장해 두고, 앱을 켜면 그걸로 먼저 화면을 그린다 (받아 오면 바꿈)
	private struct Saved: Codable { var macs: [MacItem]; var allow: [AllowItem]; var at: Date }
	private static let savedKey = "saved"

	init() {
		if let d = UserDefaults.standard.data(forKey: Self.savedKey), let s = try? JSONDecoder().decode(Saved.self, from: d) {
			macs = s.macs; allow = s.allow; lastRefresh = s.at
		}
		UserDefaults.standard.removeObject(forKey: "sync")   // 12-14 잠깐 쓴 변경 목록 책갈피
		#if DEBUG
		if ProcessInfo.processInfo.arguments.contains("-demo") { loadDemo() }
		#endif
	}

	#if DEBUG
	/// 시뮬레이터에서 화면만 볼 때: 실행 인자 -demo 면 iCloud 대신 가짜 맥 둘
	private var demo = false
	func loadDemo() {
		demo = true
		let now = Date()
		let t = now.timeIntervalSince1970
		macs = [MacItem(id: "a", name: "Mac", state: "on", publicIP: "203.0.113.5", blockedToday: 449, reportedAt: now.addingTimeInterval(-54),
		                model: "Mac mini (2024)",
		                recent: [RecentBlock(a: "45.115.26.12", c: "CN", n: 4890, d: 1200, t: t - 40, p: [5900], u: []),
		                         RecentBlock(a: "103.47.145.8", c: "HK", n: 312, d: 40, t: t - 300, p: [5900, 22], u: []),
		                         RecentBlock(a: "66.132.172.134", c: "US", n: 3, d: 1, t: t - 3600, p: [548], u: [5353])]),
		        MacItem(id: "b", name: "MacBook", state: "paused", pausedUntil: now.addingTimeInterval(1800), publicIP: "198.51.100.7", blockedToday: 540262, reportedAt: now.addingTimeInterval(-11))]
		allow = [AllowItem(id: UUID(), name: "집", address: "203.0.113.5", addedBy: "Mac", added: now),
		         AllowItem(id: UUID(), name: "출장 호텔", address: "198.51.100.0/24", expires: now.addingTimeInterval(86400), addedBy: "iPhone", added: now)]
		sent["b"] = SentCommand(action: "on", minutes: 0, sentAt: now)   // MacBook 은 명령 기다리는 중
		lastRefresh = now
	}
	#endif

	private func save() {
		guard let at = lastRefresh, let d = try? JSONEncoder().encode(Saved(macs: macs, allow: allow, at: at)) else { return }
		UserDefaults.standard.set(d, forKey: Self.savedKey)
	}

	// MARK: 읽기

	/// 지금 있는 기록을 검색해 받는다 (2026-12-14).
	/// 전에는 영역의 변경 목록을 처음부터 받았는데, 맥이 30초마다 상태를 덮어써 목록이 몇 주 만에 수백 쪽이 됐다.
	/// 빈 쪽만 넘기다 중간에 취소돼 12-04 부터 한 번도 끝까지 못 받았다 → 변경 목록을 쓰지 않고 지금 기록만 검색한다(1초 안).
	/// 화면(.task)이 사라져도 받기가 취소되지 않게 따로 돈다.
	func refresh() async {
		#if DEBUG
		if demo { return }
		#endif
		guard !refreshing else { return }
		refreshing = true
		await Task { await self.fetch() }.value
		refreshing = false
	}

	private func fetch() async {
		do {
			let all = Date.distantPast as NSDate
			let macs = try await query(CloudKeys.statusType, NSPredicate(format: "reportedAt > %@", all)).compactMap(Self.macItem)
			let allow = try await query(CloudKeys.allowType, NSPredicate(format: "added > %@", all)).compactMap(Self.allowItem)
			self.macs = macs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
			self.allow = allow.sorted { $0.added > $1.added }
			lastRefresh = Date()
			lastError = nil
			save()
		} catch let e as CKError where e.code == .zoneNotFound {
			// 아직 맥이 한 번도 안 붙음 — 제대로 받은 "없음" 이라 목록을 비운다
			macs = []; allow = []
			lastRefresh = Date()
			lastError = nil
			save()
		} catch {
			// 받지 못함 → 저장해 둔 목록 · 탭은 그대로 두고 오류만 보인다
			lastError = error.localizedDescription
		}
	}

	private func query(_ type: String, _ predicate: NSPredicate) async throws -> [CKRecord] {
		var out: [CKRecord] = []
		var (results, cursor) = try await db.records(matching: CKQuery(recordType: type, predicate: predicate), inZoneWith: CloudKeys.zoneID)
		while true {
			out += results.compactMap { try? $0.1.get() }
			guard let c = cursor else { break }
			(results, cursor) = try await db.records(continuingMatchFrom: c)
		}
		return out
	}

	// MARK: 앱을 안 열어도 갱신

	static let refreshTaskID = "com.moimz.iGate.ios.refresh"

	/// 영역이 바뀌면 조용한 알림을 받게 iCloud 에 한 번 등록한다 (이미 있으면 덮어써도 같다)
	func subscribe() async {
		#if DEBUG
		if demo { return }
		#endif
		let key = "subscribed"
		guard !UserDefaults.standard.bool(forKey: key) else { return }
		let sub = CKDatabaseSubscription(subscriptionID: "gate-changes")
		let info = CKSubscription.NotificationInfo()
		info.shouldSendContentAvailable = true
		sub.notificationInfo = info
		do {
			_ = try await db.modifySubscriptions(saving: [sub], deleting: [])
			UserDefaults.standard.set(true, forKey: key)
		} catch {
			print("iGate 알림 등록 실패: \(error)")
		}
	}

	/// 다음 백그라운드 새로 고침을 한 시간 뒤 이후로 청한다 (실제 때는 iOS 가 정함)
	static func scheduleAppRefresh() {
		let req = BGAppRefreshTaskRequest(identifier: refreshTaskID)
		req.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
		try? BGTaskScheduler.shared.submit(req)
	}


	/// 보낸 명령이 반영됐는지
	func handled(_ mac: MacItem) -> Bool {
		guard let s = sent[mac.id] else { return true }
		return (mac.commandHandled ?? .distantPast) >= s.sentAt.addingTimeInterval(-0.5)
	}

	// MARK: 명령

	/// off · on · pause(minutes, 0 = 무기한)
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
			save()
		} catch {
			lastError = "허용 IP 추가 실패: \(error.localizedDescription)"
		}
	}

	/// 이름 · 주소 · 만료 고치기 (같은 기록 덮어쓰기, 맥은 기록 이름으로 바꿔 끼운다). hours: -1 그대로, 0 계속
	func update(_ item: AllowItem, name: String, address: String, hours: Int) async {
		var new = item
		new.name = name.isEmpty ? address : name
		new.address = address
		if hours >= 0 { new.expires = hours == 0 ? nil : Date().addingTimeInterval(TimeInterval(hours * 3600)) }
		let r = CKRecord(recordType: CloudKeys.allowType, recordID: CKRecord.ID(recordName: item.id.uuidString, zoneID: CloudKeys.zoneID))
		r["address"] = new.address
		r["name"] = new.name
		r["expires"] = new.expires
		r["addedBy"] = new.addedBy
		r["added"] = new.added
		do {
			_ = try await db.modifyRecords(saving: [r], deleting: [], savePolicy: .allKeys)
			if let i = allow.firstIndex(where: { $0.id == item.id }) { allow[i] = new }
			save()
		} catch {
			lastError = "수정 실패: \(error.localizedDescription)"
		}
	}

	func delete(_ items: [AllowItem]) async {
		do {
			_ = try await db.modifyRecords(saving: [], deleting: items.map { CKRecord.ID(recordName: $0.id.uuidString, zoneID: CloudKeys.zoneID) })
			let ids = Set(items.map(\.id))
			allow.removeAll { ids.contains($0.id) }
			save()
		} catch {
			lastError = "삭제 실패: \(error.localizedDescription)"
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
		               commandHandled: r["commandHandled"] as? Date, model: r["model"] as? String ?? "",
		               recent: (r["recentBlocked"] as? String).flatMap { try? JSONDecoder().decode([RecentBlock].self, from: Data($0.utf8)) } ?? [])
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
