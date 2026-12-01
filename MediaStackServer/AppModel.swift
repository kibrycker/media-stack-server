import Foundation
import Observation

/// Application-wide state that is loaded once at launch.
///
/// The component catalog is part of the signed bundle. A malformed manifest is
/// a build/packaging error, so the app must show it instead of crashing.
@MainActor
@Observable
final class AppModel {
    enum CatalogState {
        case loaded(ComponentCatalog)
        case failed(CatalogIssueList)
    }

    private(set) var state: CatalogState
    private(set) var manifestURL: URL?

    init(bundle: Bundle = .main) {
        let url = bundle.url(forResource: "components.lock", withExtension: "json")
        manifestURL = url
        state = Self.loadCatalog(from: url)
    }

    var catalog: ComponentCatalog? {
        if case .loaded(let catalog) = state { return catalog }
        return nil
    }

    func reload() {
        state = Self.loadCatalog(from: manifestURL)
    }

    private static func loadCatalog(from url: URL?) -> CatalogState {
        guard let url else {
            return .failed(
                CatalogIssueList(issues: [
                    CatalogIssue(message: "В бандле отсутствует components.lock.json")
                ])
            )
        }
        do {
            return .loaded(try ComponentCatalog.load(from: url))
        } catch let error as CatalogValidationError {
            return .failed(CatalogIssueList(issues: error.issues))
        } catch {
            return .failed(
                CatalogIssueList(issues: [
                    CatalogIssue(message: "Не удалось загрузить каталог: \(error)")
                ])
            )
        }
    }
}

/// Small wrapper so the failure case is easy to pattern-match and display.
struct CatalogIssueList: Sendable, Equatable {
    let issues: [CatalogIssue]

    var summary: String {
        issues.map(\.description).joined(separator: "\n")
    }
}
