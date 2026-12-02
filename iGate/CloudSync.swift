import CloudKit
import Foundation
import IOKit
import Observation

/// iCloud(CloudKit 개인 DB, 컨테이너 iCloud.com.moimz.iGate, 영역 "Gate") 동기화. 메뉴 막대 앱이 한다 (관리자 에이전트는 pf 만).
/// - 허용 목록: 모든 기기가 하나를 같이 쓴다 (`AllowEntry`, 기록 이름 = 항목 id)
/// - 맥 상태: 이 맥만 쓴다 (`MacStatus`, 기록 이름 "status-<맥 id>")
/// - 맥 명령: 아이폰만 쓴다 (`MacCommand`, 기록 이름 "command-<맥 id>") → 이 맥이 받아 차단 해제 · 시작 · 일시정지
/// 30초마다 영역의 바뀐 것만 받아 온다(푸시는 맥에서 늦게 오기도 해서 아직 안 씀). Ai/iGate.md "3단계".
@MainActor @Observable
final class CloudSync {
	static let shared = CloudSync()

	nonisolated static let containerID = "iCloud.com.moimz.iGate"
	nonisolated static let zoneID = CKRecordZone.ID(zoneName: "Gate", ownerName: CKCurrentUserDefaultName)
	nonisolated static let allowType = "AllowEntry", statusType = "MacStatus", commandType = "MacCommand"

	nonisolated static var database: CKDatabase { CKContainer(identifier: containerID).privateCloudDatabase }

	/// 이 맥의 아이디 (처음 한 번 만들어 둔다)
	static let macID: String = {
		if let id = UserDefaults.standard.string(forKey: "macID") { return id }
		let id = UUID().uuidString
		UserDefaults.standard.set(id, forKey: "macID")
		return id
	}()

	private(set) var lastSync: Date?
	private(set) var lastError: String?
	private var timer: Timer?
	private var running = false
	/// 마지막으로 처리한 명령의 보낸 시각
	private var handledCommand: Date? {
		get { UserDefaults.standard.object(forKey: "handledCommand") as? Date }
		set { UserDefaults.standard.set(newValue, forKey: "handledCommand") }
	}
	private var changeToken: CKServerChangeToken? {
		get { UserDefaults.standard.data(forKey: "cloudChangeToken").flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) } }
		set { UserDefaults.standard.set(newValue.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }, forKey: "cloudChangeToken") }
	}
	/// 클라우드에 있는 허용 목록 (기록 이름 → 항목)
	private var cloudAllow: [String: AllowEntry] = [:]
	private var lastStatus: [String: String] = [:]
	private var lastStatusWrite = Date.distantPast

	func start() {
		Task { await self.cycle(first: true) }
		timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
			MainActor.assumeIsolated { Task { await CloudSync.shared.cycle(first: false) } }
		}
		timer?.tolerance = 5
	}

	/// 한 바퀴: 영역 준비 → 바뀐 것 받기 → (처음이면 이 맥 목록 올리기) → 명령 처리 → 상태 쓰기
	func cycle(first: Bool) async {
		guard !running else { return }
		running = true
		defer { running = false }
		do {
			if !UserDefaults.standard.bool(forKey: "cloudZoneReady") {
				_ = try await Self.database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zoneID)], deleting: [])
				UserDefaults.standard.set(true, forKey: "cloudZoneReady")
			}
			// 앱을 새로 켰으면 처음부터 다 받는다 (cloudAllow 는 메모리라 비어 있다)
			if first { changeToken = nil }
			let commands = try await fetchChanges()
			if first { try await migrateLocal() }
			applyAllow()
			for c in commands { handle(c) }
			try await writeStatus(force: first || !commands.isEmpty)
			try await pruneExpired()
			lastSync = Date()
			lastError = nil
		} catch let e as CKError where e.code == .changeTokenExpired {
			changeToken = nil
			lastError = "다시 동기화 중"
		} catch let e as CKError where e.code == .zoneNotFound || e.code == .userDeletedZone {
			UserDefaults.standard.set(false, forKey: "cloudZoneReady")
			changeToken = nil
			lastError = "iCloud 영역을 다시 만드는 중"
		} catch {
			lastError = (error as? CKError).map { "iCloud: \($0.localizedDescription)" } ?? error.localizedDescription
		}
	}

	// MARK: 받기

	private struct Command { var action: String; var minutes: Int; var sentAt: Date }

	/// 영역의 바뀐 기록만 받는다. 허용 목록은 cloudAllow 에 반영, 이 맥 앞 명령은 돌려준다
	private func fetchChanges() async throws -> [Command] {
		var commands: [Command] = []
		var token = changeToken
		var more = true
		while more {
			let r = try await Self.database.recordZoneChanges(inZoneWith: Self.zoneID, since: token)
			for (id, result) in r.modificationResultsByID {
				guard let rec = try? result.get().record else { continue }
				switch rec.recordType {
				case Self.allowType:
					if let e = Self.entry(rec) { cloudAllow[id.recordName] = e }
				case Self.commandType where id.recordName == "command-\(Self.macID)":
					if let a = rec["action"] as? String, let t = rec["sentAt"] as? Date {
						commands.append(Command(action: a, minutes: rec["minutes"] as? Int ?? 0, sentAt: t))
					}
				default: break
				}
			}
			for d in r.deletions where d.recordType == Self.allowType { cloudAllow[d.recordID.recordName] = nil }
			token = r.changeToken
			more = r.moreComing
		}
		changeToken = token
		return commands
	}

	/// 클라우드 목록을 앱에 (앱 → 에이전트로 넘어간다)
	private func applyAllow() {
		let list = cloudAllow.values.sorted { $0.added < $1.added }
		GateModel.shared.setAllowFromCloud(list)
	}

	/// 처음 붙을 때 이 맥에만 있던 항목을 올린다 (iCloud 이전 목록)
	private func migrateLocal() async throws {
		guard !UserDefaults.standard.bool(forKey: "cloudMigrated") else { return }
		let cloudAddrs = Set(cloudAllow.values.map(\.address))
		let local = GateModel.shared.allow.filter { !cloudAddrs.contains($0.address) }
		for e in local {
			let rec = Self.record(e)
			_ = try await Self.database.modifyRecords(saving: [rec], deleting: [], savePolicy: .allKeys)
			cloudAllow[e.id.uuidString] = e
		}
		UserDefaults.standard.set(true, forKey: "cloudMigrated")
	}

	private func handle(_ c: Command) {
		if let h = handledCommand, c.sentAt <= h { return }
		handledCommand = c.sentAt
		let m = GateModel.shared
		switch c.action {
		case "off": m.resume(); m.enabled = false
		case "on": m.enabled = true; m.resume()
		case "pause": m.enabled = true; m.pause(minutes: c.minutes > 0 ? c.minutes : nil)
		default: break
		}
		StatusMenu.shared.refreshIcon()
	}

	// MARK: 올리기 (이 맥에서 바꿀 때)

	func upload(_ e: AllowEntry) {
		cloudAllow[e.id.uuidString] = e
		Task {
			do { _ = try await Self.database.modifyRecords(saving: [Self.record(e)], deleting: [], savePolicy: .allKeys) }
			catch { lastError = "iCloud 업로드 실패: \(error.localizedDescription)" }
		}
	}

	func delete(_ ids: [AllowEntry.ID]) {
		for id in ids { cloudAllow[id.uuidString] = nil }
		Task {
			do { _ = try await Self.database.modifyRecords(saving: [], deleting: ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: Self.zoneID) }) }
			catch { lastError = "iCloud 삭제 실패: \(error.localizedDescription)" }
		}
	}

	/// 만료된 지 하루 넘은 항목은 지운다 (아무 기기나)
	private func pruneExpired() async throws {
		let cut = Date().addingTimeInterval(-24 * 3600)
		let old = cloudAllow.filter { ($0.value.expires.map { $0 < cut }) ?? false }.map(\.key)
		guard !old.isEmpty else { return }
		_ = try await Self.database.modifyRecords(saving: [], deleting: old.map { CKRecord.ID(recordName: $0, zoneID: Self.zoneID) })
		for k in old { cloudAllow[k] = nil }
		applyAllow()
	}

	// MARK: 맥 상태

	/// 바뀌었거나 5분 지났으면 쓴다 (아이폰이 "마지막 보고" 를 보게)
	func writeStatus(force: Bool = false) async throws {
		let m = GateModel.shared
		let state: String = switch m.state {
		case .on: "on"
		case .off: "off"
		case .paused: "paused"
		case .needsHelper: "needsHelper"
		case .error: "error"
		}
		let recent = Self.recentJSON(m.blocked)
		let fields: [String: String] = [
			"recent": recent,
			"state": state, "publicIP": m.externalIP ?? "", "blockedToday": "\(m.blockedToday)",
			"pausedUntil": m.pausedUntil.map { "\($0.timeIntervalSince1970)" } ?? "",
			"handled": handledCommand.map { "\($0.timeIntervalSince1970)" } ?? "",
		]
		guard force || fields != lastStatus || Date().timeIntervalSince(lastStatusWrite) > 300 else { return }
		let rec = CKRecord(recordType: Self.statusType, recordID: CKRecord.ID(recordName: "status-\(Self.macID)", zoneID: Self.zoneID))
		rec["macID"] = Self.macID
		rec["name"] = Host.current().localizedName ?? "Mac"
		rec["state"] = state
		rec["pausedUntil"] = m.pausedUntil
		rec["publicIP"] = m.externalIP ?? ""
		rec["blockedToday"] = m.blockedToday
		rec["reportedAt"] = Date()
		rec["allowAppliedAt"] = Date()
		rec["commandHandled"] = handledCommand
		rec["model"] = Self.model
		rec["recentBlocked"] = recent
		_ = try await Self.database.modifyRecords(saving: [rec], deleting: [], savePolicy: .allKeys)
		lastStatus = fields
		lastStatusWrite = Date()
	}

	/// 기종 이름 "Mac mini (2024)" — 아이폰 탭 아이콘 (1.0.2). `hw.model` 은 "Mac16,11" 이라 기기 트리 `/product` 의 product-name 을 쓴다
	/// (1.0.2 · 1.0.3 은 IOPlatformExpertDevice 를 읽어 늘 빈 값 → 아이폰이 모두 노트북 아이콘, 1.0.4 에서 고침)
	nonisolated static let model: String = {
		let dev = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
		guard dev != 0 else { return "" }
		defer { IOObjectRelease(dev) }
		guard let d = IORegistryEntryCreateCFProperty(dev, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data
		else { return "" }
		return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .controlCharacters.union(.whitespaces))
	}()

	/// 최근 차단한 IP 60개 (새것부터) → `recentBlocked` JSON. 아이폰 `RecentBlock` 과 같은 형식 — 바꾸면 양쪽
	/// [{"a":IP,"c":나라,"n":횟수,"t":1970초,"p":[TCP],"u":[UDP]}]
	private struct RecentBlock: Encodable { var a: String; var c: String?; var n: Int; var d: Int; var t: Int; var p: [Int]; var u: [Int] }
	static func recentJSON(_ blocked: [BlockedSource]) -> String {
		let list = blocked.sorted { $0.last > $1.last }.prefix(60).map {
			RecentBlock(a: $0.address, c: GeoIP.shared.country($0.address), n: $0.count, d: $0.today, t: Int($0.last.timeIntervalSince1970), p: $0.ports, u: $0.udpPorts)
		}
		guard let d = try? JSONEncoder().encode(Array(list)) else { return "[]" }
		return String(decoding: d, as: UTF8.self)
	}

	// MARK: 기록 ↔ 항목

	nonisolated static func record(_ e: AllowEntry) -> CKRecord {
		let r = CKRecord(recordType: allowType, recordID: CKRecord.ID(recordName: e.id.uuidString, zoneID: zoneID))
		r["address"] = e.address
		r["name"] = e.name
		r["expires"] = e.expires
		r["addedBy"] = e.addedBy
		r["added"] = e.added
		return r
	}

	nonisolated static func entry(_ r: CKRecord) -> AllowEntry? {
		guard let addr = r["address"] as? String, let id = UUID(uuidString: r.recordID.recordName) else { return nil }
		return AllowEntry(id: id, name: r["name"] as? String ?? addr, address: addr, expires: r["expires"] as? Date,
		                  addedBy: r["addedBy"] as? String ?? "", added: r["added"] as? Date ?? Date())
	}

	// MARK: 스키마 만들기 (개발 서명 Debug 빌드로 한 번: iGate --cloud-schema)

	nonisolated static let schemaArgument = "--cloud-schema"

	/// 개발 환경에 영역 · 기록 유형 · 칸을 만든다. 그 뒤 사용자가 CloudKit 콘솔에서 Deploy Schema Changes (Ai.md 17번)
	nonisolated static func runSchemaSeed() -> Never {
		Task.detached {
			do {
				let db = database
				_ = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
				let e = record(AllowEntry(name: "seed", address: "0.0.0.0", expires: Date(), addedBy: "seed"))
				let s = CKRecord(recordType: statusType, recordID: CKRecord.ID(recordName: "status-seed", zoneID: zoneID))
				s["macID"] = "seed"; s["name"] = "seed"; s["state"] = "off"; s["pausedUntil"] = Date(); s["publicIP"] = "0.0.0.0"
				s["blockedToday"] = 0; s["reportedAt"] = Date(); s["allowAppliedAt"] = Date(); s["commandHandled"] = Date()
				s["model"] = "seed"; s["recentBlocked"] = "[]"   // 기종 이름(아이폰 탭 아이콘) · 최근 차단 60개 JSON (2026-11-29)
				let c = CKRecord(recordType: commandType, recordID: CKRecord.ID(recordName: "command-seed", zoneID: zoneID))
				c["macID"] = "seed"; c["action"] = "off"; c["minutes"] = 0; c["sentAt"] = Date()
				let saved = try await db.modifyRecords(saving: [e, s, c], deleting: [], savePolicy: .allKeys)
				for (id, r) in saved.saveResults { if case .failure(let err) = r { print("저장 실패 \(id.recordName): \(err)"); exit(1) } }
				_ = try await db.modifyRecords(saving: [], deleting: [e.recordID, s.recordID, c.recordID])
				print("스키마 만듦: 영역 Gate · 형식 \(allowType), \(statusType), \(commandType)")
				exit(0)
			} catch {
				print("스키마 실패: \(error)")
				exit(1)
			}
		}
		dispatchMain()
	}
}
