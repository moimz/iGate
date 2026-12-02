import AppKit
import ServiceManagement
import SwiftUI

/// 설정 창 = iGate 의 메인 창. Settings 장면의 TabView 라 탭이 창 위 툴바 탭(아이콘 + 이름)이 된다.
struct SettingsView: View {
	@AppStorage("settingsTab") private var tab = "general"

	var body: some View {
		TabView(selection: $tab) {
			GeneralPage()
				.tabItem { Label("일반", systemImage: "gearshape") }
				.tag("general")
			AllowListPage()
				.tabItem { Label("허용 목록", systemImage: "checkmark.shield") }
				.tag("allow")
			BlockLogPage()
				.tabItem { Label("차단 기록", systemImage: "list.bullet.rectangle") }
				.tag("blocked")
		}
		.frame(width: 740, height: 460)
		.background(SettingsWindowStyler())
	}
}

/// 탭줄 뒤 띠와 그 아래 구분선이 늘 보이게 (Ai.md 11번 "설정 창 공통", iSQL 것 그대로).
/// 맥 26 SwiftUI 설정 창은 내용이 탭줄 밑까지 깔려(fullSizeContentView) 마우스를 올리거나 창이 비활성일 때만 띠가 보였다
struct SettingsWindowStyler: NSViewRepresentable {
	final class Probe: NSView {
		override func viewDidMoveToWindow() {
			super.viewDidMoveToWindow()
			guard let w = window else { return }
			DispatchQueue.main.async {
				w.styleMask.remove(.fullSizeContentView)
				w.titlebarAppearsTransparent = false
				w.titlebarSeparatorStyle = .line
				w.toolbarStyle = .preference
			}
		}
	}
	func makeNSView(context: Context) -> Probe { Probe() }
	func updateNSView(_ v: Probe, context: Context) {}
}

/// 메뉴 막대에서 설정 창의 특정 화면을 열 때
@MainActor
enum SettingsRequest {
	/// 허용 목록 탭을 열고 그 주소로 "추가" 시트를 띄운다 (최근 막은 IP 를 눌렀을 때)
	static func addAllow(address: String) {
		UserDefaults.standard.set("allow", forKey: "settingsTab")
		GateModel.shared.pendingAllowAddress = address
		AppDelegate.openSettings()
	}
}

// MARK: - 일반

struct GeneralPage: View {
	@Environment(GateModel.self) private var model
	@State private var loginOn = LoginItem.isOn
	@State private var loginError: String?

	var body: some View {
		@Bindable var model = model
		Form {
			Section {
				Toggle("로그인 시 실행", isOn: $loginOn)
					.onChange(of: loginOn) { _, on in
						do { try LoginItem.set(on); loginError = nil } catch {
							loginError = error.localizedDescription
							loginOn = LoginItem.isOn
						}
					}
				if let loginError { Text(loginError).foregroundStyle(.red) }
				Toggle("앱 실행 시 자동으로 차단", isOn: $model.autoBlock)
				Toggle("차단", isOn: $model.enabled)
				LabeledContent("상태") {
					HStack(spacing: 6) {
						Circle().fill(stateColor).frame(width: 8, height: 8)
						Text(StatusMenu.stateText(model.state)).foregroundStyle(.secondary)
					}
				}
				LabeledContent("공인 IP") {
					Text(model.externalIP ?? "확인 중…").foregroundStyle(.secondary).textSelection(.enabled)
				}
			} header: { Text("방화벽") } footer: {
				Text("허용 목록에 등록되지 않은 IP 에서 이 Mac 으로 접속하는 모든 연결을 차단합니다.")
			}

			Section {
				LabeledContent("관리자 에이전트") {
					HStack {
						// 켜짐 초록 · 꺼짐 빨강 (사용자 2026-11-29)
						Circle().fill(model.registration == .enabled ? Color.green : Color.red).frame(width: 8, height: 8)
						Text(helperText).foregroundStyle(.secondary).lineLimit(1).fixedSize()
						switch model.registration {
						case .enabled:
							Button("제거") { model.helperError = HelperClient.shared.uninstall(); refresh() }
						case .requiresApproval:
							EmptyView()   // 등록은 됐고 허용만 남음 → 옆 "시스템 설정…" 으로
						default:
							// 등록하고, 허용이 필요하면 시스템 설정을 바로 연다
							Button("설치…") { model.helperError = HelperClient.shared.install(); refresh() }
						}
						// 로그인 항목 및 확장 화면: 허용 · 끄기를 직접 할 때
						Button("시스템 설정…") { SMAppService.openSystemSettingsLoginItems() }
					}
					.frame(maxWidth: .infinity, alignment: .trailing)
				}
				if let e = model.helperError ?? model.helper?.lastError { Text(e).foregroundStyle(.red) }
				LabeledContent("iCloud") {
					let c = CloudSync.shared
					HStack(spacing: 6) {
						Circle().fill(c.lastError == nil && c.lastSync != nil ? Color.green : (c.lastSync == nil && c.lastError == nil ? Color.gray : Color.red)).frame(width: 8, height: 8)
						Text(c.lastError ?? c.lastSync.map { "동기화됨 · \($0.formatted(date: .omitted, time: .shortened))" } ?? "연결 중…")
							.foregroundStyle(.secondary).lineLimit(1).fixedSize()
					}
				}
			} header: { Text("에이전트") } footer: {
				Text("Mac 의 기본 방화벽 설정을 제어하기 위해서 관리자 권한을 가진 에이전트가 필요합니다.\n설치 버튼을 눌러 관리자 에이전트를 설치하고, 처음 한 번 시스템 설정 › 일반 › 로그인 항목 및 확장 에서 iGate 를 허용하면 설치가 완료됩니다.")
			}

			UpdateSection()
		}
		.formStyle(.grouped)
		.onAppear(perform: refresh)
		// 시스템 설정에서 허용하고 돌아올 때
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
	}

	private func refresh() { Task { await model.refresh(); StatusMenu.shared.refreshIcon() } }

	private var helperText: String {
		switch model.registration {
		// 시스템 설정 › 로그인 항목 및 확장 에서 허용됐는지만 (사용자 2026-11-29)
		case .enabled: return "켜짐"
		default: return "꺼짐"
		}
	}

	private var stateColor: Color {
		switch model.state {
		case .on: .green
		case .off: .gray
		case .paused: .orange
		case .needsHelper, .error: .red
		}
	}
}

// MARK: - 허용 목록

struct AllowListPage: View {
	@Environment(GateModel.self) private var model
	@State private var selection = Set<AllowEntry.ID>()
	@State private var adding: String?

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			Table(model.allow, selection: $selection) {
				TableColumn("이름") { e in Text(e.name).foregroundStyle(e.isExpired ? .secondary : .primary) }
				TableColumn("주소") { e in IPLabel(address: e.address) }
				TableColumn("만료") { e in Text(expiry(e)).foregroundStyle(e.isExpired ? .red : .secondary) }
					.width(min: 90, ideal: 120)
				TableColumn("추가한 기기") { e in Text(e.addedBy).foregroundStyle(.secondary) }
			}
			.overlay {
				if model.allow.isEmpty {
					Text("허용한 주소가 없습니다.\n외부에서 접속할 IP 를 + 로 추가하세요.").multilineTextAlignment(.center).foregroundStyle(.secondary)
				}
			}
			HStack(spacing: 0) {
				Button { adding = "" } label: { Image(systemName: "plus").frame(width: 22, height: 18) }
				Button { model.remove(selection); selection = [] } label: { Image(systemName: "minus").frame(width: 22, height: 18) }
					.disabled(selection.isEmpty)
				Spacer()
			}
			.buttonStyle(.borderless)
			.padding(6)
			Divider()
			VStack(alignment: .leading, spacing: 4) {
				Text("항상 허용하는 IP 대역").font(.callout.weight(.semibold))
				ForEach(GateModel.alwaysAllow + [("이 Mac 의 네트워크", LocalNetworks.current().joined(separator: ", "))], id: \.0) { name, addr in
					HStack {
						Text(name).frame(width: 150, alignment: .leading)
						Text(addr.isEmpty ? "없음" : addr).foregroundStyle(.secondary).monospacedDigit()
					}
					.font(.callout)   // 한 단계 작게 (사용자 2026-11-29)
				}
			}
			.padding(12)
		}
		.sheet(item: Binding(get: { adding.map(PendingAddress.init) }, set: { adding = $0?.address })) { p in
			AddAllowSheet(address: p.address) { name, addr, hours in model.add(name: name, address: addr, hours: hours) }
		}
		.onAppear(perform: takePending)
		.onChange(of: model.pendingAllowAddress) { _, _ in takePending() }
	}

	private func takePending() {
		if let a = model.pendingAllowAddress {
			model.pendingAllowAddress = nil
			adding = a
		}
	}

	private func expiry(_ e: AllowEntry) -> String {
		guard let d = e.expires else { return "무기한" }
		if e.isExpired { return "지남" }
		return d.formatted(.relative(presentation: .named))
	}
}

/// 🇰🇷 1.2.3.4 — 국기는 RIR 등록 나라(GeoIP), 마우스를 올리면 나라 이름
struct IPLabel: View {
	let address: String
	var body: some View {
		let ip = String(address.split(separator: "/").first ?? "")
		let geo = GeoIP.shared
		HStack(spacing: 6) {
			Text(geo.flag(ip).isEmpty ? "　" : geo.flag(ip)).frame(width: 20)
			Text(address).monospacedDigit()
		}
		.help(geo.countryName(ip) ?? "")
	}
}

private struct PendingAddress: Identifiable { var address: String; var id: String { address } }

struct AddAllowSheet: View {
	@Environment(\.dismiss) private var dismiss
	@State var address: String
	@State private var name = ""
	@State private var hours: Int = 24
	let onAdd: (String, String, Int?) -> Void

	var body: some View {
		let addr = address.trimmingCharacters(in: .whitespaces)
		let valid = AddressCheck.isValid(addr)
		Form {
			TextField("이름", text: $name, prompt: Text("예: 출장 호텔"))
			TextField("주소", text: $address, prompt: Text("1.2.3.4 또는 1.2.3.0/24"))
			if !addr.isEmpty && !valid { Text("IP 주소 또는 대역(/숫자)이 아닙니다").foregroundStyle(.red) }
			Picker("만료", selection: $hours) {
				Text("1시간").tag(1)
				Text("24시간").tag(24)
				Text("7일").tag(24 * 7)
				Text("무기한").tag(0)
			}
		}
		.formStyle(.grouped)
		.frame(width: 380)
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
			ToolbarItem(placement: .confirmationAction) {
				Button("추가") {
					onAdd(name.isEmpty ? addr : name, addr, hours == 0 ? nil : hours)
					dismiss()
				}
				.disabled(!valid)
			}
		}
	}
}

// MARK: - 차단 기록

struct BlockLogPage: View {
	@Environment(GateModel.self) private var model

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			HStack {
				Text(summary).foregroundStyle(.secondary)
				Spacer()
				// 기록은 계속 쌓인다 → 지우기: 모두 · 하루치만 남기기 · 한 달치만 남기기 (사용자 2026-11-29)
				Menu("기록 삭제…") {
					Button("전체 삭제") { clear(nil) }
					Button("하루 지난 기록 삭제") { clear(Date().addingTimeInterval(-24 * 3600)) }
					Button("한 달 지난 기록 삭제") { clear(Calendar.current.date(byAdding: .month, value: -1, to: Date())) }
				}
				.fixedSize()
				.disabled(model.blocked.isEmpty)
			}
			.padding(12)
			Table(model.blocked.sorted { $0.last > $1.last }) {
				TableColumn("IP") { b in IPLabel(address: b.address) }
					.width(min: 130, ideal: 150)
				TableColumn("최초 접속") { b in Text(shortDate(b.first)).foregroundStyle(.secondary).monospacedDigit() }
					.width(min: 100, ideal: 115)
				TableColumn("최근 접속") { b in Text(shortDate(b.last)).foregroundStyle(.secondary).monospacedDigit() }
					.width(min: 100, ideal: 115)
				TableColumn("포트") { b in Text(b.portText).monospacedDigit().lineLimit(1) }
					.width(min: 60, ideal: 110)
				TableColumn("오늘") { b in Text(b.today == 0 ? "" : b.today.formatted()).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing) }
					.width(min: 36, ideal: 48, max: 60)
				TableColumn("전체") { b in Text(b.count.formatted()).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing) }
					.width(min: 44, ideal: 64, max: 80)
			}
			.contextMenu(forSelectionType: BlockedSource.ID.self) { ids in
				if let ip = ids.first {
					Button("허용 목록에 추가…") { SettingsRequest.addAllow(address: ip) }
				}
			}
			.overlay {
				if model.blocked.isEmpty {
					Text(model.helperInstalled ? "아직 차단한 연결이 없습니다." : "관리자 에이전트를 설치하면 차단한 연결이 IP 별로 여기에 기록됩니다.")
						.foregroundStyle(.secondary)
				}
			}
		}
	}

	private func clear(_ before: Date?) {
		Task {
			await HelperClient.shared.clearBlocked(before: before)
			await model.refresh()
		}
	}

	/// "11월 29일 07:16" (연도는 올해가 아닐 때만)
	/// "11월 29일 16:05" (올해가 아니면 앞에 연도). 늘 24시간제 — 전엔 맥이 12시간제면 오전/오후를 빼서 16:05 가 04:05 로 보였다 (1.0.3)
	private func shortDate(_ d: Date) -> String {
		let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
		let f = DateFormatter()
		f.locale = Locale(identifier: "ko_KR")
		f.dateFormat = sameYear ? "M월 d일 HH:mm" : "yyyy년 M월 d일 HH:mm"
		return f.string(from: d)
	}

	private var summary: String {
		let total = model.blocked.reduce(0) { $0 + $1.count }
		return "오늘 \(model.blockedToday.formatted())회 · 전체 \(total.formatted())회 · IP \(model.blocked.count.formatted())개"
	}
}
