import Foundation
import Observation

/// Shares submitted builds across gallery, batch, and reader entry points.
@Observable
@MainActor
final class PaperBuildCoordinator {
    typealias Operation = @MainActor (String, Bool) async throws -> PaperBuildResult

    static let shared = PaperBuildCoordinator { id, force in
        try await ConvexService.shared.buildPaper(id: id, force: force)
    }

    private(set) var buildingPaperIDs: Set<String> = []
    private let operation: Operation

    init(operation: @escaping Operation) {
        self.operation = operation
    }

    func isBuilding(paperID: String) -> Bool {
        buildingPaperIDs.contains(paperID)
    }

    func build(paperID: String, force: Bool = false, isAlreadyBuilding: Bool = false) async throws -> PaperBuildOutcome {
        try Task.checkCancellation()
        guard !isAlreadyBuilding, !isBuilding(paperID: paperID) else { return .alreadyRunning }
        buildingPaperIDs.insert(paperID)

        // Cancelling a view task cannot cancel work already submitted to the server.
        // Keep its busy state until the action actually completes, even if its caller leaves.
        let submittedBuild = Task { @MainActor in
            defer { buildingPaperIDs.remove(paperID) }
            return try await operation(paperID, force).outcome
        }
        do {
            let outcome = try await submittedBuild.value
            try Task.checkCancellation()
            return outcome
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }
}
