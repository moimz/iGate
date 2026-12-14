import SwiftUI

/// iGate 아이폰: 맥마다 탭 하나(차단 상태 보기 · 원격으로 끄기 · 켜기 · 일시정지) + 설정 탭(동기화 · 허용 목록 관리).
/// 기본 탭바 (밀어 넘기는 화면 + 직접 그린 탭바는 어색해 되돌림, 사용자 2026-11-29).
/// 맥이 30초마다 명령을 받아 적용하고 상태에 "처리한 명령 시각" 을 적으면 여기서 "반영됨" 을 보인다. Ai/iGate.md "3단계".
@main
struct IGateIOSApp: App {
	@UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

	var body: some Scene {
		WindowGroup {
			ContentView()
		}
		// 앱을 안 열어도 가끔 받아 둔다: iOS 가 정하는 때(보통 한 시간 넘게 간격) 깨워 준다
		.backgroundTask(.appRefresh(Cloud.refreshTaskID)) {
			await Cloud.shared.refresh()
			await Cloud.scheduleAppRefresh()
		}
	}
}

/// 앱을 안 열어도 갱신 (2026-12-14, 사용자 요청)
/// - iCloud 영역이 바뀌면(맥이 30초마다 상태를 씀) iCloud 가 조용한 알림(소리 · 배너 없음)을 보내고, 받으면 바뀐 것만 받아 둔다.
///   조용한 알림은 iOS 가 배터리를 보며 몇 번만 깨운다(대략 한 시간에 몇 번). 앱을 위로 밀어 끄면 다시 열 때까지 안 깨운다.
/// - 백그라운드 앱 새로 고침으로도 가끔 받는다.
final class AppDelegate: NSObject, UIApplicationDelegate {
	func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
		application.registerForRemoteNotifications()
		Task { @MainActor in
			await Cloud.shared.subscribe()
			await Cloud.scheduleAppRefresh()
		}
		return true
	}

	func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
		await Cloud.shared.refresh()
		return .newData
	}
}

struct ContentView: View {
	@State private var cloud = Cloud.shared
	@State private var selection = ContentView.settingsTab
	@Environment(\.scenePhase) private var phase
	static let settingsTab = "_settings"

	var body: some View {
		Group {
			if cloud.loading && cloud.macs.isEmpty {
				ProgressView("불러오는 중…")
			} else if cloud.macs.isEmpty {
				// 맥이 없으면 탭바 없이 설정만
				SettingsPage()
			} else {
				pager
			}
		}
		.onChange(of: cloud.macs.map(\.id), initial: true) { _, ids in
			// 보던 맥이 사라졌으면(또는 처음) 첫 탭으로
			if selection != Self.settingsTab && !ids.contains(selection) || selection == Self.settingsTab && !ids.isEmpty && !shownOnce {
				selection = ids.first ?? Self.settingsTab
			}
			if !ids.isEmpty { shownOnce = true }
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

	/// 처음 맥 목록이 생겼을 때 한 번만 첫 맥 탭으로 (그 뒤 설정 탭을 보고 있으면 그대로)
	@State private var shownOnce = false

	private var pager: some View {
		TabView(selection: $selection) {
			ForEach(cloud.macs) { mac in
				Tab(mac.name, systemImage: MacPage.symbol(mac), value: mac.id) { MacPage(mac: mac) }
			}
			Tab("설정", systemImage: "gearshape", value: Self.settingsTab) { SettingsPage() }
		}
	}
}

// MARK: - 맥 탭

struct MacPage: View {
	let mac: MacItem
	@State private var cloud = Cloud.shared
	/// 목록을 위로 민 거리. 큰 제목(아이콘 + 이름 + 알약)은 밀수록 흐려지고, 다 흐려지면 제목바에 "● 이름" (사용자 2026-11-29)
	@State private var scrolled: CGFloat = 0
	private static let fadeDistance: CGFloat = 44
	private var headerOpacity: Double { Double(max(0, min(1, 1 - scrolled / Self.fadeDistance))) }

	/// 맥이 보낸 기종 이름으로 고른다. 아직 안 보내는 맥(1.0.1 까지)은 노트북 (사용자 2026-11-29)
	static func symbol(_ mac: MacItem) -> String {
		let m = mac.model.lowercased()
		if m.contains("mac mini") { return "macmini" }
		if m.contains("mac studio") { return "macstudio" }
		if m.contains("mac pro") { return "macpro.gen3" }
		if m.contains("imac") { return "desktopcomputer" }
		return "laptopcomputer"
	}

	var body: some View {
		NavigationStack {
			List {
				Section {
					// 상태는 제목 줄 알약에 있어 첫 줄 "● 차단 중" 은 뺐다 (사용자 2026-11-29)
					if mac.state == "paused", let until = pausedUntilText {
						LabeledContent("일시정지", value: until)
					}
					if mac.state == "on" {
						LabeledContent("오늘 차단", value: "\(mac.blockedToday.formatted())개")
					}
					if !mac.publicIP.isEmpty {
						LabeledContent("공인 IP") { Text(mac.publicIP).monospacedDigit().textSelection(.enabled) }
					}
					LabeledContent("마지막 보고", value: mac.reportedAt.formatted(.relative(presentation: .named)))
				} header: {
					// 큰 제목: navigationTitle 은 글자만 받아서 아이콘을 못 넣으므로 첫 섹션 머리말로 직접
					HStack(spacing: 10) {
						Image(systemName: Self.symbol(mac)).font(.system(size: 28, weight: .medium))
						Text(mac.name).font(.largeTitle.bold()).lineLimit(1).minimumScaleFactor(0.6)
						Spacer(minLength: 8)
						// 상태 알약 (사용자 2026-11-29: "[아이콘] Mac [빈 공간] 초록 알약 안 차단 중")
						// 보낸 명령을 맥이 아직 반영 안 했으면 알약 대신 로딩 표시 (명령 줄은 안 둠, 사용자)
						if pending {
							ProgressView().padding(.trailing, 12)
						} else {
							Text(shortState)
								.font(.subheadline.weight(.semibold))
								.foregroundStyle(.white)
								.padding(.horizontal, 12).padding(.vertical, 5)
								.background(color, in: .capsule)
								.fixedSize()
						}
					}
					.foregroundStyle(Color(uiColor: .label))
					.textCase(nil)
					.padding(.leading, -24)
					.padding(.trailing, -20)
					.padding(.bottom, 8)
					.opacity(headerOpacity)
				} footer: {
					if stale { Text("6분 넘게 보고가 없습니다. 맥이 잠자고 있거나 iGate 가 꺼져 있을 수 있습니다.") }
				}

				Section("최근 차단") {
					if mac.recent.isEmpty {
						Text("최근 차단된 기록이 없습니다.").foregroundStyle(.secondary)
					}
					ForEach(mac.recent) { RecentRow(item: $0) }
				}

				if let e = cloud.lastError {
					Section { Text(e).foregroundStyle(.red) }
				}
			}
			.navigationTitle(mac.name)
			.navigationBarTitleDisplayMode(.inline)
			.onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in scrolled = y }
			.toolbar {
				ToolbarItem(placement: .principal) {
					HStack(spacing: 6) {
						if pending {
							ProgressView().controlSize(.mini)
						} else {
							Circle().fill(color).frame(width: 9, height: 9)
						}
						Text(mac.name).font(.headline)
					}
					// 제목바 가운데 제목 자리(작은 제목은 글자 말고 뷰도 됨)에 넣어 두고, 큰 제목이 다 흐려지면 보인다
					.opacity(scrolled >= Self.fadeDistance ? 1 : 0)
					.animation(.easeInOut(duration: 0.15), value: scrolled >= Self.fadeDistance)
				}
				// 원격 제어는 제목바 오른쪽 버튼 하나의 메뉴로 (사용자 2026-11-29)
				ToolbarItem(placement: .topBarTrailing) {
					Menu {
						if mac.state == "on" {
							Section {
								Button("30분 일시정지", systemImage: "pause.circle") { send("pause", 30) }
								Button("1시간 일시정지", systemImage: "pause.circle") { send("pause", 60) }
								Button("무기한 일시정지", systemImage: "pause.circle") { send("pause", 0) }
							}
							Section {
								Button("차단 해제", systemImage: "shield.slash", role: .destructive) { send("off") }
							}
						} else {
							Button("차단 시작", systemImage: "shield.lefthalf.filled") { send("on") }
						}
					} label: {
						Image(systemName: "switch.2")
					}
				}
			}
			.refreshable { await cloud.refresh() }
		}
	}

	/// 보낸 명령을 맥이 아직 반영 안 함
	private var pending: Bool { cloud.sent[mac.id] != nil && !cloud.handled(mac) }

	private func send(_ action: String, _ minutes: Int = 0) {
		Task { await cloud.send(action, minutes: minutes, to: mac) }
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

	/// 제목바 오른쪽에 짧게
	private var shortState: String {
		switch mac.state {
		case "on": return "차단 중"
		case "off": return "꺼짐"
		case "paused": return "일시정지"
		case "needsHelper": return "에이전트 필요"
		default: return "오류"
		}
	}

	/// 일시정지 끝 시각 ("무기한" 이면 그 말)
	private var pausedUntilText: String? {
		guard let u = mac.pausedUntil else { return nil }
		if u > Date.distantFuture.addingTimeInterval(-1) { return "무기한" }
		return u.formatted(date: .omitted, time: .shortened) + " 까지"
	}

}

// MARK: - 최근 차단 한 줄

struct RecentRow: View {
	let item: RecentBlock
	var body: some View {
		VStack(alignment: .leading, spacing: 2) {
			HStack {
				Text(item.flag.isEmpty ? "🏳️" : item.flag)
				Text(item.a).monospacedDigit().textSelection(.enabled)
				Spacer()
				Text("오늘 \(item.today.formatted())회").monospacedDigit().foregroundStyle(.secondary)
			}
			Text(detail).font(.footnote).foregroundStyle(.secondary)
		}
	}
	private var detail: String {
		var ports = (item.p ?? []).map(String.init)
		ports += (item.u ?? []).map { "UDP \($0)" }
		var parts = ["전체 \(item.n.formatted())회"]
		if !ports.isEmpty { parts.append(ports.joined(separator: ", ")) }
		parts.append(item.last.formatted(.relative(presentation: .named)))
		return parts.joined(separator: " · ")
	}
}

// MARK: - 설정 탭

struct SettingsPage: View {
	@State private var cloud = Cloud.shared
	@State private var adding: AddRequest?
	@State private var findingIP = false

	var body: some View {
		NavigationStack {
			List {
				if cloud.macs.isEmpty && !cloud.loading {
					Section {
						Label("iGate 를 켠 Mac 이 없습니다. Mac 에서 iGate 를 먼저 켜 주세요.", systemImage: "desktopcomputer")
							.foregroundStyle(.secondary)
					}
				}

				Section {
					Button {
						Task { await cloud.refresh() }
					} label: {
						HStack {
							Label("지금 동기화", systemImage: "arrow.triangle.2.circlepath")
							Spacer()
							if cloud.refreshing { ProgressView() }
						}
					}
					.disabled(cloud.refreshing)
					if let e = cloud.lastError { Text(e).font(.footnote).foregroundStyle(.red) }
				} header: { Text("기기 동기화") } footer: {
					if let t = cloud.lastRefresh {
						Text("마지막 동기화 \(t.formatted(.relative(presentation: .named)))")
					}
				}

				// 허용 목록 + 넣기 버튼을 한 그룹으로: 목록 먼저, 그 아래 버튼 (사용자 2026-11-29)
				Section("허용 IP") {
					ForEach(cloud.allow) { item in
						// 눌러서 수정 (이름 · 주소 · 만료, 사용자 2026-11-29)
						Button { adding = AddRequest(editing: item) } label: { AllowRow(item: item) }
							.tint(.primary)
							.swipeActions {
								Button("삭제", role: .destructive) { Task { await cloud.delete([item]) } }
							}
							.contextMenu {
								Button("수정", systemImage: "pencil") { adding = AddRequest(editing: item) }
								Button("삭제", systemImage: "trash", role: .destructive) {
									Task { await cloud.delete([item]) }
								}
							}
					}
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
					Button { adding = AddRequest(address: "", name: "") } label: { Label("주소 직접 입력", systemImage: "plus") }
				}
			}
			.navigationTitle("설정")
			.refreshable { await cloud.refresh() }
			.sheet(item: $adding) { req in
				AddSheet(request: req) { name, addr, hours in
					if let item = req.editing {
						Task { await cloud.update(item, name: name, address: addr, hours: hours) }
					} else {
						Task { await cloud.add(name: name, address: addr, hours: hours == 0 ? nil : hours) }
					}
				}
			}
		}
	}
}

// MARK: - 허용 목록 한 줄

struct AllowRow: View {
	let item: AllowItem
	/// 한 줄: IP [이름 회색 라벨] … 만료 (넣기 버튼과 같은 높이, 넣은 기기는 안 보임 — 사용자 2026-11-29)
	var body: some View {
		HStack(spacing: 8) {
			Text(item.address).monospacedDigit().lineLimit(1)
				.foregroundStyle(item.isExpired ? .secondary : .primary)
			Text(item.name)
				.font(.caption.weight(.medium)).lineLimit(1)
				.foregroundStyle(.secondary)
				.padding(.horizontal, 7).padding(.vertical, 2)
				.background(.quaternary, in: .capsule)
			Spacer(minLength: 4)
			if let expiry {
				Text(expiry).font(.footnote).foregroundStyle(item.isExpired ? .red : .secondary).lineLimit(1)
			}
		}
	}
	/// 계속이면 안 보임
	private var expiry: String? {
		guard let d = item.expires else { return nil }
		return item.isExpired ? "지남" : d.formatted(.relative(presentation: .named))
	}
}

// MARK: - 넣기

struct AddRequest: Identifiable {
	var address: String
	var name: String
	/// 고칠 항목 (nil 이면 새로 넣기)
	var editing: AllowItem?
	var id: String { (editing?.id.uuidString ?? "") + address + name }
	init(address: String, name: String) { self.address = address; self.name = name }
	init(editing item: AllowItem) { address = item.address; name = item.name; editing = item }
}

struct AddSheet: View {
	let request: AddRequest
	/// 이름, 주소, 만료 시간(시간 수, 0 = 계속, -1 = 그대로 — 고칠 때만)
	let onAdd: (String, String, Int) -> Void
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
					if let item = request.editing {
						Text(keepLabel(item)).tag(-1)
					}
					Text("1시간").tag(1)
					Text("24시간").tag(24)
					Text("7일").tag(24 * 7)
					Text("무기한").tag(0)
				}
			}
			.navigationTitle(request.editing == nil ? "허용 IP 추가" : "허용 IP 수정")
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
				ToolbarItem(placement: .confirmationAction) {
					Button(request.editing == nil ? "추가" : "저장") {
						onAdd(name, addr, hours)
						dismiss()
					}
					.disabled(!Self.isValid(addr))
				}
			}
		}
		.onAppear {
			name = request.name; address = request.address
			if request.editing != nil { hours = -1 }
		}
	}

	/// 고칠 때 만료 "그대로" 칸: 지금 만료를 같이 보인다
	private func keepLabel(_ item: AllowItem) -> String {
		guard let d = item.expires else { return "그대로 (무기한)" }
		return item.isExpired ? "그대로 (지남)" : "그대로 (\(d.formatted(.relative(presentation: .named))))"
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
