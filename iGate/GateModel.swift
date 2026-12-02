import AppKit
import Observation
import ServiceManagement

typealias AllowEntry = GateConfig.Allow

/// 막은 기록 (IP 별로 묶음). 도우미가 pflog 를 읽어 넘긴다.
struct BlockedSource: Identifiable, Hashable {
	var id: String { address }
	var address: String
	var first: Date
	var last: Date
	var ports: [Int]
	var udpPorts: [Int]
	var count: Int
	/// 오늘 횟수 (최근 접속이 오늘이 아니면 0)
	var today: Int

	/// "5900, 22 · UDP 1900"
	var portText: String {
		let t = ports.map(String.init).joined(separator: ", ")
		let u = udpPorts.isEmpty ? "" : "UDP " + udpPorts.map(String.init).joined(separator: ", ")
		return [t, u].filter { !$0.isEmpty }.joined(separator: " · ")
	}
}

/// 앱 전체 상태. **앱이 기준**이다: 바꿀 때 도우미에 넘기고, 15초마다 받아 다르면 다시 넘긴다
/// (도우미가 다시 떠 앱을 기다리는 경우 등).
/// 막기는 앱이 떠 있을 때만 된다(도우미가 앱 연결을 본다). 앱이 뜰 때 막기는 "앱 실행 시 자동으로 차단" 로 정한다 (사용자 2026-11-29).
@MainActor @Observable
final class GateModel {
	static let shared = GateModel()

	/// 막기 켜짐 (사용자가 켠 상태. 잠깐 끄기 중이어도 true)
	var enabled: Bool { didSet { changed() } }
	/// 잠깐 끄기 끝나는 시각. nil = 잠깐 끄기 아님, .distantFuture = 무기한
	var pausedUntil: Date? { didSet { changed() } }
	var allow: [AllowEntry] { didSet { changed() } }
	/// 앱이 뜰 때(로그인 · 직접 실행 모두) 막기를 켠다. 끄면 뜰 때 막기를 끈다 — 지난 막기 상태는 이어지지 않는다
	var autoBlock: Bool { didSet { save() } }
	var externalIP: String?
	/// 메뉴 막대 "최근 차단한 IP" 를 눌렀을 때: 허용 목록 탭이 이 주소로 추가 시트를 띄우고 비운다
	var pendingAllowAddress: String?

	// 도우미
	var registration: SMAppService.Status = .notRegistered
	var helper: HelperStatus?
	var helperError: String?
	var helperInstalled: Bool { registration == .enabled && helper != nil }
	var blocked: [BlockedSource] {
		(helper?.blocked ?? []).map { BlockedSource(address: $0.address, first: $0.first, last: $0.last, ports: $0.ports, udpPorts: $0.udpPorts, count: $0.count,
		                                       today: Calendar.current.isDateInToday($0.last) ? ($0.today ?? 0) : 0) }
	}

	var config: GateConfig { GateConfig(enabled: enabled, pausedUntil: pausedUntil, allow: allow) }

	/// 늘 통과 (고칠 수 없음): 루프백 · 사설 · 링크 로컬 (도우미 lanTable 과 같게)
	static let alwaysAllow: [(String, String)] = [
		("루프백", "127.0.0.0/8, ::1"),
		("사설 대역 (LAN)", "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16"),
		("링크 로컬", "169.254.0.0/16, fe80::/10"),
		("IPv6 사설", "fc00::/7"),
		("멀티캐스트 · DHCP 응답", "224.0.0.0/4, ff00::/8, UDP 67 → 68"),
	]

	enum State { case off, on, paused, needsHelper, error }
	var state: State {
		if !enabled { return .off }
		if let p = pausedUntil, p > Date() { return .paused }
		guard helperInstalled else { return .needsHelper }
		return helper?.active == true ? .on : .error
	}

	var activeAllowCount: Int { allow.filter { !$0.isExpired }.count }
	var blockedToday: Int {
		blocked.reduce(0) { $0 + $1.today }
	}

	private let defaults = UserDefaults.standard
	private var loading = true
	/// 도우미 설정을 받아 맞추는 중 (넘기지 않는다)
	private var adopting = false
	private var pushing = false

	private init() {
		enabled = defaults.object(forKey: "enabled") as? Bool ?? false
		pausedUntil = defaults.object(forKey: "pausedUntil") as? Date
		autoBlock = defaults.object(forKey: "autoBlock") as? Bool ?? true
		allow = defaults.data(forKey: "allow").flatMap { [AllowEntry].from($0) } ?? []
		loading = false
	}

	private func save() {
		guard !loading else { return }
		defaults.set(enabled, forKey: "enabled")
		defaults.set(pausedUntil, forKey: "pausedUntil")
		defaults.set(autoBlock, forKey: "autoBlock")
		defaults.set(allow.json(), forKey: "allow")
	}

	/// 사용자가 바꿈 → 저장하고 도우미에 넘긴다
	private func changed() {
		guard !loading, !adopting else { return }
		save()
		push()
	}

	private func push() {
		guard registration == .enabled else { return }
		let c = config
		pushing = true
		Task {
			helperError = await HelperClient.shared.apply(c)
			pushing = false
			await refresh()
		}
	}

	/// 앱이 뜰 때 한 번: 막기를 "앱 실행 시 자동으로 차단" 대로 정하고(잠깐 끄기는 풂) 넘긴다
	func launched() {
		registration = HelperClient.shared.registration
		adopting = true
		enabled = autoBlock
		pausedUntil = nil
		adopting = false
		save()
		push()
	}

	/// 도우미 상태를 받아 온다. 설정이 다르면 앱 것을 다시 넘긴다
	func refresh() async {
		registration = HelperClient.shared.registration
		let s = await HelperClient.shared.status()
		helper = s
		guard let s, !pushing else { return }
		if s.config != config { push() }
	}

	// MARK: 잠깐 끄기

	func pause(minutes: Int?) {
		pausedUntil = minutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) } ?? .distantFuture
	}
	func resume() { pausedUntil = nil }

	// MARK: 허용 목록

	func add(name: String, address: String, hours: Int?) {
		let host = Host.current().localizedName ?? "이 Mac"
		let e = AllowEntry(name: name, address: address, expires: hours.map { Date().addingTimeInterval(TimeInterval($0 * 3600)) }, addedBy: host)
		allow.append(e)
		CloudSync.shared.upload(e)
	}
	func remove(_ ids: Set<AllowEntry.ID>) {
		allow.removeAll { ids.contains($0.id) }
		CloudSync.shared.delete(Array(ids))
	}

	/// iCloud 목록(모든 기기가 같이 쓰는 하나)을 받아 맞춘다 → 에이전트로 넘어간다
	func setAllowFromCloud(_ list: [AllowEntry]) {
		if list != allow { allow = list }
	}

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
