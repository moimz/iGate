import Foundation

// 앱(com.moimz.iGate) ↔ root 도우미(com.moimz.iGate.helper) 가 같이 쓰는 약속. 두 대상에 모두 들어간다.

enum HelperXPC {
	/// 도우미 plist(Support/com.moimz.iGate.helper.plist)의 Label · MachServices 이름과 같아야 한다.
	static let machServiceName = "com.moimz.iGate.helper"
	static let plistName = "com.moimz.iGate.helper.plist"
	/// 앱이 기대하는 도우미 약속 판. 약속을 바꾸면 올린다 → 앱이 옛 도우미를 보면 다시 띄우게 한다.
	static let protocolVersion = 4

	/// 우리 팀(XSDBV8D2XL)이 서명한 상대만 받는다. 도우미는 앱만, 앱은 도우미만 상대한다. (iNAS 와 같은 모양)
	static let appRequirement = requirement("com.moimz.iGate")
	static let helperRequirement = requirement("com.moimz.iGate.helper")
	private static func requirement(_ identifier: String) -> String {
		"anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"XSDBV8D2XL\""
	}

	static func interface() -> NSXPCInterface { NSXPCInterface(with: IGateHelperProtocol.self) }
}

/// 앱 → 도우미. 값은 JSON(GateConfig · HelperStatus)으로 주고받는다.
@objc protocol IGateHelperProtocol {
	func protocolVersion(reply: @escaping (Int) -> Void)
	/// 설정을 적용한다. 오류 글 또는 nil.
	/// (되돌리기 안전장치는 뺐다 — 원격에서 켜도 이미 붙은 연결은 안 끊겨 "유지" 를 누르게 되니 소용없었다. 사용자 2026-11-29)
	func apply(_ config: Data, reply: @escaping (String?) -> Void)
	/// 지금 상태 (HelperStatus JSON)
	func status(reply: @escaping (Data) -> Void)
	/// 차단 기록을 지운다. before 시각(1970 기준 초)보다 마지막 차단이 앞선 IP 만 지운다 (0 = 모두)
	func clearBlocked(before: Double, reply: @escaping () -> Void)
}

/// 앱이 도우미에 넘기는 설정. 도우미가 /Library/Application Support/iGate/config.json 에 저장해 재시동 때 다시 올린다.
struct GateConfig: Codable, Equatable {
	var enabled = false
	/// 잠깐 끄기 끝 (.distantFuture = 다시 켤 때까지)
	var pausedUntil: Date?
	var allow: [Allow] = []

	/// 허용 목록 한 줄. 주소는 IP 하나("1.2.3.4") 또는 대역("1.2.3.0/24", IPv6 는 보통 "/64").
	struct Allow: Codable, Equatable, Hashable, Identifiable {
		var id = UUID()
		var name: String
		var address: String
		/// nil = 계속
		var expires: Date?
		var addedBy: String
		var added = Date()

		var isExpired: Bool { expires.map { $0 < Date() } ?? false }
	}

	/// 지금 막아야 하는지 (켜짐이고 잠깐 끄기 중 아님)
	func isActive(at now: Date = Date()) -> Bool {
		enabled && !(pausedUntil.map { $0 > now } ?? false)
	}
	func liveAddresses(at now: Date = Date()) -> [String] {
		allow.filter { $0.expires.map { $0 > now } ?? true }.map(\.address)
	}
}

/// 도우미 → 앱
struct HelperStatus: Codable {
	var protocolVersion = HelperXPC.protocolVersion
	/// pf 규칙이 걸려 막는 중
	var active = false
	var pfEnabled = false
	var config = GateConfig()
	var blocked: [Blocked] = []
	var lastError: String?
	/// 앱에서 설정을 받은 적이 있음 (config.json 이 있음). false 면 앱이 자기 설정을 넘긴다
	var configured = false

	struct Blocked: Codable, Hashable {
		var address: String
		var first: Date
		var last: Date
		/// TCP 포트
		var ports: [Int]
		var udpPorts: [Int]
		var count: Int
	}
}

extension Encodable {
	func json() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
}
extension Decodable {
	static func from(_ data: Data) -> Self? { try? JSONDecoder().decode(Self.self, from: data) }
}
