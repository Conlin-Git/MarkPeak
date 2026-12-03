import AppKit
import ServiceManagement

/// 开机自启动：通过 SMAppService 把 MarkPeak 注册为登录项，可在「系统设置 › 通用 › 登录项」中看到和关闭。
@MainActor
final class LaunchAtLogin: ObservableObject {
    static let shared = LaunchAtLogin()

    @Published private(set) var isEnabled = SMAppService.mainApp.status == .enabled

    /// 本次是否由登录项启动（启动时静默，不弹打开面板）。
    private(set) var launchedAtLogin = false

    /// 在 applicationWillFinishLaunching 中调用，此时还能读到启动事件。
    func detectLaunchSource() {
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func refresh() {
        isEnabled = SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = enabled ? "无法开启开机自启动" : "无法关闭开机自启动"
            alert.informativeText = error.localizedDescription + "\n\n可在「系统设置 › 通用 › 登录项」中手动调整。"
            alert.runModal()
        }
        refresh()
        if enabled, SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}
