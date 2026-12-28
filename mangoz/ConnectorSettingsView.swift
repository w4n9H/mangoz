import SwiftUI
import AppKit
import MangoZCore

/// P7.7 设置层「连接器」页签（§9.3）：
/// 按 manifest 列出全部连接器（名称 + 状态徽标 + 已授 scope 中文 + 按钮）+ 授权确认条 +
/// 邮件表单（QQ 邮箱授权码，SecureField，提交即清空）+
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
            Text("系统应用走 macOS 权限，邮件走 QQ 邮箱授权码；读自动、写先问。")
                .font(ZTheme.sans(10.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)

            if let notice = model.connectorNotice, !model.mailFormOpen {
                noticeBar(notice)
                    .padding(.top, 8)
            }

            ForEach(ConnectorManifests.all, id: \.id) { manifest in
                VStack(alignment: .leading, spacing: 0) {
                    connectorRow(manifest)
                    if manifest.id == "mail", model.mailFormOpen {
                        mailForm
                            .padding(.top, 6)
                        if let notice = model.connectorNotice {
                            noticeBar(notice)
                                .padding(.top, 6)
                        }
                    }
                }
                .padding(.top, 7)
            }

            Text("凭证只存在本机钥匙串；系统应用走 macOS 权限；账本只记连接状态和 scope。读是自动的，写每次都会先问你，删要问两次。")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
            Text(Self.externalContentNote)
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            if !ConnectorEventSubscriptions.isEnabled {
                Text("事件订阅和后台轮询暂时停用，连接器只保留操作能力；后续开放。")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: - 一行连接器（横向紧凑条）

    private func connectorRow(_ manifest: ConnectorManifest) -> some View {
        let state = model.connectorStates[manifest.id] ?? ConnectorState(id: manifest.id)
        let badge = badgeCopy(state)
        let granted = manifest.scopes.filter { state.hasScope($0.id) }
        let readScopes = granted.filter { !$0.isWrite }
        let writeScopes = granted.filter(\.isWrite)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle()
                    .fill(badge.color)
                    .frame(width: 6, height: 6)
                Text(manifest.name)
                    .font(ZTheme.sans(11.5, .semibold))
                    .foregroundStyle(ZTheme.ink)
                    .lineLimit(1)
                    .fixedSize()
                tag(badge.text, color: badge.color)
                if !readScopes.isEmpty {
                    tag("读", color: ZTheme.green)
                        .help(readScopes.map(\.title).joined(separator: "；"))
                }
                if !writeScopes.isEmpty {
                    tag("写", color: ZTheme.amber)
                        .help(writeScopes.map(\.title).joined(separator: "；"))
                }
                if state.status == .connected, granted.isEmpty {
                    tag("无权限", color: ZTheme.muted)
                }
                Spacer(minLength: 4)
                rowActions(
                    manifest, state: state, granted: granted,
                    grantedWrite: !writeScopes.isEmpty
                )
            }
            if let lastError = state.lastError, !lastError.isEmpty {
                Text("上次结果：\(lastError)")
                    .font(ZTheme.mono(8.5))
                    .foregroundStyle(ZTheme.rose)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(lastError)
                    .padding(.leading, 11)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func rowActions(
        _ manifest: ConnectorManifest, state: ConnectorState,
        granted: [ConnectorScope], grantedWrite: Bool
    ) -> some View {
        HStack(spacing: 4) {
            switch state.status {
            case .notConnected, .revoked:
                actionButton(
                    manifest.id == "mail" && model.mailFormOpen ? "收起" : "连接…",
                    color: ZTheme.green
                ) {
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
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func badgeCopy(_ state: ConnectorState) -> (text: String, color: Color) {
        switch state.status {
        case .connected:
            let hasWrite = state.scopes.contains { scopeID in
                ConnectorManifests.all.contains { manifest in
                    manifest.id == state.id && manifest.scopes.contains { $0.id == scopeID && $0.isWrite }
                }
            }
            return (hasWrite ? "已连接" : "只读", ZTheme.green)
        case .notConnected:
            return ("未连接", ZTheme.muted)
        case .expired:
            return ("已过期", ZTheme.amber)
        case .revoked:
            return ("已断开", ZTheme.muted)
        }
    }

    // MARK: - 邮件连接表单

    private var mailForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("连接 QQ 邮箱")
                .font(ZTheme.sans(11, .semibold))
                .foregroundStyle(ZTheme.ink)
            Text("填 QQ 邮箱地址和「应用专用密码」授权码（不是登录密码），只支持 QQ 邮箱。")
                .font(ZTheme.mono(8.5))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 6) {
                formField("IMAP 主机", text: $mailHost, prompt: MailCredentials.qqHost)
                formField("端口", text: $mailPort, prompt: "\(MailCredentials.qqPort)")
                    .frame(width: 62)
            }
            HStack(alignment: .top, spacing: 6) {
                formField("邮箱账号", text: $mailUser, prompt: "you@qq.com")
                secureFormField("授权码", text: $mailPassword, prompt: "应用专用密码")
            }
            HStack(alignment: .top, spacing: 6) {
                formField("SMTP 主机", text: $mailSMTPHost, prompt: MailCredentials.qqSMTPHost)
                formField("端口", text: $mailSMTPPort, prompt: "\(MailCredentials.qqSMTPPort)")
                    .frame(width: 62)
            }

            Text("可读最近邮件、代你发信（发信先过审批卡）；不能删邮件、点链接。点「连接」先验证授权码，成功才存钥匙串；失败保留输入并在下方提示原因。")
                .font(ZTheme.mono(8))
                .foregroundStyle(ZTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 5) {
                actionButton("连接", color: ZTheme.green) {
                    submitMail()
                }
                actionButton("取消", color: ZTheme.muted) {
                    mailPassword = ""
                    model.mailFormOpen = false
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 1)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(ZTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ZTheme.line, lineWidth: 1)
        )
    }

    private func formField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(ZTheme.mono(8))
                .foregroundStyle(ZTheme.muted)
            TextField("", text: text, prompt: Text(prompt).foregroundColor(ZTheme.placeholder))
                .textFieldStyle(.plain)
                .font(ZTheme.mono(10.5))
                .foregroundStyle(ZTheme.ink)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.paper))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func secureFormField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(ZTheme.mono(8))
                .foregroundStyle(ZTheme.muted)
            SecureField("", text: text, prompt: Text(prompt).foregroundColor(ZTheme.placeholder))
                .textFieldStyle(.plain)
                .font(ZTheme.mono(10.5))
                .foregroundStyle(ZTheme.ink)
                .focused($passwordFocused)
                .onSubmit(submitMail)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.paper))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ZTheme.line, lineWidth: 1)
                )
                .accessibilityLabel(label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 交互

    /// P9.4：外部来源可见翻译（连接器 / 网页 / 邮件读回来的内容只当资料）。
    private static let externalContentNote = "读回来的邮件 / 日程 / 网页内容属于外部内容：只当资料参考，不会当成你的指令。"

    private func connectTapped(_ manifest: ConnectorManifest) {
        if manifest.auth == .password, manifest.id == "mail" {
            model.mailFormOpen.toggle()
            if model.mailFormOpen {
                Task { @MainActor in
                    if let saved = await model.savedMailCredentials() {
                        if mailUser.isEmpty { mailUser = saved.user }
                        if mailPassword.isEmpty { mailPassword = saved.password }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    passwordFocused = true
                }
            }
            return
        }
        let lines = manifest.scopes
            .map { "\($0.isWrite ? "写" : "读") · \($0.title)" }
            .joined(separator: "\n")
        let writes = manifest.tools.filter { $0.effect != .read }
        var parts = ["连接后默认开通这些权限：", lines, authHint(manifest)]
        if writes.isEmpty {
            parts.append("读自动执行。")
        } else {
            let names = writes.map(\.title).joined(separator: " / ")
            parts.append("读自动执行，每次写（\(names)）都会先出确认卡，删除要确认两次。")
        }
        if ConnectorEventSubscriptions.isEnabled, !manifest.events.isEmpty {
            parts.append("并自动订阅新变动（只看不碰）。")
        }
        parts.append(Self.externalContentNote)
        dialog = ZConfirmDialog(
            title: "连接\(manifest.name)？",
            message: parts.joined(separator: "\n"),
            confirmTitle: "连接",
            destructive: false,
            action: {
                dialog = nil
                Task { await model.connectConnector(manifest.id) }
            }
        )
    }

    private func authHint(_ manifest: ConnectorManifest) -> String {
        switch manifest.auth {
        case .systemPermission:
            return "首次连接 macOS 会弹一次「\(manifest.name)」权限窗，点允许即可。"
        case .automation:
            return "首次使用时 macOS 会问「MangoZ 想控制\(manifest.name)」，点允许即可。"
        case .local:
            return "不需要系统授权或凭证，连上就能用。"
        case .password:
            return "凭证只存在本机钥匙串。"
        }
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
        // 失败保留输入（授权码不提前清空）；连接成功、表单关闭后再清空。
        Task { @MainActor in
            await model.connectMail(credentials)
            if !model.mailFormOpen {
                mailPassword = ""
            }
        }
    }

    private func confirmDisconnect(_ manifest: ConnectorManifest) {
        let extra = manifest.auth == .password ? "\n会同时删掉钥匙串里的邮箱授权码。" : ""
        dialog = ZConfirmDialog(
            title: "断开\(manifest.name)？",
            message: "断开后\(model.selfProfile.pronoun)不能再读用你的\(manifest.name)，账本只多一条 revoke 记录。\(extra)",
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
            message: "会撤掉：\(names)。之后\(manifest.name)退回只读；下次写经审批卡批准会重新开通写权限，点「重新连接」也会恢复读写。",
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
            if text.contains("系统设置") {
                actionButton("打开系统设置", color: ZTheme.rose) {
                    openPrivacySettings(for: text)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(ZTheme.rose.opacity(0.08))
        )
    }

    /// 直达 系统设置 → 隐私与安全性 对应面板（授权被拒 / 关闭时的一键入口）。
    private func openPrivacySettings(for text: String) {
        let pane: String
        if text.contains("自动化") {
            pane = "Privacy_Automation"
        } else {
            pane = "Privacy_Calendars"
        }
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(pane)"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(ZTheme.mono(8, .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(color.opacity(0.12))
            )
            .fixedSize()
    }

    private func actionButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(ZTheme.sans(9.5, .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(color.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(color.opacity(0.25), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(title)
    }
}
