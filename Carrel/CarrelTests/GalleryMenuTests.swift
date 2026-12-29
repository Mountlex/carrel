import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import Carrel

/// iOS drops a touch on an open menu when the menu is rebuilt, so library changes must not reach it.
@MainActor
struct GalleryMenuTests {
    @Test func buildProgressDoesNotChangeTheMenu() throws {
        let model = GalleryViewModel(buildCoordinator: PaperBuildCoordinator { _, _ in throw CancellationError() })
        func options() throws -> PaperMenuOptions { model.menuOptions(for: try #require(model.paper(id: "a"))) }

        model.handleSubscriptionData([try paper("a"), try paper("b")])
        let idle = try options()
        #expect(idle == PaperMenuOptions(canBuild: true, canKeepOffline: true))
        model.handleSubscriptionData([try paper("a"), try paper("b", progress: "Compiling")])
        #expect(try options() == idle)

        model.handleSubscriptionData([try paper("a", progress: "Fetching"), try paper("b")])
        let building = try options()
        #expect(building.isBuilding)
        model.handleSubscriptionData([try paper("a", progress: "Compiling"), try paper("b")])
        #expect(try options() == building)
    }

    @Test func onlyAChangeOfTheMenuUpdatesIt() async throws {
        let state = MenuHostState()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MenuHost(state: state))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        /// Returns whether the menu was left alone.
        func changeLibrary() async throws -> Bool {
            let (host, menu) = (state.hostUpdates, state.menuUpdates)
            state.libraryChanges += 1
            try await waitUntil { state.hostUpdates > host }
            window.layoutIfNeeded()
            return state.menuUpdates == menu
        }
        try await waitUntil { state.menuUpdates > 0 }
        // Right after the app starts, SwiftUI updates the view without comparing it. That usually takes less
        // than 0.1 s, but more than one second on a busy machine.
        let start = ContinuousClock.now
        var isLeftAlone = false
        while !isLeftAlone, ContinuousClock.now - start < .seconds(20) {
            isLeftAlone = try await changeLibrary()
            if !isLeftAlone { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(isLeftAlone)
        for _ in 0..<10 { #expect(try await changeLibrary()) }

        let updates = state.menuUpdates
        state.options.isBuilding = true
        try await waitUntil { state.menuUpdates > updates }
    }

    private func paper(_ id: String, progress: String? = nil) throws -> Paper {
        var fields: [String: Any] = [
            "_id": id, "isUpToDate": false, "repositoryId": "repository", "trackedFileId": "file", "pdfUrl": "https://example.com/a.pdf",
        ]
        if let progress { fields["buildStatus"] = "building"; fields["compilationProgress"] = progress }
        return try JSONDecoder().decode(Paper.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}

@Observable
@MainActor
private final class MenuHostState {
    var libraryChanges = 0
    var options = PaperMenuOptions()
    @ObservationIgnored var hostUpdates = 0
    @ObservationIgnored var menuUpdates = 0
}

private struct MenuHost: View {
    let state: MenuHostState

    var body: some View {
        let _ = (state.hostUpdates += 1)
        // As in the gallery, every library change brings new actions.
        let change = state.libraryChanges
        GalleryPaperItem(paperID: "a", options: state.options, isOpening: false, open: { _ = change }, perform: { _ in _ = change }) {
            let _ = (state.menuUpdates += 1)
            Text("Paper")
        }
        .equatable()
    }
}
