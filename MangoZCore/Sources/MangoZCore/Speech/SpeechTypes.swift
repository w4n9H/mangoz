import Foundation

/// 语音输入状态（P2a §6）：idle → recording → transcribing → idle | failed。
public enum SpeechState: Equatable, Sendable {
    case idle
    case recording
    case transcribing
    case failed(SpeechFailure)
}

/// 识别成功的结果；`truncated` = 被 60 秒上限掐断。
public struct Transcription: Equatable, Sendable {
    public let text: String
    public let truncated: Bool

    public init(text: String, truncated: Bool) {
        self.text = text
        self.truncated = truncated
    }
}

/// 四类失败 + 文案（照搬 MangoX `SpeechFailure.face` 的口径）。
public enum SpeechFailure: Error, Equatable, Sendable {
    case permissionDenied
    case noInputDevice
    case recognition(ModelClientError)
    case emptyText

    public struct Face: Equatable, Sendable {
        public let title: String
        public let detail: String
        public let canRetry: Bool
        public let opensSettings: Bool

        public init(title: String, detail: String, canRetry: Bool, opensSettings: Bool) {
            self.title = title
            self.detail = detail
            self.canRetry = canRetry
            self.opensSettings = opensSettings
        }
    }

    public var face: Face {
        switch self {
        case .permissionDenied:
            return Face(
                title: "没有麦克风权限",
                detail: "去「系统设置 → 隐私与安全性 → 麦克风」里勾上 MangoZ",
                canRetry: false,
                opensSettings: true
            )
        case .noInputDevice:
            return Face(
                title: "没有可用的麦克风",
                detail: "插一个输入设备再试",
                canRetry: false,
                opensSettings: false
            )
        case .recognition(let error):
            return Face(
                title: error.shortReason,
                detail: "录音还在，可以直接重试",
                canRetry: true,
                opensSettings: error == .missingKey
            )
        case .emptyText:
            return Face(
                title: "没听清，再说一次？",
                detail: "这段录音还在，可以直接重试",
                canRetry: true,
                opensSettings: false
            )
        }
    }
}

/// 语音输入里的纯规则（全部可测）：电平、计时、插入、截断后缀。
public enum SpeechRules {
    public static let maxSeconds: TimeInterval = 60
    public static let truncatedSuffix = "（到 60 秒自动停了，后面的没录上）"

    /// -160…0 dB → 0…1；-50 dB 以下当静音。
    public static func meterLevel(fromAveragePower db: Double) -> Double {
        let floor = -50.0
        if db <= floor { return 0 }
        if db >= 0 { return 1 }
        return (db - floor) / (0 - floor)
    }

    /// 「0:07 / 1:00」
    public static func clockText(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d / %d:%02d", s / 60, s % 60, Int(maxSeconds) / 60, Int(maxSeconds) % 60)
    }

    public static func shouldAutoStop(elapsed: TimeInterval) -> Bool {
        elapsed >= maxSeconds
    }

    /// 识别文本 +（截断时）后缀。
    public static func insertionPayload(_ transcription: Transcription) -> String {
        transcription.truncated
            ? transcription.text + truncatedSuffix
            : transcription.text
    }
}

extension SpeechRules {
    /// UTF-16 光标插入（对齐 `NSTextView.selectedRange` 口径）：有选区替换，越界夹取。
    public enum TextInsertion {
        public static func insert(
            _ insert: String,
            into text: String,
            at location: Int,
            length: Int = 0
        ) -> (text: String, cursor: Int) {
            let ns = text as NSString
            let len = ns.length
            let loc = min(max(0, location), len)
            let sel = min(max(0, length), len - loc)
            let combined = ns.replacingCharacters(in: NSRange(location: loc, length: sel), with: insert)
            return (combined, loc + (insert as NSString).length)
        }
    }
}

/// 录音文件生命周期（照搬 MangoX `SpeechInput`）：成功删 / 失败留 / 放弃删 / 启动清残留。
public enum SpeechAssetPolicy {
    public static func location(inDirectory directory: URL) -> URL {
        directory.appending(path: "speech-\(UUID().uuidString.prefix(8)).m4a")
    }

    public static func cleanupOnBoot(directory: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            try? fm.removeItem(at: directory.appending(path: name))
        }
    }

    /// 识别成功：删录音。
    public static func afterSuccess(file: URL) {
        try? FileManager.default.removeItem(at: file)
    }

    /// 识别失败：留着，供重试。
    public static func afterFailure(file: URL) {
        _ = file
    }

    /// 用户放弃：删录音。
    public static func discard(file: URL) {
        try? FileManager.default.removeItem(at: file)
    }
}
