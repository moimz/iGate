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
		case .on: return "막는 중"
		case .off: return "꺼짐"
		case .paused:
			guard let until = GateModel.shared.pausedUntil, until != .distantFuture else { return "잠깐 꺼짐" }
			return "잠깐 꺼짐 · \(until.formatted(date: .omitted, time: .shortened)) 까지"
		case .needsHelper: return "관리자 에이전트 설치 필요"
		case .error: return "규칙을 걸지 못함"
		}
	}

	// MARK: 메뉴

	func menuNeedsUpdate(_ menu: NSMenu) {
		let m = GateModel.shared
		refreshIcon()
		refreshAll()   // 다음에 열 때 최신이 되게
		menu.removeAllItems()

		// 되돌리기 대기
		if let r = m.revertAt {
			let keep = action("바꾼 규칙 유지 — \(r.formatted(date: .omitted, time: .shortened)) 에 되돌림", #selector(keepChange))
			menu.addItem(keep)
			menu.addItem(action("지금 되돌리기", #selector(revertChange)))
			menu.addItem(.separator())
		}

		// 상태 줄
		let state = m.state
		let dot: NSColor = switch state {
		case .on: .systemGreen
		case .off: .systemGray
		case .paused: .systemOrange
		case .needsHelper, .error: .systemRed
		}
		var status = Self.stateText(state)
		if state == .on || state == .needsHelper || state == .error { status += " · 허용 \(m.activeAllowCount)곳 · 오늘 막음 \(m.blockedToday.formatted())" }
		menu.addItem(info(status, dot: dot))
		let ip = NSMenuItem(title: "이 Mac 바깥 IP: \(m.externalIP ?? "확인 중…")", action: #selector(copyIP), keyEquivalent: "")
		ip.target = self
		ip.toolTip = "눌러서 복사"
		ip.isEnabled = m.externalIP != nil
		menu.addItem(ip)
		menu.addItem(.separator())

		// 켜기 · 잠깐 끄기
		let toggle = NSMenuItem(title: "막기", action: #selector(toggleEnabled), keyEquivalent: "")
		toggle.target = self
		toggle.state = m.enabled ? .on : .off
		menu.addItem(toggle)
		if state == .paused {
			menu.addItem(action("지금 다시 켜기", #selector(resume)))
		} else if m.enabled {
			let pause = NSMenuItem(title: "잠깐 끄기", action: nil, keyEquivalent: "")
			let sub = NSMenu()
			for (title, minutes) in [("30분", 30), ("1시간", 60), ("다시 켤 때까지", -1)] {
				let it = action(title, #selector(pauseFor(_:)))
				it.tag = minutes
				sub.addItem(it)
			}
			pause.submenu = sub
			menu.addItem(pause)
		}
		menu.addItem(.separator())

		// 최근 막은 IP
		menu.addItem(NSMenuItem.sectionHeader(title: "최근 막은 IP"))
		let recent = m.blocked.sorted { $0.last > $1.last }.prefix(5)
		if recent.isEmpty {
			menu.addItem(info(m.helperInstalled ? "없음" : "관리자 에이전트가 없어 아직 기록이 없습니다", dim: true))
		} else {
			for b in recent {
				let it = action("\(b.address)  ·  \(b.count.formatted())번", #selector(allowBlocked(_:)))
				it.representedObject = b.address
				it.toolTip = "눌러서 허용 목록에 넣기"
				menu.addItem(it)
			}
		}
		menu.addItem(.separator())

		let settings = action("설정…", #selector(openSettings))
		settings.keyEquivalent = ","
		menu.addItem(settings)
		let quit = action("iGate 종료", #selector(quit))
		quit.toolTip = "끄면 막기도 멈춥니다"
		quit.keyEquivalent = "q"
		menu.addItem(quit)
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

	@objc private func keepChange() { GateModel.shared.keepChange() }
	@objc private func revertChange() { GateModel.shared.revertChange() }
	@objc private func copyIP() {
		guard let ip = GateModel.shared.externalIP else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(ip, forType: .string)
	}
	@objc private func toggleEnabled() {
		let m = GateModel.shared
		m.enabled.toggle()
		if !m.enabled { m.resume() }
		refreshIcon()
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
	@objc private func quit() { NSApp.terminate(nil) }
}
