import Foundation
import AppKit
import UniformTypeIdentifiers
import MangoZCore

/// 图片入口（P2a §7）：剪贴板 / NSOpenPanel / 拖入 → 校验成 `PendingImage`（校验失败给文案）。
enum ImageIntake {
    enum PasteResult {
        case image(PendingImage)
        case rejected(ImageIntakeError)
        case none
    }

    enum PickResult {
        case picked(PendingImage)
        case cancelled
        case rejected(ImageIntakeError)
    }

    static let pickTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .tiff]

    /// 剪贴板取图：PNG / TIFF 数据或图片文件 URL；不是图片返回 `.none`（让文本粘贴照常走）。
    static func pasteboardImage(_ pasteboard: NSPasteboard = .general) -> PasteResult {
        if let data = pasteboard.data(forType: .png) {
            return validateOutcome(data)
        }
        if let data = pasteboard.data(forType: .tiff) {
            return validateOutcome(data)
        }
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], let url = urls.first {
            return fileURL(url)
        }
        return .none
    }

    static func fileURL(_ url: URL) -> PasteResult {
        guard let data = try? Data(contentsOf: url) else { return .rejected(.unreadable) }
        let outcome = validateOutcome(data)
        if case .rejected(.notImage) = outcome { return .none }
        return outcome
    }

    static func validateOutcome(_ data: Data) -> PasteResult {
        do {
            return .image(try ImageNormalizer.validate(data))
        } catch let error as ImageIntakeError {
            return .rejected(error)
        } catch {
            return .rejected(.unreadable)
        }
    }

    @MainActor
    static func pickImage() -> PickResult {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = pickTypes
        guard panel.runModal() == .OK, let url = panel.url else { return .cancelled }
        switch fileURL(url) {
        case .image(let pending):
            return .picked(pending)
        case .rejected(let error):
            return .rejected(error)
        case .none:
            return .rejected(.notImage)
        }
    }

    /// 拖入：优先文件 URL（Finder），其次图片数据（浏览器 / 截图）。
    static func loadDropped(
        providers: [NSItemProvider],
        completion: @escaping @MainActor (PasteResult) -> Void
    ) {
        guard let provider = providers.first else {
            Task { @MainActor in completion(.none) }
            return
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let outcome = fileURL(from: item)
                Task { @MainActor in completion(outcome) }
            }
            return
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                let outcome: PasteResult = data.map { validateOutcome($0) } ?? .rejected(.unreadable)
                Task { @MainActor in completion(outcome) }
            }
            return
        }
        Task { @MainActor in completion(.none) }
    }

    private static func fileURL(from item: NSSecureCoding?) -> PasteResult {
        if let url = item as? URL {
            return fileURL(url)
        }
        if let string = item as? String, let url = URL(string: string) {
            return fileURL(url)
        }
        if let data = item as? Data {
            if let text = String(data: data, encoding: .utf8), let url = URL(string: text) {
                return fileURL(url)
            }
            if let url = URL(dataRepresentation: data, relativeTo: nil) {
                return fileURL(url)
            }
        }
        return .none
    }
}
