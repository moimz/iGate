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
		/// last 와 같은 날의 횟수 (날이 바뀐 뒤 처음 오면 0 부터). 옛 기록 · 옛 도우미는 nil
		var today: Int?
	}
}

extension Encodable {
	func json() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
}
extension Decodable {
	static func from(_ data: Data) -> Self? { try? JSONDecoder().decode(Self.self, from: data) }
}

/// 이 Mac 이 지금 붙어 있는 망(서브넷). 사설 대역이 아니어도 같은 망이면 LAN 으로 본다
/// (회사망처럼 공인 IP 를 바로 받는 맥에서 같은 망 기기의 mDNS · NetBIOS 가 막혔다, 맥북 2026-11-29).
/// 이더넷 · 와이파이(en*) · bridge 만, VPN(utun 등)은 뺀다. 너무 넓은 망(IPv4 /16 · IPv6 /48 보다 넓음)은 넣지 않는다.
enum LocalNetworks {
	static func current() -> [String] {
		var out = Set<String>()
		var head: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&head) == 0, let first = head else { return [] }
		defer { freeifaddrs(head) }
		var p: UnsafeMutablePointer<ifaddrs>? = first
		while let i = p {
			defer { p = i.pointee.ifa_next }
			let name = String(cString: i.pointee.ifa_name)
			guard name.hasPrefix("en") || name.hasPrefix("bridge"),
			      i.pointee.ifa_flags & UInt32(IFF_UP) != 0,
			      let addr = i.pointee.ifa_addr, let mask = i.pointee.ifa_netmask else { continue }
			if addr.pointee.sa_family == UInt8(AF_INET) {
				let a = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
				let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
				let bits = m.nonzeroBitCount
				guard bits >= 16, bits < 32 else { continue }
				let net = a & m
				out.insert("\(net >> 24).\(net >> 16 & 255).\(net >> 8 & 255).\(net & 255)/\(bits)")
			} else if addr.pointee.sa_family == UInt8(AF_INET6) {
				var a = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
				let m = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
				let mb = withUnsafeBytes(of: m) { Array($0) }
				let bits = mb.reduce(0) { $0 + $1.nonzeroBitCount }
				let (b0, b1) = withUnsafeBytes(of: a) { ($0[0], $0[1]) }
				// 링크 로컬(fe80::/10)은 이미 항상 허용, 너무 넓은 망은 뺀다
				guard bits >= 48, bits < 128, !(b0 == 0xFE && b1 & 0xC0 == 0x80) else { continue }
				withUnsafeMutableBytes(of: &a) { b in for k in 0..<16 { b[k] &= mb[k] } }
				var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
				guard inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil else { continue }
				out.insert("\(String(cString: buf))/\(bits)")
			}
		}
		return out.sorted()
	}
}
