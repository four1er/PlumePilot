import AVFoundation
import Foundation
import PlumeCore
import Speech

enum VoiceEvent: Sendable {
    case engineStarted
    case ready
    case audioLevel(Double)
    /// Stage 1 (~45ms onset): local actuator freezes pending OS events immediately, model inference stays alive.
    case speechFreezeStarted(UUID)
    /// Transient tap/cough (<220ms, no speech words): actuator unfreezes and resumes seamlessly.
    case transientNoiseIgnored(UUID)
    /// Stage 2 (>220ms active speech or first recognized word): formally interrupts in-flight model turn & actions.
    case bargeInConfirmed(UUID)
    case partialTranscript(UUID, String)
    case finalTranscript(UUID, String, speechDurationMs: Double, endpointToFinalMs: Double)
    case failed(String)
}

struct PCMChunk: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    init(_ original: AVAudioPCMBuffer) throws {
        guard let copy = AVAudioPCMBuffer(pcmFormat: original.format, frameCapacity: original.frameLength) else {
            throw PlumeError("音频缓冲区分配失败。")
        }
        copy.frameLength = original.frameLength
        let dst = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        let src = UnsafeMutableAudioBufferListPointer(original.mutableAudioBufferList)
        for i in 0..<min(dst.count, src.count) {
            guard let to = dst[i].mData, let from = src[i].mData, dst[i].mDataByteSize >= src[i].mDataByteSize else {
                throw PlumeError("麦克风音频通道格式变化。")
            }
            memcpy(to, from, Int(src[i].mDataByteSize))
        }
        self.buffer = copy
    }
}

typealias PCMStream = AsyncThrowingStream<PCMChunk, any Error>
typealias VoiceEventSink = @MainActor @Sendable (VoiceEvent) -> Void

enum VoiceStream {
    static func runMicrophone(
        english: Bool,
        gate: ActionGate,
        emit: @escaping VoiceEventSink
    ) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            Stage.record(.microphoneDenied)
            throw PlumeError("麦克风未获授权，请在系统设置中允许访问麦克风，或使用文字输入。")
        }
        Stage.record(.microphoneAllowed)
        try Task.checkCancellation()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw PlumeError("未检测到可用的麦克风输入设备。")
        }

        let (pcmStream, continuation) = PCMStream.makeStream(bufferingPolicy: .bufferingOldest(48))
        let configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { _ in
            continuation.finish(throwing: PlumeError("音频输入设备已变更，请重新开启语音。"))
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            do {
                if case .dropped = continuation.yield(try PCMChunk(buffer)) {
                    gate.interrupt()
                    continuation.finish(throwing: PlumeError("音频处理队列积压，已安全停止。"))
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }

        defer {
            NotificationCenter.default.removeObserver(configObserver)
            inputNode.removeTap(onBus: 0)
            engine.stop()
            continuation.finish()
        }

        try Task.checkCancellation()
        try engine.start()
        Stage.record(.engineStarted)
        await emit(.engineStarted)

        try await processStream(pcmStream, english: english, gate: gate, emit: emit)
    }

    /// Processes a continuous PCM stream with 340ms pre-roll, adaptive noise-floor endpointing,
    /// and Two-Stage Anti-Noise Barge-In (`Freeze` -> `Confirm Interrupt` vs `Transient Noise Unfreeze`).
    static func processStream(
        _ audio: PCMStream,
        english: Bool,
        gate: ActionGate,
        emit: @escaping VoiceEventSink
    ) async throws {
        let locale = Locale(identifier: english ? "en_US" : "zh_CN")
        try await prepareSpeechBackend(locale: locale)
        try Task.checkCancellation()
        Stage.record(.speechReady)
        await emit(.ready)

        var boundary = VoiceBoundary()
        var nextMeterUpdate = ContinuousClock.now
        var preRoll: [PCMChunk] = []
        var preRollSeconds = 0.0

        var activeEndpointTime = Latest<ContinuousClock.Instant>()
        var activeFeed: PCMStream.Continuation?
        var activeSegmentTask: Task<Void, Never>?
        var lastTranscriptChange = Latest<ContinuousClock.Instant>()
        let hasRecognizedWords = Latest<Bool>(false)
        let lastFinalCompletedTime = Latest<ContinuousClock.Instant>()

        defer {
            activeFeed?.finish()
            activeSegmentTask?.cancel()
            gate.setFrozen(false)
        }

        for try await chunk in audio {
            try Task.checkCancellation()
            let buf = chunk.buffer
            guard buf.frameLength > 0, let channel = buf.floatChannelData?[0] else {
                throw PlumeError("需要浮点型麦克风 PCM 流。")
            }
            let seconds = Double(buf.frameLength) / buf.format.sampleRate
            var energy: Float = 0
            for idx in 0..<Int(buf.frameLength) {
                let s = channel[idx * buf.stride]
                energy += s * s
            }
            let rms = sqrt(Double(energy) / Double(buf.frameLength))

            if activeFeed == nil {
                preRoll.append(chunk)
                preRollSeconds += seconds
                while preRollSeconds > 0.34, preRoll.count > 1 {
                    let dropped = preRoll.removeFirst().buffer
                    preRollSeconds -= Double(dropped.frameLength) / dropped.format.sampleRate
                }
            } else {
                guard boundary.currentDuration < 120 else {
                    throw PlumeError("连续收音超过 120 秒未检测到停顿，请检查麦克风或环境噪音。")
                }
                _ = activeFeed?.yield(chunk)
            }

            let stableAge: Double? = lastTranscriptChange.load().map {
                let d = $0.duration(to: .now).components
                return Double(d.seconds) + Double(d.attoseconds) / 1e18
            }

            let edge = boundary.input(rms: rms, seconds: seconds, stableFor: stableAge)

            if ContinuousClock.now >= nextMeterUpdate {
                nextMeterUpdate = .now.advanced(by: .milliseconds(90))
                let normalizedMeter = min(1.0, max(0.0, (20.0 * log10(max(0.000001, rms)) + 64.0) / 56.0))
                await emit(.audioLevel(normalizedMeter))
            }

            switch edge {
            case .onset:
                // Post-utterance exhale/click cooldown (280ms): ignore trailing breath right after finishing a spoken command
                if let lastDone = lastFinalCompletedTime.load(),
                    lastDone.duration(to: .now) < .milliseconds(280)
                {
                    break
                }
                // Stage 1: Freeze pending local OS actions briefly (~45ms), keep in-flight cloud turn alive until ASR confirms real words!
                gate.setFrozen(true)
                Stage.record(.speechFreeze)
                let id = UUID()
                let onsetInstant = ContinuousClock.now
                let endpointTracker = Latest<ContinuousClock.Instant>()
                activeEndpointTime = endpointTracker
                let progressTracker = Latest<ContinuousClock.Instant>()
                lastTranscriptChange = progressTracker
                hasRecognizedWords.replace(false)
                let bargeInEmitted = Latest<Bool>(false)

                await emit(.speechFreezeStarted(id))

                activeSegmentTask?.cancel()
                let (segStream, segFeed) = PCMStream.makeStream(bufferingPolicy: .bufferingOldest(128))
                activeFeed = segFeed
                for item in preRoll { _ = segFeed.yield(item) }
                preRoll.removeAll(keepingCapacity: true)
                preRollSeconds = 0

                activeSegmentTask = Task {
                    await transcribeUtterance(
                        segStream,
                        locale: locale,
                        id: id,
                        onsetTime: onsetInstant,
                        endpointTracker: endpointTracker,
                        lastFinalTime: lastFinalCompletedTime,
                        gate: gate,
                        progress: progressTracker,
                        hasWords: hasRecognizedWords,
                        bargeInEmitted: bargeInEmitted,
                        emit: emit
                    )
                }

            case .end:
                if let reason = boundary.reason {
                    Stage.endpoint(reason)
                }
                activeEndpointTime.replace(.now)
                activeFeed?.finish()
                activeFeed = nil

            case nil:
                // Never kill an active model turn on raw RMS audio energy alone!
                // Stage-2 Barge-In (`bargeInConfirmed`) is promoted strictly inside `transcribeUtterance`
                // as soon as on-device ASR decodes at least one real speech character.
                break
            }
        }
    }

    // MARK: - Progressive On-Device ASR (macOS 26 SpeechAnalyzer + macOS 14/15 SFSpeechRecognizer fallback)

    private static func prepareSpeechBackend(locale: Locale) async throws {
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            let installed = await SpeechTranscriber.installedLocales
            if installed.contains(where: { $0.identifier == locale.identifier }) {
                let reserved = await AssetInventory.reservedLocales
                if !reserved.contains(where: { $0.identifier == locale.identifier }) {
                    _ = try await AssetInventory.reserve(locale: locale)
                }
                return
            }
        }
        // Fallback check for SFSpeechRecognizer on macOS 14/15 or when SpeechTranscriber locale isn't installed
        let authStatus = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard authStatus == .authorized, SFSpeechRecognizer(locale: locale)?.isAvailable == true else {
            throw PlumeError("本机语音识别未就绪（请在系统设置中开启语音识别或安装 \(locale.identifier) 离线语音包）。")
        }
    }

    private static func transcribeUtterance(
        _ stream: PCMStream,
        locale: Locale,
        id: UUID,
        onsetTime: ContinuousClock.Instant,
        endpointTracker: Latest<ContinuousClock.Instant>,
        lastFinalTime: Latest<ContinuousClock.Instant>,
        gate: ActionGate,
        progress: Latest<ContinuousClock.Instant>,
        hasWords: Latest<Bool>,
        bargeInEmitted: Latest<Bool>,
        emit: @escaping VoiceEventSink
    ) async {
        do {
            let finalTranscript: String
            if #available(macOS 26.0, *),
                SpeechTranscriber.isAvailable,
                await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier })
            {
                finalTranscript = try await transcribeWithAnalyzer(
                    stream, locale: locale, id: id, gate: gate, progress: progress,
                    hasWords: hasWords, bargeInEmitted: bargeInEmitted, emit: emit
                )
            } else {
                finalTranscript = try await transcribeWithLegacyRecognizer(
                    stream, locale: locale, id: id, gate: gate, progress: progress,
                    hasWords: hasWords, bargeInEmitted: bargeInEmitted, emit: emit
                )
            }

            try Task.checkCancellation()
            let now = ContinuousClock.now
            let epInstant = endpointTracker.load() ?? now
            let speechMs = DebugTraceStore.ms(onsetTime.duration(to: epInstant))
            let epToFinalMs = DebugTraceStore.ms(epInstant.duration(to: now))

            let trimmed = finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                // Non-speech room noise / cough / tap! Unfreeze without interrupting the active model turn!
                gate.setFrozen(false)
                Stage.record(.transientNoiseIgnored)
                await emit(.transientNoiseIgnored(id))
            } else {
                lastFinalTime.replace(now)
                if bargeInEmitted.load() != true {
                    bargeInEmitted.replace(true)
                    gate.interrupt()
                    Stage.record(.bargeInConfirmed)
                    await emit(.bargeInConfirmed(id))
                }
                gate.interrupt()
                Stage.record(.speechFinal)
                await emit(.finalTranscript(id, trimmed, speechDurationMs: speechMs, endpointToFinalMs: epToFinalMs))
            }
        } catch is CancellationError {
            // Superseded by a newer utterance or session stop
        } catch {
            gate.setFrozen(false)
            if !Task.isCancelled {
                Stage.record(.speechFailed)
                await emit(.failed(error.localizedDescription))
            }
        }
    }

    @available(macOS 26.0, *)
    private static func transcribeWithAnalyzer(
        _ stream: PCMStream,
        locale: Locale,
        id: UUID,
        gate: ActionGate,
        progress: Latest<ContinuousClock.Instant>,
        hasWords: Latest<Bool>,
        bargeInEmitted: Latest<Bool>,
        emit: @escaping VoiceEventSink
    ) async throws -> String {
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw PlumeError("无法匹配本机 SpeechAnalyzer 音频格式。")
        }

        let (analyzerStream, analyzerFeed) = AsyncStream.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .bufferingOldest(160)
        )

        let readerTask = Task<String, any Error> {
            var committed = ""
            var currentFull = ""
            for try await result in transcriber.results {
                try Task.checkCancellation()
                let piece = String(result.text.characters)
                let merged = committed + piece
                if !merged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasWords.replace(true)
                    if bargeInEmitted.load() != true {
                        bargeInEmitted.replace(true)
                        gate.interrupt()
                        Stage.record(.bargeInConfirmed)
                        await emit(.bargeInConfirmed(id))
                    }
                    if merged != currentFull {
                        progress.replace(.now)
                    }
                }
                currentFull = merged
                if result.isFinal {
                    committed = merged
                }
                if !currentFull.isEmpty {
                    await emit(.partialTranscript(id, currentFull))
                }
            }
            return currentFull
        }

        defer {
            analyzerFeed.finish()
            readerTask.cancel()
        }

        do {
            try await analyzer.start(inputSequence: analyzerStream)
            var converter: AVAudioConverter?
            for try await chunk in stream {
                try Task.checkCancellation()
                let src = chunk.buffer
                if converter == nil {
                    converter = AVAudioConverter(from: src.format, to: targetFormat)
                }
                let outFrames = AVAudioFrameCount(ceil(Double(src.frameLength) * targetFormat.sampleRate / src.format.sampleRate) + 64)
                guard let converter,
                    let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames)
                else {
                    throw PlumeError("音频采样率转换失败。")
                }
                nonisolated(unsafe) var consumed = false
                nonisolated(unsafe) let srcBuffer = src
                var convError: NSError?
                let status = converter.convert(to: outBuf, error: &convError) { _, inputStatus in
                    if consumed {
                        inputStatus.pointee = .noDataNow
                        return nil
                    }
                    consumed = true
                    inputStatus.pointee = .haveData
                    return srcBuffer
                }
                if let convError { throw convError }
                guard status != .error else { throw PlumeError("音频流转换出错。") }
                if outBuf.frameLength > 0 {
                    _ = analyzerFeed.yield(AnalyzerInput(buffer: outBuf))
                }
            }
            analyzerFeed.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return try await readerTask.value
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func transcribeWithLegacyRecognizer(
        _ stream: PCMStream,
        locale: Locale,
        id: UUID,
        gate: ActionGate,
        progress: Latest<ContinuousClock.Instant>,
        hasWords: Latest<Bool>,
        bargeInEmitted: Latest<Bool>,
        emit: @escaping VoiceEventSink
    ) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw PlumeError("当前系统的语音识别服务不可用。")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let latestText = Latest<String>("")
        let finishedFlag = Latest<Bool>(false)

        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasWords.replace(true)
                    if bargeInEmitted.load() != true {
                        bargeInEmitted.replace(true)
                        gate.interrupt()
                        Stage.record(.bargeInConfirmed)
                        Task { @MainActor in emit(.bargeInConfirmed(id)) }
                    }
                    if latestText.load() != text {
                        progress.replace(.now)
                        latestText.replace(text)
                        Task { @MainActor in emit(.partialTranscript(id, text)) }
                    }
                }
                if result.isFinal {
                    finishedFlag.replace(true)
                }
            }
            if error != nil {
                finishedFlag.replace(true)
            }
        }
        defer { task.cancel() }

        for try await chunk in stream {
            try Task.checkCancellation()
            request.append(chunk.buffer)
        }
        request.endAudio()

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
        while ContinuousClock.now < deadline, finishedFlag.load() != true {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(30))
        }
        return latestText.load() ?? ""
    }
}
