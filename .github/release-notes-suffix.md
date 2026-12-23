## ⚠️ 这个包要你在本机签名才能用

CI 拿不到你的 Apple 开发者证书，所以这里的 `.app` 是**未签名**的（构建显式关签名并剥掉 ad-hoc 签名）。
未签名的 App 从浏览器下载后带 quarantine 标记，双击会被 Gatekeeper 拦，报
「无法打开，因为无法验证开发者」——没有任何可归因的错误信息。

装法（资产都在同一个目录）：

```bash
shasum -a 256 -c checksums.txt                              # 先验完整性
bash MangoZ-<ver>-install.sh MangoZ-<ver>-arm64.zip         # 默认装到 ~/Applications 并启动
```

安装脚本做的：解包 → 清 quarantine → ad-hoc 重签 → `codesign --verify --strict` → 检查同名副本 → 启动验证。
也可手动等价操作（`.app` 已解到当前目录）：

```bash
/usr/bin/xattr -cr MangoZ.app
codesign --force --sign - --timestamp=none MangoZ.app
open MangoZ.app
```

ad-hoc 签名只解除 Gatekeeper 的发布者校验，不做身份认证、不带时间戳、不走公证。
**适合自己和同事在本机用；要分发给陌生用户，必须上 Apple Developer 证书 + notarization。**

## 运行说明

- **Apple Silicon (arm64) 的 Mac，macOS 14+**（本 workflow 只出 arm64 包）。
- 菜单栏常驻（`LSUIElement`，无 Dock 图标）：菜单栏 `Z` 图标左键弹 S / 展开 M，右键「设置…」，`⌥Space` 热键唤出 / 收起。
- AI 能力（对话 / 夜间整理 / 心跳 / 生图）需要 MiniMax API Key：App 内「设置 → 模型」配置，Key 存系统钥匙串；DeepSeek key 可选（联网搜索 / 读网页）。
- 连接器（日历 / 邮件）在设置 → 连接器里授权，默认读写全部权限；写动作每次都出确认卡，删除要确认两次。
- 数据默认在 `~/.mangoz/`（可用 `MANGOZ_HOME` 指向隔离目录）。
- 关屏可保持后台任务运行：设置 → 模型 →「运行 → 允许锁屏运行」三档（关闭 / 熄屏后保持唤醒 / 保持屏幕常亮）；完全退出 MangoZ 后不会后台运行，下次打开会自动补 7 天内漏掉的夜间整理。
