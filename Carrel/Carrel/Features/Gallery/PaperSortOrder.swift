import Foundation

nonisolated enum PaperSortOrder: String, CaseIterable, Identifiable {
    case recent
    case oldest
    case title
    case repository

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .recent: "Recently Changed"
        case .oldest: "Oldest First"
        case .title: "Title"
        case .repository: "Repository"
        }
    }

    func sorted(_ papers: [Paper]) -> [Paper] {
        let recent = papers.sorted { $0.sortDate > $1.sortDate }
        switch self {
        case .recent:
            return recent
        case .oldest:
            return recent.reversed()
        case .title:
            return recent.sorted { ($0.title ?? "").localizedStandardCompare($1.title ?? "") == .orderedAscending }
        case .repository:
            // Uploaded papers have no repository and come last.
            return recent.sorted { first, second in
                switch (first.repositoryName, second.repositoryName) {
                case let (first?, second?): first.localizedStandardCompare(second) == .orderedAscending
                case (_?, nil): true
                default: false
                }
            }
        }
    }
}

nonisolated extension Paper {
    /// Every word of the search text must appear in the title or in an author's name.
    func matches(_ searchText: String) -> Bool {
        let content = ([title ?? ""] + (authors ?? [])).joined(separator: "\n")
        return searchText.split(whereSeparator: \.isWhitespace).allSatisfy { content.localizedStandardContains($0) }
    }
}
