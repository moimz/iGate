import AppKit

/// 메뉴 막대 아이콘(SF 기호 `firewall`, 단색 템플릿)과 그 메뉴.
/// 메뉴는 열 때마다 새로 만든다(menuNeedsUpdate). 줄 왼쪽 색 점은 글 안 그림(NSTextAttachment) —
/// 맥 26 메뉴 막대 메뉴에서 NSMenuItem.image 가 안 그려져서 (Ai.md 12번, iNAS 와 같은 방법)
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
	static let shared = StatusMenu()
	private var item: NSStatusItem?
	private var timer: Timer?

	func install() {
		let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
		let menu = NSMenu()
		menu.autoenablesItems = false
		menu.delegate = self
		item.menu = menu
		self.item = item
		refreshIcon()
		// 15초마다 도우미 상태(막은 기록 · 되돌림)를 받고 아이콘을 맞춘다 (잠깐 끄기가 끝난 것도)
		timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
			MainActor.assumeIsolated { StatusMenu.shared.refreshAll() }
		}
		timer?.tolerance = 3
		refreshAll()
	}

	func refreshAll() {
		Task {
			await GateModel.shared.refresh()
			refreshIcon()
		}
	}

	/// 켜짐(막는 중)만 또렷하게, 나머지는 흐리게. 상태 이름은 툴팁으로
	func refreshIcon() {
		guard let button = item?.button else { return }
		button.image = Self.icon
		let state = GateModel.shared.state
		button.appearsDisabled = state != .on
		button.toolTip = "iGate — " + Self.stateText(state)
	}

	/// 17pt: 높이 20 으로 iNAS 아이콘(15pt, 20×20)과 맞춘다. 같은 15pt 로는 방패가 17×18 이라 작아 보였다(사용자 2026-11-29).
	/// 기호를 그대로 넘기지 않고 같은 크기 그림에 그려 넘긴다 — 기호 그림은 제 크기 밖으로 그려져 다른 모니터 메뉴 막대에서 잘린다(iNAS)
	private static let icon: NSImage? = {
		guard let base = NSImage(systemSymbolName: "firewall", accessibilityDescription: "iGate")?
			.withSymbolConfiguration(.init(pointSize: 17, weight: .regular)) else { return nil }
		let pad: CGFloat = 2
		let image = NSImage(size: NSSize(width: base.size.width + pad, height: base.size.height + pad), flipped: false) { _ in
			base.draw(in: NSRect(x: pad / 2, y: pad / 2, width: base.size.width, height: base.size.height))
			return true
		}
		image.isTemplate = true
		return image
	}()

	static func stateText(_ s: GateModel.State) -> String {
		switch s {
		case .on: return "차단 중"
		case .off: return "꺼짐"
		case .paused:
			guard let until = GateModel.shared.pausedUntil, until != .distantFuture else { return "일시정지" }
			return "일시정지 · \(until.formatted(date: .omitted, time: .shortened)) 까지"
		case .needsHelper: return "관리자 에이전트 설치 필요"
		case .error: return "규칙을 걸지 못함"
		}
	}

	static func stateColor(_ s: GateModel.State) -> NSColor {
		switch s {
		case .on: .systemGreen
		case .off: .systemGray
		case .paused: .systemOrange
		case .needsHelper, .error: .systemRed
		}
	}

	// MARK: 메뉴
	// 차단 줄 · 차단 일시정지 / 공인 IP / 최근 차단한 IP / 설정 · 종료 (사용자 2026-11-29)

	private weak var toggleRow: BlockToggleRow?
	private weak var pauseItem: NSMenuItem?

	func menuNeedsUpdate(_ menu: NSMenu) {
		let m = GateModel.shared
		refreshIcon()
		refreshAll()   // 다음에 열 때 최신이 되게
		menu.removeAllItems()

		// ✓ 차단 ……… ● 차단 중 (오늘 차단 100개). 눌러도 메뉴가 안 닫혀 켜지고 꺼지는 걸 바로 본다 → 직접 그린 줄(view)
		let row = BlockToggleRow()
		row.onToggle = { [weak self] in self?.toggleEnabled() }
		let rowItem = NSMenuItem()
		rowItem.view = row
		menu.addItem(rowItem)
		toggleRow = row
		let pause = NSMenuItem(title: "", action: nil, keyEquivalent: "")
		// 메뉴에 체크 칸이 생기게(모든 줄 글자가 체크 칸 오른쪽에서 시작) 빈 그림으로 상태를 단다 → 직접 그린 차단 줄과 글자 자리가 맞는다
		pause.state = .mixed
		pause.mixedStateImage = NSImage(size: NSSize(width: 10, height: 10))   // 10pt: 다른 줄 글자가 28pt 에서 시작 = 차단 줄과 같음 (1pt 면 18, 16pt 면 33)
		menu.addItem(pause)
		pauseItem = pause
		updateToggleRow()
		menu.addItem(.separator())

		let ip = NSMenuItem(title: "공인 IP: \(m.externalIP ?? "확인 중…")", action: #selector(copyIP), keyEquivalent: "")
		ip.target = self
		ip.toolTip = "눌러서 복사"
		ip.isEnabled = m.externalIP != nil
		menu.addItem(ip)
		menu.addItem(.separator())

		// 최근 차단한 IP: [국기] IP ……… 5회 (횟수 오른쪽 정렬)
		menu.addItem(NSMenuItem.sectionHeader(title: "최근 차단한 IP"))
		let recent = m.blocked.sorted { $0.last > $1.last }.prefix(5)
		if recent.isEmpty {
			menu.addItem(info(m.helperInstalled ? "없음" : "관리자 에이전트가 없어 아직 기록이 없습니다", dim: true))
		} else {
			for b in recent {
				let flag = GeoIP.shared.flag(b.address)
				let ip = b.address
				// 직접 그린 줄: 횟수를 메뉴 오른쪽 끝(차단 줄 상태 글과 같은 자리)에 붙인다. 탭 위치로는 메뉴 폭을 미리 몰라 안 맞았다
				let row = MenuLineView(left: "\(flag.isEmpty ? "" : flag + " ")\(ip)", right: "\(b.count.formatted())회") {
					SettingsRequest.addAllow(address: ip)
				}
				row.toolTip = "눌러서 허용 목록에 넣기"
				let it = NSMenuItem()
				it.view = row
				menu.addItem(it)
			}
		}
		menu.addItem(.separator())

		// 도움말 (Ai.md 10번 "도움말 메뉴": GitHub 페이지 · 문제 신고) — 메뉴 막대 앱이라 앱 메뉴 대신 여기
		let help = NSMenuItem(title: "도움말", action: nil, keyEquivalent: "")
		let helpMenu = NSMenu()
		helpMenu.addItem(action("iGate GitHub 페이지", #selector(openGitHub)))
		helpMenu.addItem(action("문제 신고…", #selector(reportIssue)))
		help.submenu = helpMenu
		menu.addItem(help)
		let update = action("업데이트 확인…", #selector(checkUpdates))
		update.isEnabled = Updater.shared.canCheck
		menu.addItem(update)
		let settings = action("설정…", #selector(openSettings))
		settings.keyEquivalent = ","
		menu.addItem(settings)
		let quit = action("iGate 종료", #selector(quit))
		quit.toolTip = "끄면 차단도 멈춥니다"
		quit.keyEquivalent = "q"
		menu.addItem(quit)
	}

	/// 차단 줄 오른쪽 상태와 그 아래 "차단 일시정지" 줄을 지금 상태로 (메뉴가 열린 채로도)
	private func updateToggleRow() {
		let m = GateModel.shared
		let state = m.state
		var text = Self.stateText(state)
		if state == .on { text += " (오늘 차단 \(m.blockedToday.formatted())개)" }
		toggleRow?.set(on: m.enabled, status: text, color: Self.stateColor(state))
		guard let pause = pauseItem else { return }
		pause.isHidden = !m.enabled
		if state == .paused {
			pause.title = "일시정지 풀기"
			pause.action = #selector(resume)
			pause.target = self
			pause.submenu = nil
		} else {
			pause.title = "차단 일시정지"
			pause.action = nil
			let sub = NSMenu()
			for (title, minutes) in [("30분", 30), ("1시간", 60), ("다시 켤 때까지", -1)] {
				let it = action(title, #selector(pauseFor(_:)))
				it.tag = minutes
				sub.addItem(it)
			}
			pause.submenu = sub
		}
	}

	private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
		let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
		it.target = self
		return it
	}

	private func info(_ title: String, dot: NSColor? = nil, dim: Bool = false) -> NSMenuItem {
		let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
		it.isEnabled = false
		let font = NSFont.menuFont(ofSize: 0)
		let out = NSMutableAttributedString()
		if let dot {
			let img = Self.dotImage(dot)
			let a = NSTextAttachment()
			a.image = img
			a.bounds = NSRect(x: 0, y: (font.capHeight - img.size.height) / 2, width: img.size.width, height: img.size.height)
			out.append(NSAttributedString(attachment: a))
			out.append(NSAttributedString(string: "  ", attributes: [.font: font]))
		}
		out.append(NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: dim ? NSColor.secondaryLabelColor : NSColor.labelColor]))
		it.attributedTitle = out
		return it
	}

	/// 16×16 칸 가운데 지름 8 점
	static func dotImage(_ color: NSColor) -> NSImage {
		NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
			color.setFill()
			NSBezierPath(ovalIn: NSRect(x: 4, y: 4, width: 8, height: 8)).fill()
			return true
		}
	}

	// MARK: 동작

	@objc private func copyIP() {
		guard let ip = GateModel.shared.externalIP else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(ip, forType: .string)
	}
	private func toggleEnabled() {
		let m = GateModel.shared
		m.enabled.toggle()
		if !m.enabled { m.resume() }
		refreshIcon()
		updateToggleRow()
		// 에이전트가 규칙을 걸고 나면(비동기) 상태 글이 바뀐다 → 열린 메뉴에서도 몇 번 다시 그린다
		for t in [0.4, 1.2, 2.5] {
			DispatchQueue.main.asyncAfter(deadline: .now() + t) {
				MainActor.assumeIsolated { StatusMenu.shared.refreshIcon(); StatusMenu.shared.updateToggleRow() }
			}
		}
	}
	@objc private func pauseFor(_ sender: NSMenuItem) {
		GateModel.shared.pause(minutes: sender.tag > 0 ? sender.tag : nil)
		refreshIcon()
	}
	@objc private func resume() {
		GateModel.shared.resume()
		refreshIcon()
	}
	@objc private func allowBlocked(_ sender: NSMenuItem) {
		guard let ip = sender.representedObject as? String else { return }
		SettingsRequest.addAllow(address: ip)
	}
	@objc private func openSettings() { AppDelegate.openSettings() }
	@objc private func checkUpdates() { NSApp.activate(); Updater.shared.checkForUpdates() }
	@objc private func openGitHub() { NSWorkspace.shared.open(URL(string: "https://github.com/moimz/iGate")!) }
	/// 본문 맨 아래에 "---" 와 "iGate 1.0 (빌드 30 · abc1234) · macOS 26.2.0" 만 (개인 정보 · 경로 없이)
	@objc private func reportIssue() {
		var c = URLComponents(string: "https://github.com/moimz/iGate/issues/new")!
		let os = ProcessInfo.processInfo.operatingSystemVersion
		c.queryItems = [URLQueryItem(name: "body", value: "\n\n---\niGate \(AppVersion.text) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")]
		if let u = c.url { NSWorkspace.shared.open(u) }
	}
	@objc private func quit() { NSApp.terminate(nil) }
}


/// 직접 그린 메뉴 줄을 시스템 메뉴 줄과 같게 (맥 26, 사용자 2026-11-29 "높이 · 여백이 다르고 파란 강조가 아니다"):
/// 줄 높이 24pt(보통 줄을 재 보니 22 가 아니라 24), 마우스를 올리면 강조 색(파랑) 둥근 막대 + 흰 글자
enum MenuRowStyle {
	static let height: CGFloat = 24
	static func drawHighlight(_ bounds: NSRect) {
		// selectedContentBackgroundColor 는 시스템 메뉴 강조보다 어둡다(사용자 비교) → 강조 색 그대로
		NSColor.controlAccentColor.setFill()
		NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
	}
}

/// 메뉴 줄 하나를 직접 그린다: 왼쪽 글(28pt 에서, 체크 칸 오른쪽) · 오른쪽 글(끝에서 14pt). 누르면 메뉴를 닫고 동작
final class MenuLineView: NSView {
	private let left: String, right: String, action: () -> Void
	private var hover = false
	init(left: String, right: String, action: @escaping () -> Void) {
		self.left = left; self.right = right; self.action = action
		let font = NSFont.menuFont(ofSize: 0)
		let w = 28 + NSAttributedString(string: left, attributes: [.font: font]).size().width + 30
			+ NSAttributedString(string: right, attributes: [.font: font]).size().width + 14
		super.init(frame: NSRect(x: 0, y: 0, width: w, height: MenuRowStyle.height))
		autoresizingMask = [.width]
	}
	required init?(coder: NSCoder) { fatalError() }
	override func updateTrackingAreas() {
		super.updateTrackingAreas()
		trackingAreas.forEach(removeTrackingArea)
		addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
	}
	override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
	override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
	override func mouseUp(with event: NSEvent) {
		enclosingMenuItem?.menu?.cancelTracking()
		DispatchQueue.main.async(execute: action)
	}
	override func draw(_ dirtyRect: NSRect) {
		if hover { MenuRowStyle.drawHighlight(bounds) }
		let font = NSFont.menuFont(ofSize: 0)
		let y = (bounds.height - font.boundingRectForFont.height) / 2 + 1
		let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: hover ? NSColor.selectedMenuItemTextColor : NSColor.labelColor]
		NSAttributedString(string: left, attributes: attrs).draw(at: NSPoint(x: 28, y: y))
		let r = NSAttributedString(string: right, attributes: attrs)
		r.draw(at: NSPoint(x: bounds.width - 14 - r.size().width, y: y))
	}
}

/// 메뉴 맨 위 "✓ 차단 ……… ● 차단 중 (오늘 차단 100개)". NSMenuItem.view 라 눌러도 메뉴가 닫히지 않는다.
/// 마우스를 올리면 둥근 강조(labelColor 10%, 반지름 6 — Ai.md 12번 MenuRowView 와 같게)
final class BlockToggleRow: NSView {
	var onToggle: () -> Void = {}
	private var isOn = false
	private var status = ""
	private var color = NSColor.systemGray
	private var hover = false

	init() {
		super.init(frame: NSRect(x: 0, y: 0, width: 300, height: MenuRowStyle.height))
		autoresizingMask = [.width]
	}
	required init?(coder: NSCoder) { fatalError() }

	func set(on: Bool, status: String, color: NSColor) {
		isOn = on; self.status = status; self.color = color
		// 메뉴는 view 줄의 frame 폭을 보고 메뉴 폭을 정한다 (intrinsicContentSize 는 안 봄)
		let need = intrinsicContentSize.width
		if frame.width < need { setFrameSize(NSSize(width: need, height: frame.height)) }
		needsDisplay = true
	}

	override func updateTrackingAreas() {
		super.updateTrackingAreas()
		trackingAreas.forEach(removeTrackingArea)
		addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
	}
	override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
	override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
	override func mouseUp(with event: NSEvent) { onToggle() }

	override func draw(_ dirtyRect: NSRect) {
		if hover { MenuRowStyle.drawHighlight(bounds) }
		let font = NSFont.menuFont(ofSize: 0)
		let y = (bounds.height - font.boundingRectForFont.height) / 2 + 1
		let fg = hover ? NSColor.selectedMenuItemTextColor : NSColor.labelColor
		if isOn {
			NSAttributedString(string: "✓", attributes: [.font: font, .foregroundColor: fg]).draw(at: NSPoint(x: 11, y: y))
		}
		NSAttributedString(string: "차단", attributes: [.font: font, .foregroundColor: fg]).draw(at: NSPoint(x: 28, y: y))
		// 오른쪽: ● 상태
		let text = NSAttributedString(string: status, attributes: [.font: font, .foregroundColor: hover ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.8) : NSColor.secondaryLabelColor])
		let w = text.size().width
		let right = bounds.width - 14
		text.draw(at: NSPoint(x: right - w, y: y))
		color.setFill()
		NSBezierPath(ovalIn: NSRect(x: right - w - 14, y: bounds.midY - 4, width: 8, height: 8)).fill()
	}

	/// 메뉴 폭을 정할 때 이 줄이 필요한 폭
	override var intrinsicContentSize: NSSize {
		let font = NSFont.menuFont(ofSize: 0)
		let w = NSAttributedString(string: status, attributes: [.font: font]).size().width
		return NSSize(width: 28 + 40 + 30 + w + 14, height: MenuRowStyle.height)
	}
}
