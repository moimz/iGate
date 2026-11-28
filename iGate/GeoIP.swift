import Foundation
import Observation

/// IP → 나라(국기). 세계 5개 RIR(ARIN · RIPE · APNIC · LACNIC · AFRINIC)이 매일 공개하는 delegated-extended 파일
/// (`기관|나라|ipv4|시작|주소 개수|날짜|allocated…`, IPv6 는 개수 자리가 접두 길이)을 일주일에 한 번 받아
/// 정렬한 범위 표로 줄여 ~/Library/Application Support/iGate/geo.bin 에 두고 이 Mac 안에서만 찾는다 (IP 를 바깥에 묻지 않음).
/// 등록 나라라 실제 위치와 다를 수 있다. (사용자 2026-11-29 "RIR 자료로")
@MainActor @Observable
final class GeoIP {
	static let shared = GeoIP()

	struct V4 { var start: UInt32; var end: UInt32; var cc: UInt16 }
	/// IPv6 는 앞 64비트만 본다 (RIR 할당은 /64 보다 넓다)
	struct V6 { var start: UInt64; var end: UInt64; var cc: UInt16 }

	private(set) var v4: [V4] = []
	private(set) var v6: [V6] = []
	/// 자료를 만든 시각 (nil = 아직 없음)
	private(set) var updated: Date?
	private(set) var updating = false
	private(set) var lastError: String?

	nonisolated static let sources = [
		"https://ftp.arin.net/pub/stats/arin/delegated-arin-extended-latest",
		"https://ftp.ripe.net/pub/stats/ripencc/delegated-ripencc-extended-latest",
		"https://ftp.apnic.net/stats/apnic/delegated-apnic-extended-latest",
		"https://ftp.lacnic.net/pub/stats/lacnic/delegated-lacnic-extended-latest",
		"https://ftp.afrinic.net/pub/stats/afrinic/delegated-afrinic-extended-latest",
	]
	nonisolated private static let cacheURL: URL = {
		let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("iGate", isDirectory: true)
		try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
		return d.appendingPathComponent("geo.bin")
	}()

	/// 앱이 뜰 때: 저장해 둔 표를 읽고, 없거나 7일 지났으면 새로 받는다. 하루에 한 번 다시 본다
	func start() {
		Task.detached(priority: .utility) {
			let loaded = Self.load()
			await MainActor.run {
				if let loaded { self.v4 = loaded.0; self.v6 = loaded.1; self.updated = loaded.2 }
				self.refreshIfOld()
			}
		}
		Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in
			MainActor.assumeIsolated { GeoIP.shared.refreshIfOld() }
		}
	}

	func refreshIfOld() {
		if let u = updated, Date().timeIntervalSince(u) < 7 * 24 * 3600 { return }
		refresh()
	}

	func refresh() {
		guard !updating else { return }
		updating = true
		Task.detached(priority: .utility) {
			let (table, failed, error) = await Self.build()
			await MainActor.run {
				self.updating = false
				if let table {
					self.v4 = table.0; self.v6 = table.1
				}
				if failed == 0 {
					self.updated = Date(); self.lastError = nil
				} else {
					// 하나라도 못 받았으면(받은 것만으로는 만들어 둠) 잠시 뒤 다시 받는다 — 맥북 1.0 에서 하나가 끊기자
					// 자료를 아예 안 만들고 다시 받지도 않아 국기가 안 나왔다
					self.lastError = error
					let wait: TimeInterval = table == nil ? 300 : 600
					DispatchQueue.main.asyncAfter(deadline: .now() + wait) { MainActor.assumeIsolated { GeoIP.shared.refresh() } }
				}
			}
		}
	}

	// MARK: 찾기

	/// "KR" 같은 두 글자 나라 코드
	func country(_ ip: String) -> String? {
		var a4 = in_addr(), a6 = in6_addr()
		if inet_pton(AF_INET, ip, &a4) == 1 {
			let x = UInt32(bigEndian: a4.s_addr)
			return Self.code(Self.find(v4, x, \.start, \.end)?.cc)
		}
		if inet_pton(AF_INET6, ip, &a6) == 1 {
			let x = withUnsafeBytes(of: a6) { b in b.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
			return Self.code(Self.find(v6, x, \.start, \.end)?.cc)
		}
		return nil
	}

	/// 🇰🇷 (모르면 빈 글자)
	func flag(_ ip: String) -> String {
		guard let cc = country(ip) else { return "" }
		return String(String.UnicodeScalarView(cc.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }))
	}

	/// "대한민국"
	func countryName(_ ip: String) -> String? {
		country(ip).flatMap { Locale.current.localizedString(forRegionCode: $0) ?? $0 }
	}

	nonisolated private static func find<T, N: Comparable>(_ a: [T], _ x: N, _ s: KeyPath<T, N>, _ e: KeyPath<T, N>) -> T? {
		var lo = 0, hi = a.count - 1, hit: T?
		while lo <= hi {
			let mid = (lo + hi) / 2
			if a[mid][keyPath: s] <= x { hit = a[mid]; lo = mid + 1 } else { hi = mid - 1 }
		}
		guard let hit, hit[keyPath: e] >= x else { return nil }
		return hit
	}

	nonisolated private static func code(_ cc: UInt16?) -> String? {
		guard let cc else { return nil }
		return String(bytes: [UInt8(cc >> 8), UInt8(cc & 0xFF)], encoding: .ascii)
	}

	// MARK: 받기 · 만들기

	/// 다섯 곳을 따로 받아(곳마다 세 번까지) 받은 것만으로 표를 만든다. (표, 못 받은 곳 수, 오류)
	nonisolated private static func build() async -> (([V4], [V6])?, Int, String?) {
		let results = await withTaskGroup(of: (Data?, String?).self) { g in
			for s in sources {
				g.addTask {
					var last: String?
					for attempt in 0..<3 {
						if attempt > 0 { try? await Task.sleep(for: .seconds(5 * attempt)) }
						do {
							var req = URLRequest(url: URL(string: s)!)
							req.timeoutInterval = 120
							let (d, r) = try await URLSession.shared.data(for: req)
							guard (r as? HTTPURLResponse)?.statusCode == 200, d.count > 100_000 else { throw URLError(.badServerResponse) }
							return (d, nil)
						} catch { last = "\(URL(string: s)?.host ?? s): \(error.localizedDescription)" }
					}
					return (nil, last)
				}
			}
			var all: [(Data?, String?)] = []
			for await r in g { all.append(r) }
			return all
		}
		let got = results.compactMap(\.0)
		let failed = results.count - got.count
		let error = results.compactMap(\.1).first
		guard !got.isEmpty else { return (nil, failed, error) }
		var v4: [V4] = [], v6: [V6] = []
		for d in got { parse(d, &v4, &v6) }
		v4.sort { $0.start < $1.start }
		v6.sort { $0.start < $1.start }
		save(v4, v6, complete: failed == 0)
		return ((v4, v6), failed, error)
	}

	/// 한 줄: registry|cc|type|start|value|date|status[|id]
	nonisolated private static func parse(_ data: Data, _ v4: inout [V4], _ v6: inout [V6]) {
		let text = String(decoding: data, as: UTF8.self)
		for line in text.split(separator: "\n") {
			guard !line.hasPrefix("#") else { continue }
			let f = line.split(separator: "|", omittingEmptySubsequences: false)
			guard f.count >= 7, f[1].count == 2, f[1] != "ZZ", f[6] == "allocated" || f[6] == "assigned" else { continue }
			let b = Array(f[1].utf8)
			let cc = UInt16(b[0]) << 8 | UInt16(b[1])
			guard let value = UInt64(f[4]) else { continue }
			if f[2] == "ipv4" {
				var a = in_addr()
				guard inet_pton(AF_INET, String(f[3]), &a) == 1, value > 0 else { continue }
				let s = UInt32(bigEndian: a.s_addr)
				let e = UInt64(s) + value - 1
				v4.append(V4(start: s, end: UInt32(min(e, UInt64(UInt32.max))), cc: cc))
			} else if f[2] == "ipv6" {
				var a = in6_addr()
				guard inet_pton(AF_INET6, String(f[3]), &a) == 1 else { continue }
				let s = withUnsafeBytes(of: a) { b in b.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
				let e = value >= 64 ? s : s | (UInt64.max >> value)
				v6.append(V6(start: s, end: e, cc: cc))
			}
		}
	}

	// 저장 형식: "IGG1" · 만든 시각(Double) · v4 개수 · v6 개수(UInt32) · v4 (4+4+2) · v6 (8+8+2), 리틀 엔디언
	/// complete 가 아니면(일부만 받음) 만든 시각을 0 으로 적어 다음에 켤 때 다시 받게 한다
	nonisolated private static func save(_ v4: [V4], _ v6: [V6], complete: Bool) {
		var d = Data("IGG1".utf8)
		func put<T: FixedWidthInteger>(_ x: T) { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }
		withUnsafeBytes(of: (complete ? Date().timeIntervalSince1970 : 0).bitPattern.littleEndian) { d.append(contentsOf: $0) }
		put(UInt32(v4.count)); put(UInt32(v6.count))
		for r in v4 { put(r.start); put(r.end); put(r.cc) }
		for r in v6 { put(r.start); put(r.end); put(r.cc) }
		try? d.write(to: cacheURL, options: .atomic)
	}

	nonisolated private static func load() -> ([V4], [V6], Date)? {
		guard let d = try? Data(contentsOf: cacheURL), d.count >= 20, d.prefix(4) == Data("IGG1".utf8) else { return nil }
		var i = 4
		func get<T: FixedWidthInteger>(_: T.Type) -> T {
			var v: T = 0
			_ = withUnsafeMutableBytes(of: &v) { d.copyBytes(to: $0, from: i..<(i + MemoryLayout<T>.size)) }
			i += MemoryLayout<T>.size
			return T(littleEndian: v)
		}
		let date = Date(timeIntervalSince1970: Double(bitPattern: get(UInt64.self)))
		let n4 = Int(get(UInt32.self)), n6 = Int(get(UInt32.self))
		guard d.count == 20 + n4 * 10 + n6 * 18 else { return nil }
		var v4 = [V4](), v6 = [V6]()
		v4.reserveCapacity(n4); v6.reserveCapacity(n6)
		for _ in 0..<n4 { v4.append(V4(start: get(UInt32.self), end: get(UInt32.self), cc: get(UInt16.self))) }
		for _ in 0..<n6 { v6.append(V6(start: get(UInt64.self), end: get(UInt64.self), cc: get(UInt16.self))) }
		return (v4, v6, date)
	}
}
