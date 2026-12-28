import Foundation
@preconcurrency import ConvexMobile

nonisolated extension Error {
    /// Text the backend wrote for the user. Nil for every other failure.
    var serverMessage: String? {
        guard let error = self as? ClientError, case .ConvexError(let data) = error else { return nil }
        return try? JSONDecoder().decode(String.self, from: Data(data.utf8))
    }

    /// Text that can be shown to the user. Other server failures only carry technical details.
    var userMessage: String {
        if let serverMessage { return serverMessage }
        return self is ClientError ? "Something went wrong on the server. Please try again." : localizedDescription
    }
}
