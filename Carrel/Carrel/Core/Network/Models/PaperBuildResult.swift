import Foundation

/// The build action may finish without publishing a new PDF. Preserve those outcomes.
nonisolated struct PaperBuildResult: Decodable, Sendable {
    let updated: Bool
    let skipped: Bool?
    let superseded: Bool?
    let fileNotFound: Bool?
    let failed: Bool?
    let reason: String?
    let filePath: String?

    var outcome: PaperBuildOutcome {
        if fileNotFound == true { return .missingSource(filePath: filePath) }
        if failed == true { return .failed(message: reason) }
        // A superseded action can return updated=true, but its PDF was discarded.
        if superseded == true { return .superseded }
        if skipped == true { return .alreadyRunning }
        return updated ? .updated : .unchanged
    }
}

nonisolated enum PaperBuildOutcome: Equatable, Sendable {
    case updated
    case unchanged
    case alreadyRunning
    case superseded
    case missingSource(filePath: String?)
    case failed(message: String?)

    var failureMessage: String? {
        switch self {
        case .missingSource(let path):
            let source = path.map { "Source file \($0)" } ?? "The source file"
            return "\(source) could not be found. It may have been moved or renamed in the repository. Any saved PDF is kept."
        case .failed(let message):
            return message ?? "The paper could not be updated. Please try again."
        default:
            return nil
        }
    }

    var notice: String? {
        switch self {
        case .updated: return "Paper updated"
        case .unchanged: return "Already up to date"
        case .alreadyRunning: return "This paper is already building"
        case .superseded: return "A newer build replaced this run"
        case .missingSource, .failed: return nil
        }
    }
}

nonisolated struct PaperBuildSummary: Equatable, Sendable {
    private(set) var updated = 0
    private(set) var unchanged = 0
    private(set) var alreadyRunning = 0
    private(set) var superseded = 0
    private(set) var missingSource = 0
    private(set) var failed = 0

    mutating func record(_ outcome: PaperBuildOutcome) {
        switch outcome {
        case .updated: updated += 1
        case .unchanged: unchanged += 1
        case .alreadyRunning: alreadyRunning += 1
        case .superseded: superseded += 1
        case .missingSource: missingSource += 1
        case .failed: failed += 1
        }
    }

    var hasFailures: Bool { missingSource > 0 || failed > 0 }
    var message: String {
        [
            (updated, "updated"),
            (unchanged, "unchanged"),
            (alreadyRunning, "already running"),
            (superseded, "replaced by a newer build"),
            (missingSource, "missing source"),
            (failed, "failed"),
        ]
        .filter { $0.0 > 0 }
        .map { "\($0.0) \($0.1)" }
        .joined(separator: ", ")
    }
}
