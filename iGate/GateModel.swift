import Foundation
import Observation
import ServiceManagement

/// 허용 목록 한 줄. 주소는 IP 하나("1.2.3.4") 또는 대역("1.2.3.0/24", IPv6 는 보통 "/64").
struct AllowEntry: Identifiable, Codable, Hashable {
	var id = UUID()
	var name: String
	var address: String
	/// nil = 계속
	var expires: Date?
	var addedBy: String
	var added = Date()

	var isExpired: Bool { expires.map { $0 < Date() } ?? false }
}

/// 막은 기록 (IP 별로 묶음). 도우미가 pflog 를 읽어 넘길 자리 — 2단계 초안에서는 비어 있다.
struct BlockedSource: Identifiable, Hashable {
	var id: String { address }
	var address: String
	var first: Date
	var last: Date
	var ports: Set<Int>
	var count: Int
}

/// 앱 전체 상태. 지금은 화면 초안용: 켜기 · 잠깐 끄기 · 허용 목록은 이 맥에 저장만 하고 pf 에는 아직 반영하지 않는다(root 도우미가 붙으면 반영).
@MainActor @Observable
final class GateModel {
	static let shared = GateModel()

	/// 막기 켜짐 (사용자가 켠 상태. 잠깐 끄기 중이어도 true)
	var enabled: Bool { didSet { save() } }
	/// 잠깐 끄기 끝나는 시각. nil = 잠깐 끄기 아님, .distantFuture = 다시 켤 때까지
	var pausedUntil: Date? { didSet { save() } }
	var allow: [AllowEntry] { didSet { save() } }
	/// 적용 뒤 이 시간 안에 "확인" 이 없으면 되돌리기 (분, 0 = 안 함)
	var revertMinutes: Int { didSet { save() } }
	var blocked: [BlockedSource] = []
	var externalIP: String?
	/// 메뉴 막대 "최근 막은 IP" 를 눌렀을 때: 허용 목록 탭이 이 주소로 추가 시트를 띄우고 비운다
	var pendingAllowAddress: String?
	/// root 도우미 상태 (아직 없음)
	var helperInstalled = false

	/// 늘 통과 (고칠 수 없음): 루프백 · 사설 · 링크 로컬
	static let alwaysAllow: [(String, String)] = [
		("루프백", "127.0.0.0/8, ::1"),
		("사설 대역 (LAN)", "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16"),
		("링크 로컬", "169.254.0.0/16, fe80::/10"),
		("IPv6 사설", "fc00::/7"),
	]

	enum State { case off, on, paused, needsHelper }
	var state: State {
		if !enabled { return .off }
		if let p = pausedUntil, p > Date() { return .paused }
		return helperInstalled ? .on : .needsHelper
	}

	var activeAllowCount: Int { allow.filter { !$0.isExpired }.count }
	var blockedToday: Int {
		let start = Calendar.current.startOfDay(for: Date())
		return blocked.filter { $0.last >= start }.reduce(0) { $0 + $1.count }
	}

	private let defaults = UserDefaults.standard
	private var loading = true

	private init() {
		enabled = defaults.object(forKey: "enabled") as? Bool ?? false
		pausedUntil = defaults.object(forKey: "pausedUntil") as? Date
		revertMinutes = defaults.object(forKey: "revertMinutes") as? Int ?? 5
		if let d = defaults.data(forKey: "allow"), let a = try? JSONDecoder().decode([AllowEntry].self, from: d) {
			allow = a
		} else {
			allow = []
		}
		loading = false
		if let p = pausedUntil, p <= Date() { pausedUntil = nil }
	}

	private func save() {
		guard !loading else { return }
		defaults.set(enabled, forKey: "enabled")
		defaults.set(pausedUntil, forKey: "pausedUntil")
		defaults.set(revertMinutes, forKey: "revertMinutes")
		if let d = try? JSONEncoder().encode(allow) { defaults.set(d, forKey: "allow") }
	}

	// MARK: 잠깐 끄기

	func pause(minutes: Int?) {
		pausedUntil = minutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) } ?? .distantFuture
	}
	func resume() { pausedUntil = nil }

	/// 잠깐 끄기 시간이 지났으면 푼다 (메뉴 · 타이머에서 부름)
	func tick() {
		if let p = pausedUntil, p <= Date() { pausedUntil = nil }
	}

	// MARK: 허용 목록

	func add(name: String, address: String, hours: Int?) {
		let host = Host.current().localizedName ?? "이 Mac"
		allow.append(AllowEntry(name: name, address: address, expires: hours.map { Date().addingTimeInterval(TimeInterval($0 * 3600)) }, addedBy: host))
	}
	func remove(_ ids: Set<AllowEntry.ID>) { allow.removeAll { ids.contains($0.id) } }

	// MARK: 바깥 IP

	func refreshExternalIP() async {
		var req = URLRequest(url: URL(string: "https://api.ipify.org")!)
		req.timeoutInterval = 5
		guard let (data, _) = try? await URLSession.shared.data(for: req),
		      let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty
		else { return }
		externalIP = s
	}
}

// MARK: - 주소 검사

enum AddressCheck {
	/// IPv4 · IPv6 주소, 또는 "/숫자" 대역이면 true
	static func isValid(_ s: String) -> Bool {
		let parts = s.split(separator: "/", omittingEmptySubsequences: false)
		guard parts.count <= 2, let ip = parts.first.map(String.init) else { return false }
		var v4 = in_addr(), v6 = in6_addr()
		let max: Int
		if inet_pton(AF_INET, ip, &v4) == 1 { max = 32 } else if inet_pton(AF_INET6, ip, &v6) == 1 { max = 128 } else { return false }
		if parts.count == 2 {
			guard let n = Int(parts[1]), (0...max).contains(n) else { return false }
		}
		return true
	}
}

// MARK: - 로그인 때 실행

enum LoginItem {
	static var isOn: Bool { SMAppService.mainApp.status == .enabled }
	static func set(_ on: Bool) throws {
		if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
	}
}

// MARK: - 버전 표시 (Ai.md 10번 "앱 안의 버전 표시")

enum AppVersion {
	/// "0.1 (빌드 3 · abc1234)"
	static var text: String {
		let info = Bundle.main.infoDictionary ?? [:]
		let v = info["CFBundleShortVersionString"] as? String ?? "?"
		let b = info["CFBundleVersion"] as? String ?? "?"
		let c = info["IGateCommit"] as? String
		return c.map { "\(v) (빌드 \(b) · \($0))" } ?? "\(v) (빌드 \(b))"
	}
}
