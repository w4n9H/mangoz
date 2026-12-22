import Foundation
import AVFoundation
import AppKit
import MangoZCore

/// 语音输入（P2a §6）：AVAudioRecorder 采 16 kHz 单声道 AAC 32 kbps 到 `cache/speech/*.m4a`，
/// 0.1 s 电平 / 计时，60 s 自动停；识别走 `MiniMaxSpeechClient`，文本交回 `onInsert`（只填草稿，不发送）。
@MainActor
final class SpeechInput: ObservableObject {
    @Published private(set) var state: SpeechState = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var level: Double = 0

    private var root: URL?
    private var apiKeyProvider: @Sendable () -> String? = { nil }
    /// 语音入口自己弹的系统提示（钥匙串授权框 / 麦克风权限框）前后通知：期间 M 失焦不缩回
    private var onModalHold: ((Bool) -> Void)?
    private var onInsert: ((String) -> Void)?
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var truncated = false
    private var startedAt: Date?
    private var tickTask: Task<Void, Never>?
    private var transcribeTask: Task<Void, Never>?

    func configure(
        root: URL,
        apiKeyProvider: @escaping @Sendable () -> String?,
        onModalHold: @escaping (Bool) -> Void,
        onInsert: @escaping (String) -> Void
    ) {
        self.root = root
        self.apiKeyProvider = apiKeyProvider
        self.onModalHold = onModalHold
        self.onInsert = onInsert
    }

    /// 麦克风按钮的唯一入口：idle → 开始；recording → 停并识别；failed → 有留存录音就重试，否则重新开始。
    func tap() {
        switch state {
        case .idle:
            start()
        case .recording:
            stopAndTranscribe()
        case .transcribing:
            break
        case .failed(let failure):
            if failure.face.canRetry, fileURL != nil {
                retry()
            } else {
                state = .idle
                start()
            }
        }
    }

    func start() {
        guard let root else { return }
        // 读 key（可能弹钥匙串授权框）/ 首次麦克风权限框都会让 M 失焦：先挂起「失焦缩回」，
        // 不然后台系统框一出现 M 就收起，像点了没反应
        let hold = onModalHold
        hold?(true)
        guard apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            hold?(false)
            state = .failed(.recognition(.missingKey))
            return
        }
        guard AVCaptureDevice.default(for: .audio) != nil else {
            hold?(false)
            state = .failed(.noInputDevice)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            hold?(false)
            beginRecording(root: root)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    hold?(false)
                    guard let self else { return }
                    if granted {
                        self.beginRecording(root: root)
                    } else {
                        self.state = .failed(.permissionDenied)
                    }
                }
            }
        case .denied, .restricted:
            hold?(false)
            state = .failed(.permissionDenied)
        @unknown default:
            hold?(false)
            state = .failed(.permissionDenied)
        }
    }

    private func beginRecording(root: URL) {
        let directory = AppPaths.speechCacheDirectory(root: root)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            state = .failed(.recognition(.transport(error.localizedDescription)))
            return
        }
        let url = SpeechAssetPolicy.location(inDirectory: directory)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        guard let recorder = try? AVAudioRecorder(url: url, settings: settings) else {
            state = .failed(.noInputDevice)
            return
        }
        recorder.isMeteringEnabled = true
        guard recorder.prepareToRecord(), recorder.record() else {
            SpeechAssetPolicy.discard(file: url)
            state = .failed(.noInputDevice)
            return
        }
        self.recorder = recorder
        fileURL = url
        truncated = false
        elapsed = 0
        level = 0
        startedAt = Date()
        state = .recording
        startTicking()
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, self.state == .recording else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        guard state == .recording, let recorder, let startedAt else { return }
        recorder.updateMeters()
        level = SpeechRules.meterLevel(fromAveragePower: Double(recorder.averagePower(forChannel: 0)))
        elapsed = Date().timeIntervalSince(startedAt)
        if SpeechRules.shouldAutoStop(elapsed: elapsed) {
            finishRecording(auto: true)
        }
    }

    func stopAndTranscribe() {
        guard state == .recording else { return }
        finishRecording(auto: false)
    }

    private func finishRecording(auto: Bool) {
        guard state == .recording else { return }
        tickTask?.cancel()
        tickTask = nil
        recorder?.stop()
        recorder = nil
        level = 0
        if auto {
            elapsed = SpeechRules.maxSeconds
            truncated = true
        }
        guard let file = fileURL else {
            state = .idle
            return
        }
        beginTranscription(file: file, truncated: truncated)
    }

    func retry() {
        guard let file = fileURL, FileManager.default.fileExists(atPath: file.path) else {
            state = .idle
            start()
            return
        }
        beginTranscription(file: file, truncated: truncated)
    }

    private func beginTranscription(file: URL, truncated: Bool) {
        state = .transcribing
        level = 0
        elapsed = 0
        let provider = apiKeyProvider
        let audio = (try? Data(contentsOf: file)) ?? Data()
        transcribeTask?.cancel()
        transcribeTask = Task { [weak self] in
            let client = MiniMaxSpeechClient(apiKeyProvider: provider)
            do {
                let text = try await client.transcribe(audio: audio)
                guard !Task.isCancelled, let self else { return }
                SpeechAssetPolicy.afterSuccess(file: file)
                self.fileURL = nil
                self.truncated = false
                self.state = .idle
                let insertion = SpeechRules.insertionPayload(
                    Transcription(text: text, truncated: truncated)
                )
                self.onInsert?(insertion)
            } catch is CancellationError {
                return
            } catch let failure as SpeechFailure {
                guard let self else { return }
                SpeechAssetPolicy.afterFailure(file: file)
                self.fileURL = file
                self.truncated = truncated
                self.state = .failed(failure)
            } catch {
                guard let self else { return }
                SpeechAssetPolicy.afterFailure(file: file)
                self.fileURL = file
                self.truncated = truncated
                self.state = .failed(.recognition(.transport(error.localizedDescription)))
            }
        }
    }

    /// 放弃：删留存录音回 idle。
    func discard() {
        tickTask?.cancel()
        tickTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        recorder?.stop()
        recorder = nil
        if let file = fileURL {
            SpeechAssetPolicy.discard(file: file)
        }
        fileURL = nil
        truncated = false
        elapsed = 0
        level = 0
        state = .idle
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}
