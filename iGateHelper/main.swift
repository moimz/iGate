import Foundation

// iGate root 도우미 (LaunchDaemon, SMAppService.daemon). 하는 일은 pf 규칙 넣고 빼기와 막은 기록(pflog) 읽기뿐.
// 1단계 시험(Ai/iGate.md "1단계 시험 결과")에서 확인한 방법 그대로:
//   - 시스템 기본 규칙에 anchor "com.apple/*" 가 이미 있어 com.apple/iGate 앵커만 넣으면 평가된다(/etc/pf.conf 안 건드림)
//   - pfctl -E 가 준 토큰은 pfctl 이 끝나도 남는다 → 파일에 적어 두고 끌 때 pfctl -X 로 반납
//   - 허용 목록은 table 만 바꿔도 바로 반영
//   - 막은 기록은 pflog0 + tcpdump --immediate-mode (없으면 버퍼가 안 차 기록이 안 나온다)
// 모든 상태는 메인 큐에서만 만진다.

let anchor = "com.apple/iGate"
let dir = URL(fileURLWithPath: "/Library/Application Support/iGate", isDirectory: true)
let configURL = dir.appendingPathComponent("config.json")
let tokenURL = dir.appendingPathComponent("pf-token")
/// 차단 기록. 메모리에만 두면 업데이트 · 재시동 때 날아가서(빌드 16) 1분마다 · 끝날 때 저장
let blockedURL = dir.appendingPathComponent("blocked.json")

/// 늘 통과: 루프백 · 사설 · 링크 로컬 (앱 GateModel.alwaysAllow 와 같게)
let lanTable = "127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, ::1, fe80::/10, fc00::/7"

@discardableResult
func run(_ path: String, _ args: [String], input: String? = nil) -> (Int32, String) {
	let p = Process()
	p.executableURL = URL(fileURLWithPath: path)
	p.arguments = args
	let out = Pipe()
	p.standardOutput = out
	p.standardError = out
	let inPipe = Pipe()
	if input != nil { p.standardInput = inPipe }
	do { try p.run() } catch { return (-1, "\(error)") }
	if let input {
		inPipe.fileHandleForWriting.write(Data(input.utf8))
		try? inPipe.fileHandleForWriting.close()
	}
	let data = out.fileHandleForReading.readDataToEndOfFile()
	p.waitUntilExit()
	let text = String(decoding: data, as: UTF8.self)
		.split(separator: "\n").filter { !$0.contains("ALTQ") }.joined(separator: "\n")
	return (p.terminationStatus, text)
}
@discardableResult func pfctl(_ args: String..., input: String? = nil) -> (Int32, String) { run("/sbin/pfctl", args, input: input) }
@discardableResult func pfctlList(_ args: [String]) -> (Int32, String) { run("/sbin/pfctl", args) }

func log(_ s: String) {
	FileHandle.standardError.write(Data("\(Date().formatted(.iso8601)) \(s)\n".utf8))
}

final class Gate {
	static let shared = Gate()

	private(set) var config = GateConfig()
	/// 지금 걸려 있는 규칙이 만든 것 (같으면 다시 안 넣는다)
	private var appliedRules: String?
	private var appliedTable: [String]?
	/// igate_lan 에 넣은 이 Mac 의 망 (와이파이를 바꾸면 5초 안에 다시 넣는다)
	private var appliedNets: [String]?
	private var lastError: String?
	private var configured = false
	/// 지금 붙어 있는 앱 연결 수. **막기는 앱이 떠 있을 때만** (사용자 2026-11-29): 부팅 때 · 앱을 끄면 안 막는다.
	/// 켤지 말지는 앱이 뜰 때 "앱 실행 시 자동으로 막기" 로 정해 넘긴다.
	private var appConnections = 0
	/// 도우미만 업데이트로 다시 떴을 때, 앱이 다시 붙을 때까지 앞 규칙을 이어서 쥐고 있는 시한
	private var handoverUntil: Date?

	private var tcpdump: Process?
	private var blocked: [String: HelperStatus.Blocked] = [:]
	/// 같은 접속의 SYN 재전송을 한 번으로 센다: "주소.포트" → 본 시각
	private var recentSYN: [String: Date] = [:]

	func start() {
		try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		// 앞 실행이 남긴 tcpdump (도우미가 갑자기 죽었을 때)
		run("/usr/bin/pkill", ["-9", "-f", "tcpdump -l -n -e --immediate-mode -i pflog0"])
		// pflog0 은 뜰 때 한 번만 만들고 지우지 않는다: 인터페이스가 생기거나 없어지면 macOS 네트워크 프레임워크(URLSession 등)가
		// "네트워크가 바뀌었다" 며 열린 연결을 끊는다 — 맥북 1.0 에서 차단을 켜는 순간 나라 자료 받기가 -1005 로 끊겼다
		run("/sbin/ifconfig", ["pflog0", "create"])
		// 앞 실행(업데이트로 다시 뜬 경우)이 남긴 토큰. 재시동 뒤면 이미 없어 반납이 실패해도 괜찮다
		let oldToken = try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
		try? FileManager.default.removeItem(at: tokenURL)
		if let d = try? Data(contentsOf: configURL), let c = GateConfig.from(d) { config = c; configured = true }
		if let d = try? Data(contentsOf: blockedURL), let b = [HelperStatus.Blocked].from(d) {
			blocked = Dictionary(b.map { ($0.address, $0) }, uniquingKeysWith: { a, _ in a })
		}
		_ = exeStamp
		log("시작: \(exePath) 켜짐=\(config.enabled) 허용 \(config.allow.count)개")
		// 업데이트로 다시 떴으면 앞 규칙이 아직 걸려 있다(재시동 뒤면 pf 가 꺼져 있어 없다) → 앱이 다시 붙을 때까지 30초 이어서 쥔다.
		// 새 토큰을 먼저 받고 규칙을 갈아 끼운 뒤(-f 는 앵커를 통째로 바꿈) 옛 토큰을 반납 → 틈이 없다
		let rulesLeft = !pfctl("-a", anchor, "-s", "rules").1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
		if rulesLeft && config.isActive() {
			handoverUntil = Date().addingTimeInterval(30)
			log("앞 규칙 넘겨받음 — 앱을 30초 기다림")
			sync()
		} else {
			pfctl("-a", anchor, "-F", "all")
		}
		if let oldToken, !oldToken.isEmpty { pfctl("-X", oldToken) }
		Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in Gate.shared.tick() }
	}

	// MARK: XPC 에서

	func apply(_ new: GateConfig) -> String? {
		config = new
		configured = true
		save()
		sync()
		return lastError
	}

	func status() -> HelperStatus {
		var s = HelperStatus()
		s.active = appliedRules != nil
		s.pfEnabled = pfctl("-s", "info").1.contains("Status: Enabled")
		s.config = config
		s.blocked = Array(blocked.values)
		s.lastError = lastError
		s.configured = configured
		return s
	}

	func clearBlocked(before: Date?) {
		if let before { blocked = blocked.filter { $0.value.last >= before } } else { blocked = [:] }
		blockedDirty = true
		saveBlocked()
		log("차단 기록 지움: \(before.map { "\($0) 이전" } ?? "모두") → \(blocked.count)개 남음")
	}

	private var blockedDirty = false
	private var lastBlockedSave = Date()
	func saveBlocked() {
		guard blockedDirty else { return }
		try? Array(blocked.values).json().write(to: blockedURL, options: .atomic)
		blockedDirty = false
		lastBlockedSave = Date()
	}

	func appConnected() {
		appConnections += 1
		handoverUntil = nil
		log("앱 붙음 (\(appConnections))")
		sync()
	}
	func appDisconnected() {
		appConnections = max(0, appConnections - 1)
		log("앱 떨어짐 (\(appConnections))")
		sync()
	}
	/// 지금 막아야 하는지: 설정이 켜짐이고, 앱이 붙어 있거나 넘겨받는 중
	private var shouldBlock: Bool {
		config.isActive() && (appConnections > 0 || (handoverUntil.map { $0 > Date() } ?? false))
	}

	// MARK: 적용

	/// 앱을 새로 설치해도 launchd 는 떠 있는 도우미를 그대로 둔다 → 실행 파일이 바뀌면 스스로 끝내고 KeepAlive 로 새 파일로 뜬다.
	/// 경로는 처음 뜰 때 한 번만 잡는다: 설치 때 옛 앱이 휴지통으로 가면 실행 중인 파일의 경로도 휴지통으로 따라가서(빌드 7),
	/// 그 뒤에 다시 물으면 바뀐 걸 못 본다. launchd 는 BundleProgram 을 상대 경로로 넘겨 arguments[0] 도 못 쓴다 → proc_pidpath
	private let exePath: String = {
		var buf = [CChar](repeating: 0, count: 4096)
		return proc_pidpath(getpid(), &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
	}()
	private lazy var exeStamp = stamp()
	private func stamp() -> String {
		guard let a = try? FileManager.default.attributesOfItem(atPath: exePath) else { return "없음" }
		return "\(a[.systemFileNumber] ?? 0)-\(a[.modificationDate] ?? 0)"
	}

	private func tick() {
		if stamp() != exeStamp {
			// 규칙 · 토큰은 그대로 두고 끝낸다 → 새 도우미가 넘겨받는다 (빼고 끝내면 다시 뜰 때까지 몇 초 ~ 10초 열린다: 빌드 9 시험에서 12초)
			log("실행 파일이 바뀜 — 규칙은 두고 다시 뜸")
			saveBlocked()
			stopTcpdump()
			exit(0)
		}
		sync()
		if Date().timeIntervalSince(lastBlockedSave) >= 60 { saveBlocked() }
		let cut = Date().addingTimeInterval(-120)
		recentSYN = recentSYN.filter { $0.value > cut }
	}

	private func save() {
		try? config.json().write(to: configURL, options: .atomic)
	}

	/// 지금 설정대로 pf 를 맞춘다 (잠깐 끄기 · 만료도 여기서 처리)
	private func sync() {
		if shouldBlock {
			turnOn(config.liveAddresses())
		} else if appliedRules != nil {
			turnOff()
		}
	}

	private func rules() -> String {
		"""
		table <igate_lan> persist { \(lanTable) }
		table <igate_allow> persist
		pass in quick on lo0 all
		pass out quick proto udp all keep state (udp.multiple 300, udp.single 120)
		pass in quick proto udp from any port 67 to any port 68
		pass in quick proto udp from any port 547 to any port 546
		pass in quick from any to { 224.0.0.0/4, 255.255.255.255, ff00::/8 }
		pass in quick from <igate_lan> to any
		pass in quick from <igate_allow> to any
		block drop in log quick proto tcp from any to any flags S/SA
		block drop in log quick proto udp from any to any

		"""
		// DHCP(67 → 68) · DHCPv6(547 → 546) 응답은 늘 통과: IP 를 받기 전이라 상태도 없고 같은 망인지도 모른다 — 막으면 새 와이파이에서 IP 를 못 받는다.
		// 멀티캐스트 · 브로드캐스트(mDNS · Bonjour · NetBIOS)는 같은 망 안에서만 오가니 통과. 같은 망(서브넷)은 igate_lan 에 넣는다(applyLocalNets).
		// UDP 는 연결 표시(SYN)가 없어 들어오는 건 다 막고, 이 Mac 이 먼저 보낸 UDP 만 상태(keep state)로 응답을 들인다
		// (DNS · NTP · QUIC · iVNC 고성능 영상 등). 상태는 오가면 5분 · 한쪽만이면 2분 유지 — 기본 60초면 쉬던 QUIC(애플 443)의
		// 늦은 응답이 새 연결로 보여 차단됐다 (2026-11-29 차단 기록에 17.248.221.68 → 56426). 허용 · LAN 은 TCP · UDP 모두 통과 (사용자 2026-11-29 UDP 도 차단)
		// ↑ 끝 빈 줄: pfctl 은 마지막 줄 끝에 줄바꿈이 없으면 그 줄을 syntax error 로 본다 (빌드 4 에서 겪음)
	}

	private func turnOn(_ allow: [String]) {
		if appliedRules == nil {
			let (code, out) = pfctl("-E")
			if let t = out.range(of: #"Token : (\d+)"#, options: .regularExpression).map({ String(out[$0]).replacingOccurrences(of: "Token : ", with: "") }) {
				try? t.write(to: tokenURL, atomically: true, encoding: .utf8)
			} else {
				lastError = "pf 켜기 실패(\(code)): \(out)"
				log(lastError!)
				return
			}
		}
		let r = rules()
		if r != appliedRules {
			let (code, out) = pfctl("-a", anchor, "-f", "-", input: r)
			guard code == 0 else {
				lastError = "규칙 넣기 실패(\(code)): \(out)"
				log(lastError!)
				return
			}
			appliedRules = r
			appliedTable = nil
			appliedNets = nil
			log("규칙 넣음")
		}
		if allow != appliedTable {
			let (code, out) = pfctlList(["-a", anchor, "-t", "igate_allow", "-T", "replace"] + allow)
			if code != 0 {
				lastError = "허용 목록 실패(\(code)): \(out)"
				log(lastError!)
				return
			}
			appliedTable = allow
			log("허용 목록 \(allow.count)개")
		}
		applyLocalNets()
		lastError = nil
		startTcpdump()
	}

	/// 고정 LAN 대역 + 지금 붙은 망(LocalNetworks) 을 igate_lan 에
	private func applyLocalNets() {
		let nets = LocalNetworks.current()
		guard nets != appliedNets else { return }
		let fixed = lanTable.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
		let (code, out) = pfctlList(["-a", anchor, "-t", "igate_lan", "-T", "replace"] + fixed + nets)
		if code == 0 { appliedNets = nets; log("같은 망: \(nets.joined(separator: " "))") } else { log("같은 망 넣기 실패: \(out)") }
	}

	func turnOff() {
		stopTcpdump()
		pfctl("-a", anchor, "-F", "all")
		releaseToken()
		appliedRules = nil
		appliedTable = nil
		appliedNets = nil
		lastError = nil
		log("규칙 뺌")
	}

	private func releaseToken() {
		guard let t = try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return }
		pfctl("-X", t)
		try? FileManager.default.removeItem(at: tokenURL)
	}

	// MARK: 막은 기록 (pflog)

	private func startTcpdump() {
		guard tcpdump?.isRunning != true else { return }
		let p = Process()
		p.executableURL = URL(fileURLWithPath: "/usr/sbin/tcpdump")
		p.arguments = ["-l", "-n", "-e", "--immediate-mode", "-i", "pflog0"]
		let out = Pipe()
		p.standardOutput = out
		p.standardError = FileHandle.nullDevice
		var buffer = Data()
		out.fileHandleForReading.readabilityHandler = { h in
			let chunk = h.availableData
			guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
			buffer.append(chunk)
			while let nl = buffer.firstIndex(of: 0x0A) {
				let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
				buffer.removeSubrange(buffer.startIndex...nl)
				DispatchQueue.main.async { Gate.shared.record(line) }
			}
		}
		p.terminationHandler = { _ in
			DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
				// 규칙이 걸려 있는데 tcpdump 가 죽었으면 다시 띄운다
				if Gate.shared.appliedRules != nil { Gate.shared.startTcpdump() }
			}
		}
		do { try p.run(); tcpdump = p } catch { log("tcpdump 실패: \(error)") }
	}

	func stopTcpdump() {
		guard let p = tcpdump else { return }
		tcpdump = nil
		p.terminationHandler = nil
		// SIGTERM 은 BPF 읽기에 걸려 안 먹을 수 있다(1단계 시험) → 바로 SIGKILL
		kill(p.processIdentifier, SIGKILL)
	}

	/// "… rule 0.iGate.3/0(match): block in on en0: 203.0.113.5.62494 > 192.168.0.2.5999: Flags [S], …"
	func record(_ line: String) {
		guard line.contains(".iGate."), line.contains("block in on "),
		      let colon = line.range(of: ": ", range: line.range(of: "block in on ")!.upperBound..<line.endIndex)
		else { return }
		let rest = line[colon.upperBound...]
		let parts = rest.split(separator: " ", maxSplits: 3)
		guard parts.count >= 3, parts[1] == ">" else { return }
		let src = String(parts[0]), dst = String(parts[2].dropLast())   // dst 끝 ':' 빼기
		guard let sDot = src.lastIndex(of: "."), let dDot = dst.lastIndex(of: "."), let port = Int(dst[dst.index(after: dDot)...]) else { return }
		let ip = String(src[..<sDot])
		// TCP 줄에는 늘 "Flags [" 가 있다. UDP 는 tcpdump 가 "UDP" 가 아니라 "quic" 등으로 풀어 쓰기도 해서(443) 이걸로 가린다
		let udp = !rest.contains("Flags [")
		let now = Date()
		if let seen = recentSYN[src], now.timeIntervalSince(seen) < 120 { return }   // 같은 접속의 재전송 (UDP 는 같은 보낸 쪽 포트의 2분 안 패킷)
		recentSYN[src] = now
		var b = blocked[ip] ?? HelperStatus.Blocked(address: ip, first: now, last: now, ports: [], udpPorts: [], count: 0)
		b.today = Calendar.current.isDate(b.last, inSameDayAs: now) ? (b.today ?? 0) + 1 : 1
		b.last = now
		b.count += 1
		if udp {
			if !b.udpPorts.contains(port) { b.udpPorts.append(port); b.udpPorts.sort() }
		} else if !b.ports.contains(port) { b.ports.append(port); b.ports.sort() }
		blocked[ip] = b
		blockedDirty = true
		// 너무 많아지면 오래된 것부터 버린다
		if blocked.count > 5000 {
			for k in blocked.values.sorted(by: { $0.last < $1.last }).prefix(1000).map(\.address) { blocked[k] = nil }
		}
	}
}

// MARK: - XPC

final class Export: NSObject, IGateHelperProtocol {
	func protocolVersion(reply: @escaping (Int) -> Void) { reply(HelperXPC.protocolVersion) }
	func apply(_ config: Data, reply: @escaping (String?) -> Void) {
		guard let c = GateConfig.from(config) else { reply("설정을 읽지 못함"); return }
		DispatchQueue.main.async { reply(Gate.shared.apply(c)) }
	}
	func status(reply: @escaping (Data) -> Void) {
		DispatchQueue.main.async { reply(Gate.shared.status().json()) }
	}
	func clearBlocked(before: Double, reply: @escaping () -> Void) {
		DispatchQueue.main.async { Gate.shared.clearBlocked(before: before > 0 ? Date(timeIntervalSince1970: before) : nil); reply() }
	}
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
	func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
		c.setCodeSigningRequirement(HelperXPC.appRequirement)
		c.exportedInterface = HelperXPC.interface()
		c.exportedObject = Export()
		c.invalidationHandler = { DispatchQueue.main.async { Gate.shared.appDisconnected() } }
		c.resume()
		DispatchQueue.main.async { Gate.shared.appConnected() }
		return true
	}
}

signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler {
	// launchd 가 끝낼 때(도우미 끔 · 앱 지움 · 업데이트): 규칙을 뺀다(열린 쪽으로). 관리할 도우미 없이 규칙만 남아
	// 계속 막히는 일이 없게. 업데이트 · 재시작이면 KeepAlive 로 곧 다시 떠 config.json 으로 다시 건다.
	log("SIGTERM — 규칙 빼고 끝냄")
	Gate.shared.saveBlocked()
	Gate.shared.turnOff()
	exit(0)
}
termSource.resume()

let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: HelperXPC.machServiceName)
listener.delegate = delegate
listener.resume()
Gate.shared.start()
RunLoop.main.run()
