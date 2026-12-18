import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 校验通过、尚在内存的待发图片（原图字节 + 类型 + 像素尺寸）。
public struct PendingImage: Equatable, Sendable {
    public let data: Data
    public let mime: String
    public let width: Int
    public let height: Int

    public init(data: Data, mime: String, width: Int, height: Int) {
        self.data = data
        self.mime = mime
        self.width = width
        self.height = height
    }
}

public enum ImageIntakeError: Error, Equatable, CustomStringConvertible {
    case notImage
    case tooLarge(limit: Int)
    case unreadable

    public var description: String {
        switch self {
        case .notImage: return "只支持图片（PNG / JPEG / GIF / WebP / HEIC / TIFF）"
        case .tooLarge(let limit): return "图片太大（上限 \(limit / 1024 / 1024) MB）"
        case .unreadable: return "打不开这张图"
        }
    }
}

/// 图片嗅探 / 尺寸 / 校验 / 发送编码（照搬 MangoX `ImagePipeline` 的判据）。
public enum ImageNormalizer {
    public static let maxBytes = 10 * 1024 * 1024
    public static let maxSendSide: CGFloat = 1536
    public static let jpegQuality = 0.8
    public static let supportedMIMEs: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/heic", "image/tiff",
    ]
    private static let passthroughMIMEs: Set<String> = ["image/png", "image/gif", "image/webp"]

    /// 嗅探图片类型 + 像素尺寸（只读元数据，不解码全图）。
    public static func inspect(_ data: Data) -> (mime: String, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let uti = CGImageSourceGetType(source) as String?,
              let type = UTType(uti),
              let mime = type.preferredMIMEType?.lowercased(),
              supportedMIMEs.contains(mime),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0
        else { return nil }
        return (mime, width, height)
    }

    /// 校验并产出 `PendingImage`：类型 / 10 MB / 可解码。
    public static func validate(_ data: Data) throws -> PendingImage {
        guard data.count <= maxBytes else { throw ImageIntakeError.tooLarge(limit: maxBytes) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let uti = CGImageSourceGetType(source) as String?,
              let type = UTType(uti)
        else { throw ImageIntakeError.notImage }
        guard let mime = type.preferredMIMEType?.lowercased(), supportedMIMEs.contains(mime) else {
            throw ImageIntakeError.notImage
        }
        guard let info = inspect(data) else { throw ImageIntakeError.unreadable }
        return PendingImage(data: data, mime: info.mime, width: info.width, height: info.height)
    }

    /// 发送字节：PNG/GIF/WebP 且长边 ≤1536 透传；其余重编码 JPEG q0.8、长边 ≤1536（动图取首帧）。
    public static func outgoingPayload(data: Data, mime: String) -> (data: Data, mime: String)? {
        if let info = inspect(data),
           passthroughMIMEs.contains(mime),
           max(info.width, info.height) <= Int(maxSendSide) {
            return (data, mime)
        }
        guard let compressed = compressForSend(data) else { return nil }
        return (compressed.data, compressed.mime)
    }

    public static func compressForSend(
        _ data: Data,
        maxSide: CGFloat = maxSendSide,
        quality: Double = jpegQuality
    ) -> (data: Data, width: Int, height: Int, mime: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let w = image.width
        let h = image.height
        let scale = min(1, maxSide / CGFloat(max(w, h)))
        var out = image
        var ow = w
        var oh = h
        if scale < 1 {
            ow = max(1, Int((CGFloat(w) * scale).rounded()))
            oh = max(1, Int((CGFloat(h) * scale).rounded()))
            guard let ctx = CGContext(
                data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: ow, height: oh))
            guard let scaled = ctx.makeImage() else { return nil }
            out = scaled
        }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            buffer, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (buffer as Data, ow, oh, "image/jpeg")
    }
}
