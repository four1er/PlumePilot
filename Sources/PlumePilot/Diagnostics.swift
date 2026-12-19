import OSLog
import PlumeCore

/// Privacy-safe structured telemetry. Logs only fixed stage codes—never screen pixels, transcripts, labels, or keys.
enum Stage: String, Sendable {
    case sessionStarted, sessionEnded, warmupStarted, warmupReady
    case voiceRequested, microphoneDenied, microphoneAllowed, engineStarted, speechReady, audioFlow, audioStopped, audioStalled
    case speechFreeze, transientNoiseIgnored, bargeInConfirmed, speechPartial, speechFinal, speechEmpty, speechFailed
    case stopShortcutTriggered, confirmVoiceTriggered
    case screenStreamStarted, firstFrame, frameChanged, screenStreamFailed
    case modelTurnStarted, modelDeltaReceived, modelPlanParsed, modelTurnInterrupted, modelTurnFailed
    case stepExecuted, windowRelocatedToPrimary, guardrailTriggered, guardrailApproved, guardrailCancelled
    case physicalTakeover, doubleEscEmergencyStop

    private static let logger = Logger(subsystem: "dev.plumepilot.mac", category: "Session")

    static func record(_ event: Stage) {
        logger.notice("stage=\(event.rawValue, privacy: .public)")
    }

    static func endpoint(_ reason: VoiceBoundary.Reason) {
        logger.notice("stage=endpoint reason=\(reason.rawValue, privacy: .public)")
    }
}
