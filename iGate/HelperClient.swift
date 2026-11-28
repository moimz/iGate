import Foundation
import Security
import ServiceManagement

/// root 도우미 등록(SMAppService.daemon)과 XPC 연결.
/// 등록은 처음 한 번 사용자가 시스템 설정 › 일반 › 로그인 항목 및 확장 에서 허용해야 하고, 그 뒤로는 재시동해도 launchd 가 root 로 띄운다.
@MainActor
final class HelperClient {
	static let shared = HelperClient()
	private let service = SMAppService.daemon(plistName: HelperXPC.plistName)
	private var connection: NSXPCConnection?

	var registration: SMAppService.Status { service.status }

	/// 개발 빌드(Apple Development)로 한 번 등록하면 실행 조건이 그 서명으로 굳어 Developer ID 판이 죽는다(Ai.md 17번, iNAS).
	/// → Developer ID 로 서명된 앱에서만 등록한다.
	static func isDeveloperIDSigned() -> Bool {
		let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"XSDBV8D2XL\""
		var code: SecCode?
		var req: SecRequirement?
		guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
		      SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req
		else { return false }
		return SecCodeCheckValidity(code, [], req) == errSecSuccess
	}

	/// 등록하고, 허용이 필요하면 시스템 설정을 연다. 오류 글 또는 nil
	func install() -> String? {
		guard Self.isDeveloperIDSigned() else { return "개발 빌드에서는 관리자 에이전트를 등록하지 않습니다 (Developer ID 로 설치한 앱에서)" }
		do {
			try service.register()
		} catch {
			// 이미 등록돼 허용만 기다리는 경우에도 오류가 온다 → 상태로 판단
			if service.status != .requiresApproval { return error.localizedDescription }
		}
		if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
		return nil
	}

	func uninstall() -> String? {
		do { try service.unregister() } catch { return error.localizedDescription }
		connection?.invalidate()
		connection = nil
		return nil
	}

	private func proxy(_ onError: @escaping (Error) -> Void) -> IGateHelperProtocol? {
		if connection == nil {
			let c = NSXPCConnection(machServiceName: HelperXPC.machServiceName, options: .privileged)
			c.setCodeSigningRequirement(HelperXPC.helperRequirement)
			c.remoteObjectInterface = HelperXPC.interface()
			// 도우미가 다시 떴다(업데이트 등): 바로 다시 붙어야 도우미가 앱을 보고 계속 막는다
			c.interruptionHandler = {
				DispatchQueue.main.async { MainActor.assumeIsolated { StatusMenu.shared.refreshAll() } }
			}
			c.invalidationHandler = {
				DispatchQueue.main.async { MainActor.assumeIsolated { HelperClient.shared.connection = nil } }
			}
			c.resume()
			connection = c
		}
		return connection?.remoteObjectProxyWithErrorHandler(onError) as? IGateHelperProtocol
	}

	func status() async -> HelperStatus? {
		guard service.status == .enabled else { return nil }
		return await withCheckedContinuation { cont in
			let once = Once(cont)
			proxy { _ in once.resume(nil) }?.status { data in once.resume(HelperStatus.from(data)) }
		}
	}

	func apply(_ config: GateConfig, confirmWithin seconds: Int) async -> String? {
		guard service.status == .enabled else { return "관리자 에이전트가 없습니다" }
		return await withCheckedContinuation { cont in
			let once = Once<String?>(cont)
			proxy { e in once.resume("관리자 에이전트에 닿지 못함: \(e.localizedDescription)") }?
				.apply(config.json(), confirmWithin: seconds) { err in once.resume(err) }
		}
	}

	func confirm() async {
		await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
			let once = Once<Void>(cont)
			proxy { _ in once.resume(()) }?.confirm { once.resume(()) }
		}
	}

	func clearBlocked() async {
		await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
			let once = Once<Void>(cont)
			proxy { _ in once.resume(()) }?.clearBlocked { once.resume(()) }
		}
	}
}

/// XPC 는 답과 오류가 둘 다 올 수 있어 continuation 을 한 번만 풀게
private final class Once<T>: @unchecked Sendable {
	private var cont: CheckedContinuation<T, Never>?
	private let lock = NSLock()
	init(_ c: CheckedContinuation<T, Never>) { cont = c }
	func resume(_ v: T) {
		lock.lock(); let c = cont; cont = nil; lock.unlock()
		c?.resume(returning: v)
	}
}
