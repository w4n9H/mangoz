import AppKit

/// P1.1 占位：菜单栏一个 Z 字标 + 菜单；S 小窗 / M 面板在 P1.5–P1.6。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.title = "Z"
            button.toolTip = "MangoZ"
        }
        statusItem?.menu = Self.makeMenu()
    }

    private static func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let placeholder = NSMenuItem(title: "MangoZ · 骨架就位（P1.1）", action: nil, keyEquivalent: "")
        placeholder.isEnabled = false
        menu.addItem(placeholder)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 MangoZ", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        return menu
    }
}
