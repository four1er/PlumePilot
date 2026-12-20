import AVFoundation
import CoreMedia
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
    /// Stage 2 (first recognized speech character): notifies SessionController to classify intent (Interrupt vs Full-Duplex Append) & warm perception.
    case bargeInConfirmed(UUID)
    case partialTranscript(UUID, String)
    /// Emitted during an ongoing utterance when a ~180ms micro-pause occurs on a syntactically complete partial transcript,
    /// triggering background Speculative Preflight behind a Commit Barrier.
    case speculativePause(UUID, String, quietMs: Double)
    case finalTranscript(
        UUID,
        String,
        alternatives: [String],
        lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan],
        speechDurationMs: Double,
        endpointToFinalMs: Double
    )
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
        fullDuplex: Bool = false,
        voiceProcessingAEC: Bool = false,
        gate: ActionGate,
        sceneVocabulary: Latest<[String]> = Latest([]),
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
        if voiceProcessingAEC {
            try? inputNode.setVoiceProcessingEnabled(true)
            if #available(macOS 14.0, *) {
                inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false,
                    duckingLevel: .min
                )
            }
        }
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

        try await processStream(
            pcmStream,
            english: english,
            fullDuplex: fullDuplex,
            gate: gate,
            sceneVocabulary: sceneVocabulary,
            emit: emit
        )
    }

    /// Processes a continuous PCM stream with 340ms pre-roll, adaptive noise-floor endpointing,
    /// cross-modal live scene vocabulary conditioning, and Two-Stage Anti-Noise Barge-In.
    static func processStream(
        _ audio: PCMStream,
        english: Bool,
        fullDuplex: Bool = false,
        gate: ActionGate,
        sceneVocabulary: Latest<[String]> = Latest([]),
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
        var activeUtteranceUUID = UUID()
        var lastTranscriptChange = Latest<ContinuousClock.Instant>()
        var activePartialTranscript = Latest<String>("")
        var activeDecoderFinalized = Latest<Bool>(false)
        var activeNeuralSpeechEnded = Latest<Bool>(false)
        var activeVolatileConverged = Latest<Bool>(false)
        var lastSpeculatedCanonicalKey = ""
        let hasRecognizedWords = Latest<Bool>(false)
        let lastFinalCompletedTime = Latest<ContinuousClock.Instant>()
        var standbyAnalyzerTask = spawnStandbyAnalyzerTask(
            locale: locale,
            fullDuplex: fullDuplex,
            sceneVocabulary: sceneVocabulary
        )

        defer {
            activeFeed?.finish()
            activeSegmentTask?.cancel()
            teardownStandbyAnalyzerTask(standbyAnalyzerTask)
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
                while preRollSeconds > 0.42, preRoll.count > 1 {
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
            let currentPartial = activePartialTranscript.load() ?? ""
            let isDecoderFinalized = activeDecoderFinalized.load() ?? false
            let isNeuralSpeechEnded = activeNeuralSpeechEnded.load() ?? false
            let isVolatileConverged = activeVolatileConverged.load() ?? false
            let adaptiveQuietThreshold = VoiceBoundary.recommendedQuietEndpointSeconds(
                forPartial: currentPartial,
                stableFor: stableAge,
                activeSpeechSeconds: boundary.activeSpeechSeconds,
                decoderFinalized: isDecoderFinalized,
                neuralSpeechEnded: isNeuralSpeechEnded,
                volatileConverged: isVolatileConverged,
                fullDuplex: fullDuplex
            )

            let edge = boundary.input(
                rms: rms,
                seconds: seconds,
                stableFor: stableAge,
                quietThreshold: adaptiveQuietThreshold
            )

            // Read-Only Speculative Preflight detector (~180ms quiet behind Strict Commit Barrier, zero physical side effects):
            // In default non-duplex mode, fires ONLY in the post-vocalization silence tail (`neuralSpeechEnded && volatileConverged`).
            if edge == nil,
                boundary.speaking,
                !currentPartial.isEmpty,
                VoiceBoundary.shouldTriggerSpeculativePreflight(
                    partial: currentPartial,
                    quietSeconds: boundary.quietSeconds,
                    stableSeconds: stableAge,
                    volatileConverged: isVolatileConverged,
                    neuralSpeechEnded: isNeuralSpeechEnded,
                    fullDuplex: fullDuplex
                )
            {
                let canon = VoiceBoundary.canonicalIntentKey(currentPartial)
                if !canon.isEmpty, canon != lastSpeculatedCanonicalKey {
                    lastSpeculatedCanonicalKey = canon
                    let uid = activeUtteranceUUID
                    let qMs = boundary.quietSeconds * 1000.0
                    await emit(.speculativePause(uid, currentPartial, quietMs: qMs))
                }
            }

            if ContinuousClock.now >= nextMeterUpdate {
                nextMeterUpdate = .now.advanced(by: .milliseconds(90))
                let normalizedMeter = min(1.0, max(0.0, (20.0 * log10(max(0.000001, rms)) + 64.0) / 56.0))
                await emit(.audioLevel(normalizedMeter))
            }

            switch edge {
            case .onset:
                // Short post-utterance exhale cooldown (120ms): ignores trailing breath while keeping back-to-back clauses responsive
                if let lastDone = lastFinalCompletedTime.load(),
                    lastDone.duration(to: .now) < .milliseconds(120)
                {
                    break
                }
                // Full-Duplex Zero-Stutter Onset (~45ms):
                // Do NOT freeze `ActionGate` mid-gesture on raw unverified acoustic energy (which previously stalled active
                // <200ms clicks/drags for 450ms during rapid back-to-back commands). Instead, start ASR at 0ms using the
                // pre-warmed standby SpeechAnalyzer; `partialTranscript` triggers instant 0ms `gate.interrupt()` on stop/correction!
                Stage.record(.speechFreeze)
                let id = UUID()
                activeUtteranceUUID = id
                lastSpeculatedCanonicalKey = ""
                let onsetInstant = ContinuousClock.now
                let endpointTracker = Latest<ContinuousClock.Instant>()
                activeEndpointTime = endpointTracker
                let progressTracker = Latest<ContinuousClock.Instant>()
                lastTranscriptChange = progressTracker
                let partialTracker = Latest<String>("")
                activePartialTranscript = partialTracker
                let finalizedTracker = Latest<Bool>(false)
                activeDecoderFinalized = finalizedTracker
                let neuralEndedTracker = Latest<Bool>(false)
                activeNeuralSpeechEnded = neuralEndedTracker
                let volatileTracker = Latest<Bool>(false)
                activeVolatileConverged = volatileTracker
                hasRecognizedWords.replace(false)
                let bargeInEmitted = Latest<Bool>(false)

                await emit(.speechFreezeStarted(id))

                activeSegmentTask?.cancel()
                let (segStream, segFeed) = PCMStream.makeStream(bufferingPolicy: .bufferingOldest(128))
                activeFeed = segFeed
                for item in preRoll { _ = segFeed.yield(item) }
                preRoll.removeAll(keepingCapacity: true)
                preRollSeconds = 0

                let claimedAnalyzerTask = standbyAnalyzerTask
                standbyAnalyzerTask = spawnStandbyAnalyzerTask(
                    locale: locale,
                    fullDuplex: fullDuplex,
                    sceneVocabulary: sceneVocabulary
                )

                activeSegmentTask = Task {
                    await transcribeUtterance(
                        segStream,
                        locale: locale,
                        fullDuplex: fullDuplex,
                        id: id,
                        onsetTime: onsetInstant,
                        endpointTracker: endpointTracker,
                        lastFinalTime: lastFinalCompletedTime,
                        gate: gate,
                        progress: progressTracker,
                        partialText: partialTracker,
                        decoderFinalized: finalizedTracker,
                        neuralSpeechEnded: neuralEndedTracker,
                        volatileConverged: volatileTracker,
                        hasWords: hasRecognizedWords,
                        bargeInEmitted: bargeInEmitted,
                        sceneVocabulary: sceneVocabulary,
                        prewarmedAnalyzerTask: claimedAnalyzerTask,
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

    // MARK: - Progressive On-Device ASR (macOS 26 DictationTranscriber [.shortForm + .farField + N-best] -> SpeechTranscriber -> SFSpeechRecognizer)

    @available(macOS 26.0, *)
    private enum TranscriberBackend: @unchecked Sendable {
        case dictation(DictationTranscriber)
        case speech(SpeechTranscriber)
    }

    @available(macOS 26.0, *)
    private static func hasAnalyzerSupport(for locale: Locale) async -> Bool {
        if await DictationTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }) {
            return true
        }
        if SpeechTranscriber.isAvailable,
            await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier })
        {
            return true
        }
        return false
    }

    private static func prepareSpeechBackend(locale: Locale) async throws {
        if #available(macOS 26.0, *), await hasAnalyzerSupport(for: locale) {
            let reserved = await AssetInventory.reservedLocales
            if !reserved.contains(where: { $0.identifier == locale.identifier }) {
                _ = try? await AssetInventory.reserve(locale: locale)
            }
            return
        }
        // Fallback check for SFSpeechRecognizer on macOS 14/15 or when macOS 26 locale pack isn't installed
        let authStatus = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard authStatus == .authorized, SFSpeechRecognizer(locale: locale)?.isAvailable == true else {
            throw PlumeError("本机语音识别未就绪（请在系统设置中开启语音识别或安装 \(locale.identifier) 离线语音包）。")
        }
    }

    @available(macOS 26.0, *)
    private struct PreparedAnalyzerSession: @unchecked Sendable {
        let backend: TranscriberBackend
        let detector: SpeechDetector?
        let volatileConvergedBox: Latest<Bool>
        let analyzer: SpeechAnalyzer
        let targetFormat: AVAudioFormat
        let analyzerFeed: AsyncStream<AnalyzerInput>.Continuation
        let appliedVocabulary: [String]
    }

    @available(macOS 26.0, *)
    private static func makePreparedAnalyzerSession(
        locale: Locale,
        fullDuplex: Bool,
        contextualStrings: [String]
    ) async throws -> PreparedAnalyzerSession {
        let analyzerOptions = SpeechAnalyzer.Options(priority: .high, modelRetention: .processLifetime)
        let backend: TranscriberBackend
        let analyzer: SpeechAnalyzer
        let targetFormat: AVAudioFormat?
        var mountedDetector: SpeechDetector?

        let domainConditionedStrings = VoiceBoundary.buildContextualVocabulary(
            sceneTerms: contextualStrings
        )
        let detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: .high),
            reportResults: true
        )

        if !fullDuplex,
            SpeechTranscriber.isAvailable,
            await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier })
        {
            // Default Non-Full-Duplex Steady Mode:
            // Pair ANE `SpeechDetector` neural VAD with full-accuracy `SpeechTranscriber` (`.volatileResults` + `.alternativeTranscriptions` + `.transcriptionConfidence`).
            // IMPORTANT: Do NOT pass `.fastResults`—empirical macOS 26/27 benchmarks show `.fastResults` forces a reduced fast-beam decoder
            // that degrades Mandarin/bilingual accuracy, suppresses sentence-ending punctuation, and drains slower at `finalize()`.
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .alternativeTranscriptions],
                attributeOptions: [.transcriptionConfidence]
            )
            backend = .speech(transcriber)
            if let vadFmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [detector, transcriber]) {
                analyzer = SpeechAnalyzer(modules: [detector, transcriber], options: analyzerOptions)
                targetFormat = vadFmt
                mountedDetector = detector
            } else {
                analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
                targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            }
        } else if await DictationTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }) {
            // Experimental Full-Duplex Mode (or fallback when only Dictation locale asset is installed, e.g. `en_US`):
            var reporting: Set<DictationTranscriber.ReportingOption> = [.volatileResults, .alternativeTranscriptions]
            if fullDuplex {
                reporting.insert(.frequentFinalization)
            }
            let dictation = DictationTranscriber(
                locale: locale,
                contentHints: [.shortForm, .farField],
                transcriptionOptions: [.punctuation],
                reportingOptions: reporting,
                attributeOptions: [.transcriptionConfidence]
            )
            backend = .dictation(dictation)
            if let vadFmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [detector, dictation]) {
                analyzer = SpeechAnalyzer(modules: [detector, dictation], options: analyzerOptions)
                targetFormat = vadFmt
                mountedDetector = detector
            } else {
                analyzer = SpeechAnalyzer(modules: [dictation], options: analyzerOptions)
                targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [dictation])
            }
        } else {
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .alternativeTranscriptions],
                attributeOptions: [.transcriptionConfidence]
            )
            backend = .speech(transcriber)
            if let vadFmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [detector, transcriber]) {
                analyzer = SpeechAnalyzer(modules: [detector, transcriber], options: analyzerOptions)
                targetFormat = vadFmt
                mountedDetector = detector
            } else {
                analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
                targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            }
        }

        let volatileBox = Latest<Bool>(false)
        await analyzer.setVolatileRangeChangedHandler { range, _, _ in
            let isConverged = !range.duration.isNumeric || range.duration.seconds <= 0.025
            volatileBox.replace(isConverged)
        }

        if !domainConditionedStrings.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings = [.general: domainConditionedStrings]
            try? await analyzer.setContext(ctx)
        }
        guard let targetFormat else {
            throw PlumeError("无法匹配本机 SpeechAnalyzer 音频格式。")
        }
        let (analyzerStream, analyzerFeed) = AsyncStream.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .bufferingOldest(160)
        )
        try await analyzer.start(inputSequence: analyzerStream)
        return PreparedAnalyzerSession(
            backend: backend,
            detector: mountedDetector,
            volatileConvergedBox: volatileBox,
            analyzer: analyzer,
            targetFormat: targetFormat,
            analyzerFeed: analyzerFeed,
            appliedVocabulary: domainConditionedStrings
        )
    }

    private static func spawnStandbyAnalyzerTask(
        locale: Locale,
        fullDuplex: Bool,
        sceneVocabulary: Latest<[String]>
    ) -> Task<(any Sendable)?, Never>? {
        guard #available(macOS 26.0, *) else { return nil }
        return Task {
            guard await hasAnalyzerSupport(for: locale) else {
                return nil
            }
            let liveTerms = sceneVocabulary.load() ?? []
            let effectiveTerms = liveTerms.isEmpty ? InstalledAppCatalog.userFacingAppNames() : liveTerms
            return try? await makePreparedAnalyzerSession(
                locale: locale,
                fullDuplex: fullDuplex,
                contextualStrings: effectiveTerms
            )
        }
    }

    private static func teardownStandbyAnalyzerTask(_ task: Task<(any Sendable)?, Never>?) {
        guard let task else { return }
        Task {
            if #available(macOS 26.0, *), let session = await task.value as? PreparedAnalyzerSession {
                session.analyzerFeed.finish()
                await session.analyzer.cancelAndFinishNow()
            }
        }
    }

    private static func transcribeUtterance(
        _ stream: PCMStream,
        locale: Locale,
        fullDuplex: Bool,
        id: UUID,
        onsetTime: ContinuousClock.Instant,
        endpointTracker: Latest<ContinuousClock.Instant>,
        lastFinalTime: Latest<ContinuousClock.Instant>,
        gate: ActionGate,
        progress: Latest<ContinuousClock.Instant>,
        partialText: Latest<String>,
        decoderFinalized: Latest<Bool>,
        neuralSpeechEnded: Latest<Bool>,
        volatileConverged: Latest<Bool>,
        hasWords: Latest<Bool>,
        bargeInEmitted: Latest<Bool>,
        sceneVocabulary: Latest<[String]>,
        prewarmedAnalyzerTask: Task<(any Sendable)?, Never>?,
        emit: @escaping VoiceEventSink
    ) async {
        do {
            let decoded: (text: String, alternatives: [String], lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan])
            if #available(macOS 26.0, *), await hasAnalyzerSupport(for: locale) {
                decoded = try await transcribeWithAnalyzer(
                    stream, locale: locale, fullDuplex: fullDuplex, id: id, progress: progress, partialText: partialText,
                    decoderFinalized: decoderFinalized,
                    neuralSpeechEnded: neuralSpeechEnded,
                    volatileConverged: volatileConverged,
                    hasWords: hasWords, bargeInEmitted: bargeInEmitted,
                    sceneVocabulary: sceneVocabulary,
                    prewarmedAnalyzerTask: prewarmedAnalyzerTask, emit: emit
                )
            } else {
                teardownStandbyAnalyzerTask(prewarmedAnalyzerTask)
                decoded = try await transcribeWithLegacyRecognizer(
                    stream, locale: locale, id: id, progress: progress, partialText: partialText,
                    hasWords: hasWords, bargeInEmitted: bargeInEmitted,
                    sceneVocabulary: sceneVocabulary, emit: emit
                )
            }

            try Task.checkCancellation()
            let now = ContinuousClock.now
            let epInstant = endpointTracker.load() ?? now
            let speechMs = DebugTraceStore.ms(onsetTime.duration(to: epInstant))
            let epToFinalMs = DebugTraceStore.ms(epInstant.duration(to: now))

            let trimmed = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                // Non-speech room noise / cough / tap! Unfreeze without interrupting the active model turn!
                gate.setFrozen(false)
                Stage.record(.transientNoiseIgnored)
                await emit(.transientNoiseIgnored(id))
            } else {
                lastFinalTime.replace(now)
                if bargeInEmitted.load() != true {
                    bargeInEmitted.replace(true)
                    Stage.record(.bargeInConfirmed)
                    await emit(.bargeInConfirmed(id))
                }
                let distinctAlts = VoiceBoundary.deduplicateDistinctAlternatives(
                    primary: trimmed,
                    candidates: decoded.alternatives,
                    maxCount: 5
                )
                Stage.record(.speechFinal)
                await emit(
                    .finalTranscript(
                        id,
                        trimmed,
                        alternatives: distinctAlts,
                        lowConfidenceSpans: decoded.lowConfidenceSpans,
                        speechDurationMs: speechMs,
                        endpointToFinalMs: epToFinalMs
                    )
                )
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

    private static func isNeuralVADNonSpeechRejection(_ error: any Error) -> Bool {
        let nsErr = error as NSError
        return nsErr.domain == "SFSpeechErrorDomain" && nsErr.code == 1
    }

    @available(macOS 26.0, *)
    private static func extractAttributedLowConfidenceSpans(from attributed: AttributedString) -> [VoiceBoundary.LowConfidenceSpan] {
        let confKey = AttributeScopes.SpeechAttributes.ConfidenceAttribute.self
        var rawRuns: [(token: String, confidence: Double?)] = []
        for run in attributed.runs {
            let token = String(attributed[run.range].characters)
            rawRuns.append((token, run[confKey]))
        }
        return VoiceBoundary.extractLowConfidenceSpans(from: rawRuns)
    }

    @available(macOS 26.0, *)
    private static func transcribeWithAnalyzer(
        _ stream: PCMStream,
        locale: Locale,
        fullDuplex: Bool,
        id: UUID,
        progress: Latest<ContinuousClock.Instant>,
        partialText: Latest<String>,
        decoderFinalized: Latest<Bool>,
        neuralSpeechEnded: Latest<Bool>,
        volatileConverged: Latest<Bool>,
        hasWords: Latest<Bool>,
        bargeInEmitted: Latest<Bool>,
        sceneVocabulary: Latest<[String]>,
        prewarmedAnalyzerTask: Task<(any Sendable)?, Never>?,
        emit: @escaping VoiceEventSink
    ) async throws -> (text: String, alternatives: [String], lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan]) {
        let liveTerms = sceneVocabulary.load() ?? []
        let rawTerms = liveTerms.isEmpty ? InstalledAppCatalog.userFacingAppNames() : liveTerms
        let effectiveTerms = VoiceBoundary.buildContextualVocabulary(sceneTerms: rawTerms)
        let prepared: PreparedAnalyzerSession
        if let warm = await prewarmedAnalyzerTask?.value as? PreparedAnalyzerSession {
            prepared = warm
            // Refresh `AnalysisContext.contextualStrings` (~0.17ms on macOS 26+) if the active window/scene changed since standby warmup!
            if !effectiveTerms.isEmpty && effectiveTerms != warm.appliedVocabulary {
                let ctx = AnalysisContext()
                ctx.contextualStrings = [.general: effectiveTerms]
                try? await warm.analyzer.setContext(ctx)
            }
        } else {
            prepared = try await makePreparedAnalyzerSession(
                locale: locale,
                fullDuplex: fullDuplex,
                contextualStrings: effectiveTerms
            )
        }
        let backend = prepared.backend
        let detector = prepared.detector
        let sessionVolatileBox = prepared.volatileConvergedBox
        let analyzer = prepared.analyzer
        let targetFormat = prepared.targetFormat
        let analyzerFeed = prepared.analyzerFeed

        // Mirror live `volatileRange` convergence into the active utterance's tracker
        await analyzer.setVolatileRangeChangedHandler { range, _, _ in
            let isConverged = !range.duration.isNumeric || range.duration.seconds <= 0.025
            sessionVolatileBox.replace(isConverged)
            volatileConverged.replace(isConverged)
        }

        // Drain ANE `SpeechDetector` stream concurrently to observe neural vocal-cord speech offset (`true -> false`)
        let vadReaderTask: Task<Void, Never>? = detector.map { det in
            Task {
                var sawSpeech = false
                do {
                    for try await vad in det.results {
                        if Task.isCancelled { break }
                        if vad.speechDetected {
                            sawSpeech = true
                            neuralSpeechEnded.replace(false)
                            if bargeInEmitted.load() != true {
                                bargeInEmitted.replace(true)
                                Stage.record(.bargeInConfirmed)
                                await emit(.bargeInConfirmed(id))
                            }
                        } else if sawSpeech {
                            neuralSpeechEnded.replace(true)
                        }
                    }
                } catch {}
            }
        }

        let endpointFinalizing = Latest<Bool>(false)
        let readerTask = Task<(text: String, alternatives: [String], lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan]), any Error> {
            var assembler = VoiceBoundary.TimeIndexedTranscriptAssembler()
            var currentFull = ""
            var currentAlternatives: [String] = []
            var currentLowConf: [VoiceBoundary.LowConfidenceSpan] = []

            func consumeSegment(
                range: CMTimeRange,
                attributedText: AttributedString,
                rawAlts: [String],
                isFinal: Bool
            ) async {
                let piece = String(attributedText.characters)
                let lowConf = Self.extractAttributedLowConfidenceSpans(from: attributedText)
                let startSec = range.start.isNumeric ? max(0.0, range.start.seconds) : 0.0
                let durSec = range.duration.isNumeric ? max(0.01, range.duration.seconds) : 0.01
                let assembled = assembler.upsert(
                    startSeconds: startSec,
                    endSeconds: startSec + durSec,
                    text: piece,
                    alternatives: rawAlts,
                    lowConfidenceSpans: lowConf,
                    isFinal: isFinal
                )
                let merged = assembled.fullText
                if !merged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasWords.replace(true)
                    partialText.replace(merged)
                    if bargeInEmitted.load() != true {
                        bargeInEmitted.replace(true)
                        Stage.record(.bargeInConfirmed)
                        await emit(.bargeInConfirmed(id))
                    }
                    if merged != currentFull {
                        progress.replace(.now)
                    }
                }
                currentFull = merged
                currentAlternatives = assembled.alternatives
                currentLowConf = assembled.lowConfidenceSpans
                decoderFinalized.replace(assembled.latestIsFinal)
                // Suppress intermediate split-segment `.partialTranscript` emissions during `finalizeAndFinishThroughEndOfInput()`
                // so multi-clause finalization bursts (e.g. segment 1 `"啊 ，"` arriving 5ms before segment 2) never false-cancel speculative preflight!
                if !currentFull.isEmpty && endpointFinalizing.load() != true {
                    await emit(.partialTranscript(id, currentFull))
                }
            }

            do {
                switch backend {
                case .dictation(let dictation):
                    for try await result in dictation.results {
                        try Task.checkCancellation()
                        await consumeSegment(
                            range: result.range,
                            attributedText: result.text,
                            rawAlts: result.alternatives.prefix(6).map { String($0.characters) },
                            isFinal: result.isFinal
                        )
                    }
                case .speech(let transcriber):
                    for try await result in transcriber.results {
                        try Task.checkCancellation()
                        await consumeSegment(
                            range: result.range,
                            attributedText: result.text,
                            rawAlts: result.alternatives.prefix(6).map { String($0.characters) },
                            isFinal: result.isFinal
                        )
                    }
                }
            } catch where Self.isNeuralVADNonSpeechRejection(error) {
                // ANE SpeechDetector filtered out mechanical keyboard/mouse/cough noise (`RecogRejected`)
            }
            return (currentFull, currentAlternatives, currentLowConf)
        }

        defer {
            analyzerFeed.finish()
            readerTask.cancel()
            vadReaderTask?.cancel()
        }

        do {
            var converter: AVAudioConverter?
            for try await chunk in stream {
                try Task.checkCancellation()
                let src = chunk.buffer
                if converter == nil {
                    let conv = AVAudioConverter(from: src.format, to: targetFormat)
                    conv?.sampleRateConverterQuality = AVAudioQuality.max.rawValue
                    conv?.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
                    converter = conv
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
            endpointFinalizing.replace(true)
            analyzerFeed.finish()
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch where Self.isNeuralVADNonSpeechRejection(error) {
                // ANE SpeechDetector cleanly rejected non-speech noise burst
            }
            return try await readerTask.value
        } catch {
            await analyzer.cancelAndFinishNow()
            if Self.isNeuralVADNonSpeechRejection(error) {
                return ("", [], [])
            }
            throw error
        }
    }

    private static func transcribeWithLegacyRecognizer(
        _ stream: PCMStream,
        locale: Locale,
        id: UUID,
        progress: Latest<ContinuousClock.Instant>,
        partialText: Latest<String>,
        hasWords: Latest<Bool>,
        bargeInEmitted: Latest<Bool>,
        sceneVocabulary: Latest<[String]>,
        emit: @escaping VoiceEventSink
    ) async throws -> (text: String, alternatives: [String], lowConfidenceSpans: [VoiceBoundary.LowConfidenceSpan]) {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw PlumeError("当前系统的语音识别服务不可用。")
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if let terms = sceneVocabulary.load(), !terms.isEmpty {
            request.contextualStrings = terms
        }
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let latestText = Latest<String>("")
        let latestAlts = Latest<[String]>([])
        let latestLowConf = Latest<[VoiceBoundary.LowConfidenceSpan]>([])
        let finishedFlag = Latest<Bool>(false)

        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                let alts = result.transcriptions.dropFirst().prefix(3).map(\.formattedString)
                let segRuns: [(token: String, confidence: Double?)] = result.bestTranscription.segments.map { seg in
                    (seg.substring, seg.confidence > 0 ? Double(seg.confidence) : nil)
                }
                let lowConf = VoiceBoundary.extractLowConfidenceSpans(from: segRuns)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasWords.replace(true)
                    partialText.replace(text)
                    latestAlts.replace(Array(alts))
                    latestLowConf.replace(lowConf)
                    if bargeInEmitted.load() != true {
                        bargeInEmitted.replace(true)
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

        // Fast-flush: if partial text already stabilized >= 160ms ago during the quiet window,
        // wait at most 55ms for final punctuation instead of blocking up to 900ms!
        let alreadyStable = (latestText.load()?.isEmpty == false)
            && (progress.load().map { $0.duration(to: .now) >= .milliseconds(160) } ?? false)
        let graceMs = alreadyStable ? 55 : 420
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(graceMs))
        while ContinuousClock.now < deadline, finishedFlag.load() != true {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(15))
        }
        return (latestText.load() ?? "", latestAlts.load() ?? [], latestLowConf.load() ?? [])
    }
}
