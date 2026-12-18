import SwiftUI

@main
struct MangoZApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // P1.1 占位：菜单栏 App，没有主窗口；P1.7 把最小设置窗挂在这里。
        Settings { EmptyView() }
    }
}
