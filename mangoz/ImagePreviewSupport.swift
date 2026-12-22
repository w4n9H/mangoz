import AppKit
import SwiftUI
import MangoZCore

/// 图片气泡的放大预览 / 复制 / 存储动作（纯 AppKit 辅助，不碰账本）。
@MainActor
enum ImagePreviewActions {
    static func pixelSize(_ image: NSImage) -> (width: Int, height: Int) {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (cg.width, cg.height)
        }
        if let rep = image.representations.first, rep.pixelsWide > 0 {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        return (Int(image.size.width), Int(image.size.height))
    }

    static func caption(ref: BlobRef, image: NSImage) -> String {
        let (w, h) = pixelSize(image)
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(ref.bytes), countStyle: .file)
        return "\(w)×\(h) · \(bytes)"
    }

    static func fileExtension(mime: String) -> String {
        let m = mime.lowercased()
        if m.contains("png") { return "png" }
        if m.contains("webp") { return "webp" }
        if m.contains("gif") { return "gif" }
        return "jpg"
    }

    /// 定位图片字节：优先内部 blob；blob 被删时回退到工作区各根 `Images/` 里 sha256 相同的导出副本。
    static func locateImage(ref: BlobRef, root: URL, workspaceRoots: [URL]) -> URL? {
        let blobURL = BlobStore(root: root).url(for: ref)
        let fm = FileManager.default
        if fm.fileExists(atPath: blobURL.path) { return blobURL }
        for workspaceRoot in workspaceRoots {
            let dir = workspaceRoot.appending(path: "Images", directoryHint: .isDirectory)
            guard let files = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files {
                guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                      size == ref.bytes,
                      let data = try? Data(contentsOf: file),
                      BlobStore.sha256Hex(data) == ref.sha256
                else { continue }
                return file
            }
        }
        return nil
    }

    /// 剪贴板要的 PNG 字节：原图就是 PNG 直接复用，否则把解码后的 NSImage 转 PNG。
    static func pngData(image: NSImage, original: Data) -> Data? {
        if original.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return original }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// 同时写 PNG 与 TIFF（一部分老 IM 只认 TIFF）；两个 writer 都执行，任一成功即算复制成功。
    @discardableResult
    static func copyToPasteboard(
        image: NSImage, data: Data, to pasteboard: NSPasteboard = .general
    ) -> Bool {
        let png = pngData(image: image, original: data)
        let tiff = image.tiffRepresentation
        guard png != nil || tiff != nil else { return false }
        pasteboard.clearContents()
        var types: [NSPasteboard.PasteboardType] = []
        if png != nil { types.append(.png) }
        if tiff != nil { types.append(.tiff) }
        pasteboard.declareTypes(types, owner: nil)
        var wrote = false
        if let png, pasteboard.setData(png, forType: .png) { wrote = true }
        if let tiff, pasteboard.setData(tiff, forType: .tiff) { wrote = true }
        return wrote
    }

    /// 弹保存面板另存一份；取消返回 nil，成功 / 失败返回一句用户可见的提示。
    static func saveWithDialog(data: Data, ref: BlobRef, model: AppModel) -> String? {
        let panel = NSSavePanel()
        panel.title = "存储图片"
        panel.prompt = "存储"
        panel.canCreateDirectories = true
        panel.nameFieldStringValue =
            "mangoz-\(Timestamp.fileStamp(from: Date())).\(fileExtension(mime: ref.mime))"
        // 保存面板也是 App 模态框：开着时 M 失焦不缩回
        model.beginModalHold()
        defer { model.endModalHold() }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try data.write(to: url, options: .atomic)
            return "已保存"
        } catch {
            return "没存上：\(error.localizedDescription)"
        }
    }
}

/// 大图预览窗：独立窗口（不挂 sheet，避免撑歪贴边的 M 面板）。
@MainActor
final class ImagePreviewWindowController: NSObject, NSWindowDelegate {
    static let shared = ImagePreviewWindowController()
    static let defaultSize = NSSize(width: 720, height: 560)

    private var window: NSWindow?
    private var host: NSHostingView<AnyView>?
    private weak var heldModel: AppModel?
    private var modalHeld = false

    func show(ref: BlobRef, data: Data, image: NSImage, model: AppModel) {
        let root = AnyView(
            BlobZoomSheet(ref: ref, data: data, image: image, onClose: { [weak self] in self?.close() })
                .environmentObject(model)
        )
        if window == nil { makeWindow() }
        if let host {
            host.rootView = root
        } else if let window {
            let made = NSHostingView(rootView: root)
            made.autoresizingMask = [.width, .height]
            window.contentView = made
            host = made
        }
        guard let window else { return }
        if !modalHeld {
            model.beginModalHold()
            heldModel = model
            modalHeld = true
        }
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.orderOut(nil)
        releaseModal()
    }

    func windowWillClose(_ notification: Notification) {
        releaseModal()
    }

    private func releaseModal() {
        guard modalHeld else { return }
        modalHeld = false
        heldModel?.endModalHold()
        heldModel = nil
    }

    private func makeWindow() {
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "图片预览"
        win.isReleasedWhenClosed = false
        win.tabbingMode = .disallowed
        win.appearance = NSAppearance(named: .aqua)
        win.backgroundColor = NSColor(
            srgbRed: 0xFF / 255.0, green: 0xFD / 255.0, blue: 0xF9 / 255.0, alpha: 1
        )
        win.minSize = NSSize(width: 420, height: 360)
        win.delegate = self
        win.center()
        window = win
    }
}

/// 大图预览内容：大图 + 复制图片 / 存储为… / 关闭（Esc）。
struct BlobZoomSheet: View {
    let ref: BlobRef
    let data: Data
    let image: NSImage
    let onClose: () -> Void

    @EnvironmentObject private var model: AppModel
    @State private var note: String?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(hex: 0x14171E, opacity: 0.035)
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            Divider().overlay(ZTheme.line)
            HStack(spacing: 10) {
                Text(ImagePreviewActions.caption(ref: ref, image: image))
                    .font(ZTheme.mono(10))
                    .foregroundStyle(ZTheme.muted)
                Spacer(minLength: 8)
                if let note {
                    Text(note)
                        .font(ZTheme.sans(10.5, .medium))
                        .foregroundStyle(ZTheme.green)
                        .transition(.opacity)
                }
                barButton("复制图片", "doc.on.doc") { copy() }
                barButton("存储为…", "square.and.arrow.down") { save() }
                barButton("关闭", "xmark") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .background(ZTheme.paper)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ZTheme.paper)
        .onExitCommand { onClose() }
    }

    private func barButton(
        _ title: String, _ symbol: String, _ action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 10, weight: .medium))
                Text(title).font(ZTheme.sans(11, .medium))
            }
            .foregroundStyle(ZTheme.ink2)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(ZTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(ZTheme.line, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
    }

    private func copy() {
        let ok = ImagePreviewActions.copyToPasteboard(image: image, data: data)
        flash(ok ? "已复制图片" : "复制失败")
    }

    private func save() {
        if let message = ImagePreviewActions.saveWithDialog(data: data, ref: ref, model: model) {
            flash(message)
        }
    }

    private func flash(_ text: String) {
        note = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if note == text { note = nil }
        }
    }
}
