import SwiftUI
import AppKit
import MangoZCore

/// P7.7 设置层「连接器」页签（§9.3）：
/// 日历 / 邮件两行（名称 + 状态徽标 + 已授 scope 中文 + 按钮）+ 授权确认条 +
/// 邮件表单（主机 / 端口 / 账号 / 应用专用密码 / SMTP 主机 / 端口，SecureField，提交即清空）+
/// 断开 / 撤销写权限 destructive 确认条（页内 `ZConfirmOverlay`，由设置层壳统一挂载）。
struct ConnectorSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var dialog: ZConfirmDialog?

    @State private var mailHost = MailCredentials.qqHost
    @State private var mailPort = "\(MailCredentials.qqPort)"
    @State private var mailUser = ""
    @State private var mailPassword = ""
    @State private var mailSMTPHost = MailCredentials.qqSMTPHost
    @State private var mailSMTPPort = "\(MailCredentials.qqSMTPPort)"
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("连接器")
                .font(ZTheme.sans(12.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("日历走系统权限，邮件走 QQ 邮箱授权码；读自动、写先问。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)

            if let notice = model.connectorNotice {
                noticeBar(notice)
                    .padding(.top, 10)
            }

            ForEach(ConnectorManifests.all, id: \.id) { manifest in
                connectorRow(manifest)
                    .padding(.top, 14)
            }

            if model.mailFormOpen {
                mailForm
                    .padding(.top, 14)
            }

            Text("凭证只存在本机钥匙串；账本只记连接状态和 scope。读是自动的，写每次都会先问你，删要问两次。")
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - 一行连接器

    private func connectorRow(_ manifest: ConnectorManifest) -> some View {
        let state = model.connectorStates[manifest.id] ?? ConnectorState(id: manifest.id)
        let badge = badgeCopy(state)
        let granted = manifest.scopes.filter { state.hasScope($0.id) }
        let grantedWrite = granted.contains { $0.isWrite }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(manifest.name)
                    .font(ZTheme.sans(12, .semibold))
                    .foregroundStyle(ZTheme.ink)
                tag(badge.text, color: badge.color)
                Spacer(minLength: 0)
            }

            if granted.isEmpty {
                Text("还没授权任何权限")
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.muted)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(granted, id: \.id) { scope in
                        HStack(alignment: .top, spacing: 5) {
                            tag(scope.isWrite ? "写" : "读", color: scope.isWrite ? ZTheme.amber : ZTheme.green)
                            Text(scope.title)
                                .font(ZTheme.sans(10))
                                .foregroundStyle(ZTheme.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if state.status == .connected && !grantedWrite {
                Text("写权限没有单独开关：第一次新建 / 删除日程（或发信）时，确认卡会问「允许写入并执行？」，批准即同时开通；之后每次写仍会先问你。重新连接会保留已开通的写权限。")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 1)
            }

            if let lastError = state.lastError, !lastError.isEmpty {
                Text("上次结果：\(lastError)")
                    .font(ZTheme.mono(9))
                    .foregroundStyle(ZTheme.rose)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                switch state.status {
                case .notConnected, .revoked:
                    actionButton("连接…", color: ZTheme.green) {
                        connectTapped(manifest)
                    }
                case .connected:
                    actionButton("重新连接", color: ZTheme.green) {
                        Task { await model.reconnectConnector(manifest.id) }
                    }
                    if grantedWrite {
                        actionButton("撤销写权限", color: ZTheme.amber) {
                            confirmRevokeWrite(manifest, granted: granted)
                        }
                    }
                    actionButton("断开…", color: ZTheme.rose) {
                        confirmDisconnect(manifest)
                    }
                case .expired:
                    actionButton("重新连接", color: ZTheme.green) {
                        Task { await model.reconnectConnector(manifest.id) }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func badgeCopy(_ state: ConnectorState) -> (text: String, color: Color) {
        switch state.status {
        case .connected:
            let hasWrite = state.scopes.contains { scopeID in
                ConnectorManifests.all.contains { manifest in
                    manifest.id == state.id && manifest.scopes.contains { $0.id == scopeID && $0.isWrite }
                }
            }
            return (hasWrite ? "已连接" : "已连接（只读）", ZTheme.green)
        case .notConnected:
            return ("未连接", ZTheme.muted)
        case .expired:
            return ("授权过期", ZTheme.amber)
        case .revoked:
            return ("已断开", ZTheme.muted)
        }
    }

    // MARK: - 邮件连接表单

    private var mailForm: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("连接 QQ 邮箱")
                .font(ZTheme.sans(11.5, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("账号填 QQ 邮箱地址（@qq.com / @foxmail.com）；密码填「应用专用密码」授权码，不是登录密码。只支持 QQ 邮箱。")
                .font(ZTheme.mono(9))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            formField("IMAP 主机", text: $mailHost, prompt: MailCredentials.qqHost)
            formField("IMAP 端口", text: $mailPort, prompt: "\(MailCredentials.qqPort)")
            formField("邮箱账号", text: $mailUser, prompt: "you@qq.com")
            secureFormField("应用专用密码（授权码）", text: $mailPassword, prompt: "应用专用密码")
            formField("SMTP 主机", text: $mailSMTPHost, prompt: MailCredentials.qqSMTPHost)
            formField("SMTP 端口", text: $mailSMTPPort, prompt: "\(MailCredentials.qqSMTPPort)")

            Text("能：读取收件箱里最近的邮件（只读：不发信、不删除、不点链接）\n不能：不能发信、不能删除、不点邮件里的链接；要发信得每次先过审批卡。")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                actionButton("连接", color: ZTheme.green) {
                    submitMail()
                }
                actionButton("取消", color: ZTheme.muted) {
                    mailPassword = ""
                    model.mailFormOpen = false
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func formField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            TextField("", text: text, prompt: Text(prompt).foregroundColor(ZTheme.placeholder))
                .textFieldStyle(.plain)
                .font(ZTheme.mono(11))
                .foregroundStyle(ZTheme.ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.paper))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .accessibilityLabel(label)
        }
    }

    private func secureFormField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
            SecureField("", text: text, prompt: Text(prompt).foregroundColor(ZTheme.placeholder))
                .textFieldStyle(.plain)
                .font(ZTheme.mono(11))
                .foregroundStyle(ZTheme.ink)
                .focused($passwordFocused)
                .onSubmit(submitMail)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.paper))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .accessibilityLabel(label)
        }
    }

    // MARK: - 交互

    private func connectTapped(_ manifest: ConnectorManifest) {
        if manifest.id == "mail" {
            model.mailFormOpen.toggle()
            if model.mailFormOpen {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    passwordFocused = true
                }
            }
            return
        }
        let lines = manifest.scopes
            .filter { !$0.isWrite }
            .map { "能做什么：\($0.title)\n不能做什么：\($0.detail)" }
            .joined(separator: "\n")
        dialog = ZConfirmDialog(
            title: "连接\(manifest.name)？",
            message: "\(lines)\n连接后会自动订阅新变动（只看不碰）。",
            confirmTitle: "连接",
            destructive: false,
            action: {
                dialog = nil
                Task { await model.connectCalendar() }
            }
        )
    }

    private func submitMail() {
        let trimmedUser = mailUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPassword = mailPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = mailHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let smtpHost = mailSMTPHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let credentials = MailCredentials(
            host: host.isEmpty ? MailCredentials.qqHost : host,
            port: Int(mailPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? MailCredentials.qqPort,
            smtpHost: smtpHost.isEmpty ? MailCredentials.qqSMTPHost : smtpHost,
            smtpPort: Int(mailSMTPPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? MailCredentials.qqSMTPPort,
            user: trimmedUser,
            password: trimmedPassword
        )
        // 提交即清空密码框
        mailPassword = ""
        Task { await model.connectMail(credentials) }
    }

    private func confirmDisconnect(_ manifest: ConnectorManifest) {
        let object = manifest.id == "mail" ? "邮件" : "日程"
        let extra = manifest.id == "mail" ? "\n会同时删掉钥匙串里的邮箱授权码。" : ""
        dialog = ZConfirmDialog(
            title: "断开\(manifest.name)？",
            message: "断开后她不能再读你的\(object)，账本只多一条 revoke 记录。\(extra)",
            confirmTitle: "断开",
            destructive: true,
            action: {
                dialog = nil
                Task { await model.disconnectConnector(manifest.id) }
            }
        )
    }

    private func confirmRevokeWrite(_ manifest: ConnectorManifest, granted: [ConnectorScope]) {
        let names = granted.filter(\.isWrite).map(\.title).joined(separator: "；")
        dialog = ZConfirmDialog(
            title: "撤销写权限？",
            message: "会撤掉：\(names)。之后\(manifest.name)退回只读；要再写需要重新在审批卡里授权。",
            confirmTitle: "撤销写权限",
            destructive: true,
            action: {
                dialog = nil
                Task { await model.revokeConnectorWriteScope(manifest.id) }
            }
        )
    }

    // MARK: - 小部件

    private func noticeBar(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(text)
                    .font(ZTheme.mono(9.5))
                    .foregroundStyle(ZTheme.rose)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("×") { model.clearConnectorNotice() }
                    .buttonStyle(.plain)
                    .font(ZTheme.sans(11, .semibold))
                    .foregroundStyle(ZTheme.muted)
                    .accessibilityLabel("关掉提示")
            }
            if text.contains("系统日历权限") {
                actionButton("打开系统设置", color: ZTheme.rose) {
                    openCalendarPrivacySettings()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.rose.opacity(0.08))
        )
    }

    /// 直达 系统设置 → 隐私与安全性 → 日历（授权被拒 / 关闭时的一键入口）。
    private func openCalendarPrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.mono(8.5, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(color.opacity(0.12))
            )
            .fixedSize()
    }

    private func actionButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(ZTheme.sans(10.5, .semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(color.opacity(0.25), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
