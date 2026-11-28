import SwiftUI

/// iGate 아이폰 · 아이패드: 맥마다 차단 상태 보기 · 원격으로 끄기 · 켜기 · 일시정지, 허용 목록(모든 맥이 같이 쓰는 하나) 관리.
/// 맥이 30초마다 명령을 받아 적용하고 상태에 "처리한 명령 시각" 을 적으면 여기서 "반영됨" 을 보인다. Ai/iGate.md "3단계".
@main
struct IGateIOSApp: App {
	var body: some Scene {
		WindowGroup {
			ContentView()
		}
	}
}

struct ContentView: View {
	@State private var cloud = Cloud.shared
	@State private var adding: AddRequest?
	@State private var findingIP = false
	@Environment(\.scenePhase) private var phase

	var body: some View {
		NavigationStack {
			List {
				if let e = cloud.lastError {
					Section { Text(e).foregroundStyle(.red) }
				}
				Section {
					if cloud.macs.isEmpty {
						Text(cloud.lastRefresh == nil ? "불러오는 중…" : "iGate 를 켠 맥이 없습니다.").foregroundStyle(.secondary)
					}
					ForEach(cloud.macs) { MacRow(mac: $0) }
				} header: { Text("Mac") } footer: {
					Text("맥은 30초 안에 명령을 받아 적용합니다. 차단을 끄면 허용 목록과 상관없이 누구나 접속할 수 있습니다.")
				}

				Section {
					Button {
						Task {
							findingIP = true
							let ip = await Cloud.myPublicIP()
							findingIP = false
							adding = AddRequest(address: ip ?? "", name: "\(UIDeviceName.current) · \(Date().formatted(date: .abbreviated, time: .omitted))")
						}
					} label: {
						HStack {
							Label("지금 내 IP 허용", systemImage: "location.fill")
							if findingIP { Spacer(); ProgressView() }
						}
					}
					Button { adding = AddRequest(address: "", name: "") } label: { Label("주소 직접 넣기", systemImage: "plus") }
				} footer: {
					Text("지금 내 IP 는 이 아이폰이 붙어 있는 망의 공인 IP 입니다. 다른 기기(노트북 등)로 접속할 거면 그 기기와 같은 와이파이에서 누르세요.")
				}

				Section("허용 목록") {
					if cloud.allow.isEmpty { Text("없음").foregroundStyle(.secondary) }
					ForEach(cloud.allow) { AllowRow(item: $0) }
						.onDelete { idx in
							let items = idx.map { cloud.allow[$0] }
							Task { await cloud.delete(items) }
						}
				}
			}
			.navigationTitle("iGate")
			.refreshable { await cloud.refresh() }
			.sheet(item: $adding) { req in
				AddSheet(request: req) { name, addr, hours in
					Task { await cloud.add(name: name, address: addr, hours: hours) }
				}
			}
		}
		.task(id: phase) {
			// 앞에 있을 때만: 보낸 명령을 기다리는 중이면 3초, 아니면 15초마다 다시 읽는다
			guard phase == .active else { return }
			while !Task.isCancelled {
				await cloud.refresh()
				let waiting = cloud.macs.contains { !cloud.handled($0) }
				try? await Task.sleep(for: .seconds(waiting ? 3 : 15))
			}
		}
	}
}

// MARK: - 맥 한 줄

struct MacRow: View {
	let mac: MacItem
	@State private var cloud = Cloud.shared

	var body: some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack {
				Circle().fill(color).frame(width: 10, height: 10)
				Text(mac.name).font(.headline)
				Spacer()
				Text(stateText).foregroundStyle(.secondary)
			}
			Text(detail).font(.footnote).foregroundStyle(.secondary)
			HStack {
				if mac.state == "on" {
					Button("끄기", role: .destructive) { send("off") }
					Menu("일시정지") {
						Button("30분") { send("pause", 30) }
						Button("1시간") { send("pause", 60) }
						Button("다시 켤 때까지") { send("pause", 0) }
					}
				} else {
					Button("차단 켜기") { send("on") }
				}
				Spacer()
				if let s = cloud.sent[mac.id] {
					if cloud.handled(mac) {
						Label("반영됨", systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
					} else {
						HStack(spacing: 4) {
							ProgressView().controlSize(.small)
							Text("\(name(s.action)) 보내는 중").font(.footnote).foregroundStyle(.secondary)
						}
					}
				}
			}
			.buttonStyle(.bordered)
		}
		.padding(.vertical, 4)
	}

	private func send(_ action: String, _ minutes: Int = 0) {
		Task { await cloud.send(action, minutes: minutes, to: mac) }
	}

	private func name(_ action: String) -> String {
		switch action { case "off": "끄기"; case "on": "켜기"; default: "일시정지" }
	}

	/// 맥은 적어도 5분마다 보고한다 → 6분 넘게 없으면 맥이 자거나 iGate 가 꺼졌을 수 있어 회색으로
	private var stale: Bool { Date().timeIntervalSince(mac.reportedAt) > 6 * 60 }

	private var color: Color {
		if stale { return .gray }
		switch mac.state {
		case "on": return .green
		case "paused": return .orange
		case "off": return .gray
		default: return .red
		}
	}

	private var stateText: String {
		switch mac.state {
		case "on": return "차단 중"
		case "off": return "꺼짐"
		case "paused":
			guard let u = mac.pausedUntil, u < Date.distantFuture.addingTimeInterval(-1) else { return "일시정지" }
			return "일시정지 · \(u.formatted(date: .omitted, time: .shortened)) 까지"
		case "needsHelper": return "에이전트 설치 필요"
		default: return "오류"
		}
	}

	private var detail: String {
		var parts: [String] = []
		if mac.state == "on" { parts.append("오늘 차단 \(mac.blockedToday.formatted())개") }
		if !mac.publicIP.isEmpty { parts.append(mac.publicIP) }
		parts.append("보고 " + mac.reportedAt.formatted(.relative(presentation: .named)))
		return parts.joined(separator: " · ")
	}
}

// MARK: - 허용 목록 한 줄

struct AllowRow: View {
	let item: AllowItem
	var body: some View {
		VStack(alignment: .leading, spacing: 2) {
			HStack {
				Text(item.name).foregroundStyle(item.isExpired ? .secondary : .primary)
				Spacer()
				Text(expiry).font(.footnote).foregroundStyle(item.isExpired ? .red : .secondary)
			}
			Text(item.address).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
			if !item.addedBy.isEmpty { Text(item.addedBy).font(.caption2).foregroundStyle(.tertiary) }
		}
	}
	private var expiry: String {
		guard let d = item.expires else { return "계속" }
		return item.isExpired ? "지남" : d.formatted(.relative(presentation: .named))
	}
}

// MARK: - 넣기

struct AddRequest: Identifiable {
	var address: String
	var name: String
	var id: String { address + name }
}

struct AddSheet: View {
	let request: AddRequest
	let onAdd: (String, String, Int?) -> Void
	@Environment(\.dismiss) private var dismiss
	@State private var name = ""
	@State private var address = ""
	@State private var hours = 24

	var body: some View {
		let addr = address.trimmingCharacters(in: .whitespaces)
		NavigationStack {
			Form {
				TextField("이름", text: $name, prompt: Text("예: 출장 호텔"))
				TextField("주소", text: $address, prompt: Text("1.2.3.4 또는 1.2.3.0/24"))
					.keyboardType(.numbersAndPunctuation)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
				if !addr.isEmpty && !Self.isValid(addr) { Text("IP 주소 또는 대역(/숫자)이 아닙니다").foregroundStyle(.red) }
				Picker("만료", selection: $hours) {
					Text("1시간").tag(1)
					Text("24시간").tag(24)
					Text("7일").tag(24 * 7)
					Text("계속").tag(0)
				}
			}
			.navigationTitle("허용 목록에 넣기")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
				ToolbarItem(placement: .confirmationAction) {
					Button("넣기") {
						onAdd(name, addr, hours == 0 ? nil : hours)
						dismiss()
					}
					.disabled(!Self.isValid(addr))
				}
			}
		}
		.onAppear { name = request.name; address = request.address }
	}

	/// IPv4 · IPv6 주소, 또는 "/숫자" 대역 (맥 AddressCheck 와 같게)
	static func isValid(_ s: String) -> Bool {
		let parts = s.split(separator: "/", omittingEmptySubsequences: false)
		guard parts.count <= 2, let ip = parts.first.map(String.init) else { return false }
		var v4 = in_addr(), v6 = in6_addr()
		let max: Int
		if inet_pton(AF_INET, ip, &v4) == 1 { max = 32 } else if inet_pton(AF_INET6, ip, &v6) == 1 { max = 128 } else { return false }
		if parts.count == 2 { guard let n = Int(parts[1]), (0...max).contains(n) else { return false } }
		return true
	}
}
