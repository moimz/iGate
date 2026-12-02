import AppKit
import SwiftUI

/// iGate: 메뉴 막대 앱(Dock 아이콘 없음, LSUIElement) + 설정 창. 설정 창이 곧 메인 창이다.
/// `--cloud-schema`: 창 없이 iCloud 개발 스키마만 만들고 끝낸다 (개발 서명 Debug 빌드로 한 번). 그 밖에는 앱
@main
enum Entry {
	static func main() {
		if CommandLine.arguments.contains(CloudSync.schemaArgument) {
			CloudSync.runSchemaSeed()
		} else {
			IGateApp.main()
		}
	}
}

struct IGateApp: App {
	@NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

	var body: some Scene {
		Settings {
			SettingsView()
				.environment(GateModel.shared)
		}
	}
}

final class AppDelegate: NSObject, NSApplicationDelegate {
	func applicationDidFinishLaunching(_ notification: Notification) {
		// 메뉴 막대 앱은 창이 없어 macOS 가 "놀고 있다" 며 끌 수 있다(Automatic Termination) → 끄지 못하게
		ProcessInfo.processInfo.disableAutomaticTermination("메뉴 막대에 늘 떠 있음")
		ProcessInfo.processInfo.disableSuddenTermination()
		MainActor.assumeIsolated {
			GateModel.shared.launched()
			GeoIP.shared.start()
			CloudSync.shared.start()
			_ = Updater.shared   // 하루 한 번 새 버전 확인 (디버그 빌드는 안 함)
			StatusMenu.shared.install()
			Task { await GateModel.shared.refreshExternalIP() }
		}
		// 처음 켰을 때(로그인 항목 아님)는 설정 창을 보여 준다: 메뉴 막대 아이콘만 생기면 켜졌는지 모르니까
		if !UserDefaults.standard.bool(forKey: "launchedBefore") {
			UserDefaults.standard.set(true, forKey: "launchedBefore")
			DispatchQueue.main.async { Self.openSettings() }
		}
	}

	/// ⌘Q 로는 끄지 않는다: 설정 창을 ⌘Q 로 닫거나, 다른 앱을 ⌘Q 로 끄다 두 번 눌리면 iGate 가 꺼져 차단도 멈췄다(2026-12-01 22:03).
	/// ⌘Q 는 열린 창만 닫는다. 메뉴 "종료" · 로그아웃 · 업데이트는 키 입력이 아니라 그대로 끈다.
	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		guard let e = NSApp.currentEvent, e.type == .keyDown, e.modifierFlags.contains(.command) else { return .terminateNow }
		for w in NSApp.windows where w.isVisible && w.styleMask.contains(.titled) { w.performClose(nil) }
		return .terminateCancel
	}

	/// Finder · Spotlight 에서 이미 떠 있는 iGate 를 다시 열면 설정 창
	func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
		Self.openSettings()
		return false
	}

	/// SwiftUI 가 만든 앱 메뉴의 "설정…"(⌘,)을 그대로 누른다 (iNAS 와 같은 방법).
	/// macOS 14 부터 showSettingsWindow: 를 직접 보내는 길은 막혔고, openSettings 는 뷰 안에서만 쓸 수 있다.
	/// 메뉴 막대 앱(LSUIElement)이라 앱 메뉴가 화면에 안 보여도 메뉴 자체는 있다.
	static func openSettings() {
		NSApp.activate()
		guard let appMenu = NSApp.mainMenu?.items.first?.submenu,
		      let index = appMenu.items.firstIndex(where: {
		          $0.keyEquivalent == "," && $0.keyEquivalentModifierMask.contains(.command)
		      })
		else { return }
		appMenu.performActionForItem(at: index)
	}
}
